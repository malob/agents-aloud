import AppKit
import Darwin
import Foundation

@MainActor
final class SystemVoiceBackendDriver: SpeechBackendDriver {
    private final class SystemVoiceJob {
        enum Outcome {
            case running
            case interruptedByApp
        }

        let playbackID: UUID
        let process: Process
        let inputPipe: Pipe
        private var hasClosedInput = false
        private(set) var outcome: Outcome = .running

        init(playbackID: UUID, process: Process, inputPipe: Pipe) {
            self.playbackID = playbackID
            self.process = process
            self.inputPipe = inputPipe
        }

        func write(_ text: String) throws {
            guard let data = text.data(using: .utf8) else {
                return
            }

            try inputPipe.fileHandleForWriting.write(contentsOf: data)
            closeInput()
        }

        func closeInput() {
            guard !hasClosedInput else {
                return
            }

            hasClosedInput = true
            try? inputPipe.fileHandleForWriting.close()
        }

        func pause() {
            guard process.isRunning else {
                return
            }

            // `say` has no pause API, so we suspend the subprocess directly.
            kill(process.processIdentifier, SIGSTOP)
        }

        func resume() {
            guard process.isRunning else {
                return
            }

            kill(process.processIdentifier, SIGCONT)
        }

        func terminate() {
            outcome = .interruptedByApp
            closeInput()

            if process.isRunning {
                process.terminate()
                // pause() suspends the process with SIGSTOP, and a
                // stopped process holds SIGTERM pending without acting
                // on it — so terminating a paused utterance would
                // otherwise leave a suspended `say` alive indefinitely
                // (it even outlives the app). SIGCONT after SIGTERM
                // delivers the pending signal immediately; for a
                // process that isn't stopped it's a no-op.
                kill(process.processIdentifier, SIGCONT)
            }
        }
    }

    private struct SystemVoiceStartError: LocalizedError {
        let description: String

        var errorDescription: String? {
            description
        }
    }

    // Injectable so tests can swap /usr/bin/say for a shell that
    // simulates lifecycle (exits normally, exits with error, runs
    // until stopped) without actually playing audio. The closure
    // receives the per-request wpm so production paths still get
    // `say -r <wpm>`; tests substitute a closure that builds the
    // shell-runner args and ignores the wpm input.
    private let executableURL: URL
    private let argumentsForWordsPerMinute: @MainActor (Int) -> [String]

    private var eventHandler: (@MainActor @Sendable (SpeechDriverEvent) -> Void)?
    private var currentJob: SystemVoiceJob?

    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/say"),
        argumentsForWordsPerMinute: @escaping @MainActor (Int) -> [String] = { wpm in
            ["-r", String(wpm)]
        },
        notificationCenter: NotificationCenter = .default
    ) {
        self.executableURL = executableURL
        self.argumentsForWordsPerMinute = argumentsForWordsPerMinute

        // `say` is a separate process: without this it reads on to the end of
        // the message after the app has quit, with nothing left to stop it.
        notificationCenter.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        }
    }

    var availableVoices: [SpeechVoiceOption] {
        []
    }

    func resolveVoiceIdentifier(_ identifier: String?) -> String? {
        identifier
    }

    func start(
        request: SpeechRequest,
        eventHandler: @escaping @MainActor @Sendable (SpeechDriverEvent) -> Void
    ) throws {
        stop()

        let process = Process()
        let inputPipe = Pipe()
        let errorPipe = Pipe()
        let job = SystemVoiceJob(
            playbackID: request.playbackID,
            process: process,
            inputPipe: inputPipe
        )

        self.eventHandler = eventHandler
        currentJob = job

        process.executableURL = executableURL
        // Args derived per-request from wpm so the Settings slider
        // takes effect on the next utterance — we no longer freeze
        // the rate at construction time.
        process.arguments = argumentsForWordsPerMinute(request.wordsPerMinute)
        process.standardInput = inputPipe
        process.standardError = errorPipe
        let errorOutput = ChildOutputCollector(errorPipe)
        process.terminationHandler = { [weak self] process in
            let terminationStatus = process.terminationStatus
            let terminationReason = process.terminationReason
            // Only a failure needs its explanation, and waiting for it would
            // hold up the next message after a success.
            let succeeded = terminationReason == .exit && terminationStatus == 0
            let standardErrorOutput = succeeded ? nil : Self.singleLine(errorOutput.finish())
            errorOutput.stop()

            Task { @MainActor in
                self?.handleTermination(
                    playbackID: request.playbackID,
                    terminationReason: terminationReason,
                    terminationStatus: terminationStatus,
                    standardErrorOutput: standardErrorOutput
                )
            }
        }

        do {
            try process.run()
            ChildProcess.throwInsteadOfSigPipe(inputPipe.fileHandleForWriting)
            try job.write(Self.withoutEmbeddedCommands(request.text))
            emit(.didStart(request.playbackID))
        } catch {
            let standardErrorOutput = process.isRunning
                ? nil
                : Self.singleLine(errorOutput.finish(timeout: 0.05))
            errorOutput.stop()
            let failureDescription = Self.failureDescription(
                standardErrorOutput: standardErrorOutput,
                fallback: error.localizedDescription
            )
            job.terminate()
            if currentJob?.playbackID == request.playbackID {
                currentJob = nil
            }
            throw SystemVoiceStartError(description: failureDescription)
        }
    }

    func pause() {
        guard let currentJob else {
            return
        }

        currentJob.pause()
        emit(.didPause(currentJob.playbackID))
    }

    func resume() {
        guard let currentJob else {
            return
        }

        currentJob.resume()
        emit(.didResume(currentJob.playbackID))
    }

    func stop() {
        currentJob?.terminate()
        currentJob = nil
    }

    private func handleTermination(
        playbackID: UUID,
        terminationReason: Process.TerminationReason,
        terminationStatus: Int32,
        standardErrorOutput: String?
    ) {
        guard let currentJob, currentJob.playbackID == playbackID else {
            return
        }

        self.currentJob = nil

        guard currentJob.outcome != .interruptedByApp else {
            return
        }

        if terminationReason == .exit, terminationStatus == 0 {
            emit(.didFinish(playbackID))
        } else {
            emit(
                .didFail(
                    playbackID,
                    description: Self.failureDescription(
                        standardErrorOutput: standardErrorOutput,
                        fallback: "Playback failed."
                    )
                )
            )
        }
    }

    private func emit(_ event: SpeechDriverEvent) {
        eventHandler?(event)
    }

    nonisolated private static func singleLine(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
            .nilIfEmpty
    }

    // `say` reads `[[…]]` as embedded speech commands and silently skips
    // whatever is inside, which loses wiki links and shell conditionals.
    nonisolated static func withoutEmbeddedCommands(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[[", with: "")
            .replacingOccurrences(of: "]]", with: "")
    }

    nonisolated private static func failureDescription(
        standardErrorOutput: String?,
        fallback: String
    ) -> String {
        if let standardErrorOutput {
            return standardErrorOutput
        }

        let trimmedFallback = fallback.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedFallback.isEmpty ? "Playback failed." : trimmedFallback
    }
}
