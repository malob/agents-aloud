import Foundation
import Testing
@testable import AgentsAloud

// Stands in for `say`: a shell script that gets the output path as $1 and the
// text on stdin. `$WAV` is a file of real (silent) audio it can copy from, so
// the whole path runs, subprocess and player included, without a sound. Like
// `say`, a script has to keep its output open: the renderer deletes the name.
@MainActor
private struct FakeSay {
    let directory: URL
    let renderer: SystemVoiceRenderer
    let samples: Data

    // Where the renderer puts its files, to check that none are left.
    var outputDirectory: URL { directory.appendingPathComponent("output", isDirectory: true) }

    init(milliseconds: Int = 100, standbyLifetime: Duration = .seconds(120), _ script: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-FakeSay-\(UUID().uuidString)", isDirectory: true)
        let output = directory.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

        // Quiet but not zero, so lost or shifted samples show.
        samples = (0..<(48 * milliseconds)).reduce(into: Data()) { data, index in
            withUnsafeBytes(of: Int16(index % 7).littleEndian) { data.append(contentsOf: $0) }
        }
        let wav = directory.appendingPathComponent("audio.wav")
        try Self.wav(samples).write(to: wav)

        let directoryPath = directory.path
        let fullScript = "WAV='\(wav.path)'; DIR='\(directoryPath)'; \(script)"
        renderer = SystemVoiceRenderer(
            executableURL: URL(fileURLWithPath: "/bin/sh"),
            arguments: { _, outputPath in ["-c", fullScript, "say", outputPath] },
            temporaryDirectory: output,
            standbyLifetime: standbyLifetime
        )
    }

    // The layout `say` writes: a padding chunk before the audio, and a data
    // size that stays zero until the file is finished.
    nonisolated static func wav(_ samples: Data) -> Data {
        var file = Data("RIFF".utf8) + Data(count: 4) + Data("WAVE".utf8)
        file += Data("JUNK".utf8) + Data([5, 0, 0, 0]) + Data(count: 6)
        file += Data("fmt ".utf8) + Data([16, 0, 0, 0]) + Data(count: 16)
        return file + Data("data".utf8) + Data(count: 4) + samples
    }

    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }

    func leftovers() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path)
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}

private let copiesEverything = #"cat > /dev/null; cat "$WAV" > "$1""#

struct WAVPayloadReaderTests {
    @Test(arguments: [1, 3, 7, 64, 100_000])
    func findsTheSamplesHoweverTheFileArrives(readSize: Int) throws {
        let samples = Data((0..<1_000).map { UInt8(truncatingIfNeeded: $0) })
        var remaining = FakeSay.wav(samples)[...]
        var reader = WAVPayloadReader()
        var result = Data()
        while !remaining.isEmpty {
            let chunk = reader.samples(in: Data(remaining.prefix(readSize)))
            // Half a sample would turn everything after it into noise.
            #expect(chunk.count.isMultiple(of: 2))
            result += chunk
            remaining = remaining.dropFirst(readSize)
        }
        #expect(result == samples)
    }
}

@MainActor
struct SystemVoiceRendererTests {
    private func collect(_ fake: FakeSay, _ text: String = "hi") async throws -> Data {
        var received = Data()
        for try await chunk in fake.renderer.audio(for: text, wordsPerMinute: 300) { received += chunk }
        return received
    }

    @Test
    func deliversEverySampleAndLeavesNoFile() async throws {
        let fake = try FakeSay(milliseconds: 1_300, copiesEverything)
        defer { fake.cleanup() }
        #expect(try await collect(fake) == fake.samples)
        #expect(try fake.leftovers() == [])
    }

    @Test
    func firstAudioDoesNotWaitForTheRest() async throws {
        let fake = try FakeSay(
            milliseconds: 1_000,
            #"cat > /dev/null; exec 3> "$1"; head -c 20001 "$WAV" >&3; sleep 2; tail -c +20002 "$WAV" >&3"#
        )
        defer { fake.cleanup() }

        let started = ContinuousClock.now
        var firstAudio: Duration?
        var received = Data()
        for try await chunk in fake.renderer.audio(for: "hi", wordsPerMinute: 300) {
            firstAudio = firstAudio ?? started.duration(to: .now)
            received += chunk
        }
        #expect(try #require(firstAudio) < .milliseconds(1_500))
        #expect(received == fake.samples)
    }

    @Test
    func failureCarriesTheExplanation() async throws {
        let fake = try FakeSay(#"cat > /dev/null; echo "voice not found" >&2; exit 3"#)
        defer { fake.cleanup() }
        await #expect { try await collect(fake) } throws: {
            $0.localizedDescription == "voice not found"
        }
        #expect(try fake.leftovers() == [])

        let missing = SystemVoiceRenderer(executableURL: URL(fileURLWithPath: "/nonexistent/say"))
        await #expect(throws: (any Error).self) {
            for try await _ in missing.audio(for: "hi", wordsPerMinute: 300) {}
        }
    }

    @Test
    func abandoningTheStreamStopsTheRender() async throws {
        let fake = try FakeSay(
            #"trap 'touch "$DIR/stopped"; exit 0' TERM; cat > /dev/null; cat "$WAV" > "$1"; while :; do sleep 0.05; done"#
        )
        defer { fake.cleanup() }
        for try await _ in fake.renderer.audio(for: "hi", wordsPerMinute: 300) { break }
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.file("stopped").path)
        }
        #expect(try fake.leftovers() == [])
    }

    @Test
    func bracketedTextIsSpokenInsteadOfObeyed() async throws {
        let fake = try FakeSay(#"cat > "$DIR/text"; cat "$WAV" > "$1""#)
        defer { fake.cleanup() }
        _ = try await collect(fake, "See [[Project notes]] when [[ -f x ]] holds, not a[0].")
        #expect(
            try String(contentsOf: fake.file("text"), encoding: .utf8)
                == "See Project notes when  -f x  holds, not a[0]."
        )
    }

    // MARK: - A process waiting for its text

    private func launches(_ fake: FakeSay) -> Int {
        (try? String(contentsOf: fake.file("launches"), encoding: .utf8))?.split(separator: "\n").count ?? 0
    }

    @Test
    func preparedProcessSpeaksTheText() async throws {
        // Keeps the one file open, as `say` does.
        let fake = try FakeSay(#"echo run >> "$DIR/launches"; exec 3> "$1"; cat > "$DIR/text"; cat "$WAV" >&3"#)
        defer { fake.cleanup() }
        for _ in 1...3 { fake.renderer.prepare(wordsPerMinute: 300) }
        try await waitUntil { self.launches(fake) == 1 }
        // Its file is already out of sight while it waits.
        try await Task.sleep(for: .milliseconds(200))
        #expect(try fake.leftovers() == [])

        #expect(try await collect(fake, "the text") == fake.samples)
        #expect(launches(fake) == 1)
        #expect(try String(contentsOf: fake.file("text"), encoding: .utf8) == "the text")
        // Used up: the next one starts its own.
        #expect(try await collect(fake, "more") == fake.samples)
        #expect(launches(fake) == 2)
    }

    @Test
    func processWaitingAtAnotherRateIsReplaced() async throws {
        let fake = try FakeSay(#"echo run >> "$DIR/launches"; exec 3> "$1"; cat > /dev/null; cat "$WAV" >&3"#)
        defer { fake.cleanup() }
        fake.renderer.prepare(wordsPerMinute: 200)
        try await waitUntil { self.launches(fake) == 1 }
        #expect(try await collect(fake) == fake.samples)
        #expect(launches(fake) == 2)
    }

    @Test
    func askingAgainKeepsTheProcessWaiting() async throws {
        let fake = try FakeSay(
            standbyLifetime: .milliseconds(1_500),
            #"trap 'touch "$DIR/stopped"; exit 0' TERM; echo run >> "$DIR/launches"; : > "$1"; while :; do sleep 0.05; done"#
        )
        defer { fake.cleanup() }
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(2_500) {
            fake.renderer.prepare(wordsPerMinute: 300)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(launches(fake) == 1)
        #expect(!FileManager.default.fileExists(atPath: fake.file("stopped").path))

        // Nobody is asking any more.
        try await waitUntil(timeout: .seconds(5)) {
            FileManager.default.fileExists(atPath: fake.file("stopped").path)
        }
    }

    @Test
    func unusedProcessGoesAway() async throws {
        let fake = try FakeSay(
            standbyLifetime: .milliseconds(200),
            #"trap 'touch "$DIR/stopped"; exit 0' TERM; : > "$1"; while :; do sleep 0.05; done"#
        )
        defer { fake.cleanup() }
        fake.renderer.prepare(wordsPerMinute: 300)
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.file("stopped").path)
        }
        #expect(try fake.leftovers() == [])
    }
}

@MainActor
private final class EventRecorder {
    private(set) var events: [SpeechDriverEvent] = []
    private(set) var ended: ContinuousClock.Instant?

    func record(_ event: SpeechDriverEvent) {
        events.append(event)
        switch event {
        case .didFinish, .didFail: ended = .now
        case .didPause, .didResume: break
        }
    }
}

// The time limit turns a stalled audio clock (no output device) into a failure
// instead of a hang, as in StreamingAudioPlayerTests.
@Suite(.timeLimit(.minutes(1)), .playsAudio)
@MainActor
struct SystemVoiceBackendDriverTests {
    private func request(_ text: String = "hi") -> SpeechRequest {
        SpeechRequest(
            playbackID: UUID(),
            messageID: "m-\(UUID().uuidString)",
            text: text,
            voiceIdentifier: nil,
            wordsPerMinute: 350
        )
    }

    @Test
    func startsAtOnceAndFinishes() async throws {
        let fake = try FakeSay(copiesEverything)
        defer { fake.cleanup() }
        let driver = SystemVoiceBackendDriver(renderer: fake.renderer)
        let recorder = EventRecorder()
        let request = request()

        try driver.start(request: request, eventHandler: recorder.record)
        #expect(recorder.events.isEmpty)
        try await waitUntil(timeout: .seconds(5)) { recorder.ended != nil }
        #expect(recorder.events == [.didFinish(request.playbackID)])
    }

    @Test
    func pausingHoldsThePlaceHoweverLong() async throws {
        let fake = try FakeSay(milliseconds: 2_000, copiesEverything)
        defer { fake.cleanup() }
        let player = StreamingAudioPlayer()
        let driver = SystemVoiceBackendDriver(
            renderer: fake.renderer,
            playback: StreamedSpeechPlayback(player: player)
        )
        let recorder = EventRecorder()
        let request = request()
        let started = ContinuousClock.now

        try driver.start(request: request, eventHandler: recorder.record)
        try await waitUntil { (player.position ?? 0) > 0 }
        for _ in 1...3 {
            try await Task.sleep(for: .milliseconds(100))
            driver.pause()
            let position = try #require(player.position)
            try await Task.sleep(for: .milliseconds(700))
            #expect(player.position == position)
            driver.resume()
        }
        try await waitUntil(timeout: .seconds(5)) { recorder.ended != nil }

        // Two seconds of audio plus 2.1 paused: nothing skipped, nothing repeated.
        let elapsed = started.duration(to: try #require(recorder.ended))
        #expect(elapsed > .milliseconds(4_050))
        #expect(elapsed < .milliseconds(6_500))
        #expect(recorder.events.last == .didFinish(request.playbackID))
    }

    @Test
    func pausingBeforeTheFirstSoundHoldsItBack() async throws {
        let fake = try FakeSay(milliseconds: 200, #"cat > /dev/null; sleep 0.3; cat "$WAV" > "$1""#)
        defer { fake.cleanup() }
        let driver = SystemVoiceBackendDriver(renderer: fake.renderer)
        let recorder = EventRecorder()

        try driver.start(request: request(), eventHandler: recorder.record)
        driver.pause()
        try await Task.sleep(for: .milliseconds(1_200))
        #expect(recorder.ended == nil)
        driver.resume()
        try await waitUntil(timeout: .seconds(5)) { recorder.ended != nil }
    }

    @Test
    func stoppingWhilePausedEndsTheRenderQuietly() async throws {
        let fake = try FakeSay(
            #"trap 'touch "$DIR/stopped"; exit 0' TERM; cat > /dev/null; cat "$WAV" > "$1"; while :; do sleep 0.05; done"#
        )
        defer { fake.cleanup() }
        let driver = SystemVoiceBackendDriver(renderer: fake.renderer)
        let recorder = EventRecorder()
        let request = request()

        try driver.start(request: request, eventHandler: recorder.record)
        try await Task.sleep(for: .milliseconds(200))
        driver.pause()
        driver.stop()
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.file("stopped").path)
        }
        #expect(recorder.events == [.didPause(request.playbackID)])
    }

    @Test
    func aNewMessageReplacesTheOldOne() async throws {
        let fake = try FakeSay(milliseconds: 400, copiesEverything)
        defer { fake.cleanup() }
        let driver = SystemVoiceBackendDriver(renderer: fake.renderer)
        let recorder = EventRecorder()
        let first = request("first"), second = request("second")

        try driver.start(request: first, eventHandler: recorder.record)
        try driver.start(request: second, eventHandler: recorder.record)
        try await waitUntil(timeout: .seconds(5)) { recorder.ended != nil }
        #expect(recorder.events == [
            .didFinish(second.playbackID),
        ])
    }

    @Test
    func failureIsReportedWithItsReason() async throws {
        let fake = try FakeSay(#"cat > /dev/null; echo "no such voice" >&2; exit 1"#)
        defer { fake.cleanup() }
        let driver = SystemVoiceBackendDriver(renderer: fake.renderer)
        let recorder = EventRecorder()
        let request = request()

        try driver.start(request: request, eventHandler: recorder.record)
        try await waitUntil(timeout: .seconds(5)) { recorder.ended != nil }
        #expect(recorder.events.last == .didFail(request.playbackID, description: "no such voice"))
    }
}
