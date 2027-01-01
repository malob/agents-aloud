import Foundation
import OSLog

// Turns text into PCM with `say`, which is the only way to use the Siri voice
// the user picked in System Settings: Apple's speech APIs don't offer it.
//
// `say` writes a file instead of playing the audio itself, because it has no
// way to pause. The app used to freeze the process mid-sound (SIGSTOP), which
// was unreliable in use; now pausing is the player's job. The file is read while it grows, so the
// first audio is available in about half a second whatever the length; `say`
// renders 5-8 times faster than the result plays (macOS 27, Siri voice).
struct SystemVoiceRenderer: Sendable {
    static let sampleRate: Double = 48_000

    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "SystemVoiceRenderer")
    // Half a second of audio per buffer, however much arrived at once.
    private static let chunkSize = Int(sampleRate) * MemoryLayout<Int16>.size / 2

    // Injectable so tests can stand in a shell script for `say`.
    var executableURL = URL(fileURLWithPath: "/usr/bin/say")
    var arguments: @Sendable (_ wordsPerMinute: Int, _ outputPath: String) -> [String] = { wordsPerMinute, outputPath in
        [
            "-r", String(wordsPerMinute),
            "-o", outputPath,
            "--data-format=LEI16@\(Int(sampleRate))",
            "-f", "-",
        ]
    }
    var temporaryDirectory = FileManager.default.temporaryDirectory

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    // Ending or cancelling the stream stops the render.
    func audio(for text: String, wordsPerMinute: Int) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let render = Task.detached(priority: .userInitiated) {
                do {
                    try await self.render(text, wordsPerMinute: wordsPerMinute) { chunk in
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

    private func render(
        _ text: String,
        wordsPerMinute: Int,
        yield: (Data) -> Void
    ) async throws {
        let started = ContinuousClock.now
        let outputURL = temporaryDirectory
            .appendingPathComponent("AgentsAloud-speech-\(UUID().uuidString).wav", isDirectory: false)
        let process = Process()
        let inputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = executableURL
        process.arguments = arguments(wordsPerMinute, outputURL.path)
        process.standardInput = inputPipe
        process.standardError = errorPipe
        let errorOutput = ChildOutputCollector(errorPipe)
        defer {
            errorOutput.stop()
            ChildProcess.terminateThenKill(process)
            try? FileManager.default.removeItem(at: outputURL)
        }

        try process.run()
        // If `say` is already gone the write fails, and its exit status below
        // explains why better than the broken pipe does.
        ChildProcess.throwInsteadOfSigPipe(inputPipe.fileHandleForWriting)
        try? inputPipe.fileHandleForWriting.write(contentsOf: Data(Self.withoutEmbeddedCommands(text).utf8))
        try? inputPipe.fileHandleForWriting.close()

        var payload = WAVPayloadReader()
        var file: FileHandle?
        var isFirstChunk = true
        while true {
            // Checked before reading: what is read after the exit is the end.
            let hasExited = !process.isRunning
            if file == nil, let opened = try? FileHandle(forReadingFrom: outputURL) {
                file = opened
                // Both ends keep working on the open file, and nothing is left
                // behind however this ends, a crash included.
                try? FileManager.default.removeItem(at: outputURL)
            }
            if let written = try file?.readToEnd() {
                var samples = payload.samples(in: written)[...]
                if isFirstChunk, !samples.isEmpty {
                    isFirstChunk = false
                    // Time to first word is the number that matters most here.
                    // Logged at a level that persists, so a slowdown after a
                    // macOS update can be looked up.
                    let elapsed = started.duration(to: .now)
                    Self.logger.notice("First audio for \(text.count, privacy: .public) characters after \(elapsed, privacy: .public)")
                }
                while !samples.isEmpty {
                    yield(Data(samples.prefix(Self.chunkSize)))
                    samples = samples.dropFirst(Self.chunkSize)
                }
            }
            if hasExited { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            let explanation = String(decoding: errorOutput.finish(), as: UTF8.self)
                .trimmed
                .replacingOccurrences(of: "\n", with: " ")
            throw Failure(errorDescription: explanation.nilIfEmpty ?? "The system voice failed.")
        }
    }

    // `say` reads `[[…]]` as embedded speech commands and silently skips
    // whatever is inside, which loses wiki links and shell conditionals.
    static func withoutEmbeddedCommands(_ text: String) -> String {
        text
            .replacingOccurrences(of: "[[", with: "")
            .replacingOccurrences(of: "]]", with: "")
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
