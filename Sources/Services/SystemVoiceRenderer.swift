import Foundation
import OSLog
import Synchronization

// Turns text into PCM with `say`, which is the only way to use the Siri voice
// the user picked in System Settings: Apple's speech APIs don't offer it.
//
// `say` writes a file instead of playing the audio itself, because it has no
// way to pause. The app used to freeze the process mid-sound (SIGSTOP), which
// was unreliable in use; now pausing is the player's job. The file is read while it grows, so the
// first audio is available in about half a second whatever the length; `say`
// renders 5-8 times faster than the result plays (macOS 27, Siri voice).
//
// More than a third of that half second is `say` starting up, so `prepare` has
// one running and waiting before the text is ready.
@MainActor
final class SystemVoiceRenderer {
    nonisolated static let sampleRate: Double = 48_000

    private nonisolated static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "SystemVoiceRenderer")
    // Half a second of audio per buffer, however much arrived at once.
    private nonisolated static let chunkSize = Int(sampleRate) * MemoryLayout<Int16>.size / 2

    typealias Arguments = (_ wordsPerMinute: Int, _ outputPath: String) -> [String]

    private let executableURL: URL
    private let arguments: Arguments
    private let temporaryDirectory: URL
    private let standbyLifetime: Duration

    private var standby: SayProcess?
    private var standbyExpiry: Task<Void, Never>?
    private var standbyDeadline = ContinuousClock.now

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    // Injectable so tests can stand in a shell script for `say`.
    init(
        executableURL: URL = URL(fileURLWithPath: "/usr/bin/say"),
        arguments: @escaping Arguments = { wordsPerMinute, outputPath in
            [
                "-r", String(wordsPerMinute),
                "-o", outputPath,
                "--data-format=LEI16@\(Int(SystemVoiceRenderer.sampleRate))",
                "-f", "-",
            ]
        },
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        standbyLifetime: Duration = .seconds(120)
    ) {
        self.executableURL = executableURL
        self.arguments = arguments
        self.temporaryDirectory = temporaryDirectory
        self.standbyLifetime = standbyLifetime
    }

    // Call while text is on its way. Cheap to repeat: a waiting process at the
    // right rate is kept. It goes away once nobody has called for a while.
    func prepare(wordsPerMinute: Int) {
        if usableStandby(wordsPerMinute: wordsPerMinute) == nil {
            discardStandby()
            standby = try? launch(wordsPerMinute: wordsPerMinute)
        }
        guard let process = standby else { return }
        standbyDeadline = .now + standbyLifetime
        standbyExpiry?.cancel()
        standbyExpiry = Task { [weak self, standbyDeadline] in
            // `say` creates its file while it waits. Claiming it now means a
            // crash can't leave it behind.
            while !Task.isCancelled, process.isRunning, !process.claimOutput() {
                try? await Task.sleep(for: .milliseconds(50))
            }
            try? await Task.sleep(until: standbyDeadline)
            guard !Task.isCancelled else { return }
            self?.discardStandby()
        }
    }

    // One past its deadline doesn't count, even if it is still there. That is
    // how the Mac finds it after sleeping, which no `say` has been tried with.
    private func usableStandby(wordsPerMinute: Int) -> SayProcess? {
        guard let standby, standby.isRunning,
              standby.wordsPerMinute == wordsPerMinute,
              ContinuousClock.now < standbyDeadline else { return nil }
        return standby
    }

    func discardStandby() {
        standbyExpiry?.cancel()
        standbyExpiry = nil
        standby?.end()
        standby = nil
    }

    private func launch(wordsPerMinute: Int) throws -> SayProcess {
        try SayProcess(
            executableURL: executableURL,
            arguments: arguments,
            wordsPerMinute: wordsPerMinute,
            temporaryDirectory: temporaryDirectory
        )
    }

    private func takeProcess(wordsPerMinute: Int) throws -> (process: SayProcess, wasWaiting: Bool) {
        guard let waiting = usableStandby(wordsPerMinute: wordsPerMinute) else {
            discardStandby()
            return (try launch(wordsPerMinute: wordsPerMinute), false)
        }
        standbyExpiry?.cancel()
        standbyExpiry = nil
        standby = nil
        return (waiting, true)
    }

    // Ending or cancelling the stream stops the render.
    func audio(for text: String, wordsPerMinute: Int) -> AsyncThrowingStream<Data, Error> {
        let started = ContinuousClock.now
        let taken = Result { try takeProcess(wordsPerMinute: wordsPerMinute) }
        return AsyncThrowingStream { continuation in
            let render = Task.detached(priority: .userInitiated) {
                do {
                    let (process, wasWaiting) = try taken.get()
                    defer { process.end() }
                    var isFirstChunk = true
                    try await Self.render(text, with: process) { chunk in
                        if isFirstChunk {
                            isFirstChunk = false
                            // Time to first word is the number that matters
                            // most here. Logged at a level that persists, so a
                            // slowdown after a macOS update can be looked up.
                            let elapsed = started.duration(to: .now)
                            Self.logger.notice("First audio for \(text.count, privacy: .public) characters after \(elapsed, privacy: .public) (say was waiting: \(wasWaiting, privacy: .public))")
                        }
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in render.cancel() }
        }
    }

    private nonisolated static func render(
        _ text: String,
        with process: SayProcess,
        yield: (Data) -> Void
    ) async throws {
        process.speak(withoutEmbeddedCommands(text))

        var payload = WAVPayloadReader()
        while true {
            // Checked before reading: what is read after the exit is the end.
            let hasExited = !process.isRunning
            if process.claimOutput() {
                var samples = payload.samples(in: try process.readOutput())[...]
                while !samples.isEmpty {
                    yield(Data(samples.prefix(chunkSize)))
                    samples = samples.dropFirst(chunkSize)
                }
            }
            if hasExited { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        guard process.succeeded else {
            throw Failure(errorDescription: process.explanation.nilIfEmpty ?? "The system voice failed.")
        }
    }

    // `say` reads `[[…]]` as embedded speech commands and silently skips
    // whatever is inside, which loses wiki links and shell conditionals.
    nonisolated static func withoutEmbeddedCommands(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[[", with: "")
            .replacingOccurrences(of: "]]", with: "")
    }
}

// One run of `say`: started, then given its text once, then read until it exits.
//
// @unchecked Sendable: used by one task at a time (the standby's, then the
// render's) apart from the output handle, which both may claim.
private final class SayProcess: @unchecked Sendable {
    let wordsPerMinute: Int
    private let process = Process()
    private let input = Pipe()
    private let errorOutput: ChildOutputCollector
    private let outputURL: URL
    private let output = Mutex<FileHandle?>(nil)

    init(
        executableURL: URL,
        arguments: SystemVoiceRenderer.Arguments,
        wordsPerMinute: Int,
        temporaryDirectory: URL
    ) throws {
        self.wordsPerMinute = wordsPerMinute
        outputURL = temporaryDirectory
            .appendingPathComponent("AgentsAloud-speech-\(UUID().uuidString).wav", isDirectory: false)
        let errors = Pipe()
        errorOutput = ChildOutputCollector(errors)
        process.executableURL = executableURL
        process.arguments = arguments(wordsPerMinute, outputURL.path)
        process.standardInput = input
        process.standardError = errors
        do {
            try ChildProcess.launch(process)
        } catch {
            errorOutput.stop()
            throw error
        }
        ChildProcess.throwInsteadOfSigPipe(input.fileHandleForWriting)
    }

    var isRunning: Bool { process.isRunning }
    var succeeded: Bool { process.terminationReason == .exit && process.terminationStatus == 0 }
    var explanation: String {
        String(decoding: errorOutput.finish(), as: UTF8.self).trimmed.replacingOccurrences(of: "\n", with: " ")
    }

    // If `say` is already gone the write fails, and its exit status explains
    // why better than the broken pipe does.
    func speak(_ text: String) {
        try? input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try? input.fileHandleForWriting.close()
    }

    // Opens the output as soon as `say` has created it, and deletes its name.
    // Both ends keep working on the open file, and nothing is left behind
    // however this ends. False while there is no file yet.
    func claimOutput() -> Bool {
        output.withLock { handle in
            if handle == nil, let opened = try? FileHandle(forReadingFrom: outputURL) {
                handle = opened
                try? FileManager.default.removeItem(at: outputURL)
            }
            return handle != nil
        }
    }

    func readOutput() throws -> Data {
        try output.withLock { try $0?.readToEnd() } ?? Data()
    }

    func end() {
        errorOutput.stop()
        try? input.fileHandleForWriting.close()
        ChildProcess.terminateThenKill(process)
        try? FileManager.default.removeItem(at: outputURL)
    }
}

// Picks the samples out of a 16-bit mono WAV file that is still being written.
struct WAVPayloadReader {
    private var header = Data()
    private var hasReachedSamples = false
    // Half a sample, when a read ended in the middle of one.
    private var oddByte = Data()

    mutating func samples(in written: Data) -> Data {
        var samples = oddByte
        if hasReachedSamples {
            samples.append(written)
        } else {
            header.append(written)
            guard let start = Self.startOfSamples(in: header) else { return Data() }
            hasReachedSamples = true
            samples.append(header[start...])
            header = Data()
        }
        oddByte = samples.count.isMultiple(of: 2) ? Data() : Data(samples.suffix(1))
        return samples.dropLast(oddByte.count)
    }

    // "RIFF", size, "WAVE", then chunks of (name, size, contents). The sizes of
    // the file and of the "data" chunk are only filled in at the end, so the
    // samples are taken to run to the end of the file.
    private static func startOfSamples(in header: Data) -> Int? {
        var offset = 12
        while header.count >= offset + 8 {
            let name = header[offset..<(offset + 4)]
            if name.elementsEqual("data".utf8) { return offset + 8 }
            let size = header[(offset + 4)..<(offset + 8)].reversed().reduce(0) { $0 << 8 | Int($1) }
            offset += 8 + size + size % 2
        }
        return nil
    }
}
