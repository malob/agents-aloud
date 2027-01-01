import CoreMedia
import Foundation
import Testing
@testable import AgentsAloud

// The completion-based tests await the renderer's media-time boundary
// observer, which only fires while the audio device clock advances.
// In environments without real audio output (sandboxed background
// tasks, some CI) the clock stalls and the await would hang the suite
// forever — Swift Testing has no default per-test timeout. The time
// limit converts that hang into a diagnosable failure.
@Suite(.timeLimit(.minutes(1)), .playsAudio)
struct StreamingAudioPlayerTests {
    // 0.1s of 44.1kHz mono 16-bit silence. Audibly nothing; safe to run
    // during `swift test` without speaker noise.
    private func silencePCM(milliseconds: Int) -> Data {
        let sampleRate = 44_100
        let sampleCount = (sampleRate * milliseconds) / 1000
        let zeros = [Int16](repeating: 0, count: sampleCount)
        return zeros.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    @Test
    @MainActor
    func playsShortStreamToCompletion() async throws {
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(silencePCM(milliseconds: 100))
        continuation.finish()

        try await withCheckedThrowingContinuation { (cc: CheckedContinuation<Void, Error>) in
            do {
                try player.play(
                    stream: stream,
                    sampleRate: 44_100,
                    onFinish: { cc.resume() },
                    onError: { cc.resume(throwing: $0) }
                )
            } catch {
                cc.resume(throwing: error)
            }
        }

        #expect(player.isIdle)
    }

    @Test
    @MainActor
    func playsToCompletionAtAcceleratedRate() async throws {
        // Exercises the rate path end to end: if the synchronizer
        // never starts, or the boundary observer lands wrong, the
        // finish callback never fires and this test times out.
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(silencePCM(milliseconds: 200))
        continuation.finish()

        try await withCheckedThrowingContinuation { (cc: CheckedContinuation<Void, Error>) in
            do {
                try player.play(
                    stream: stream,
                    sampleRate: 44_100,
                    rate: 2.0,
                    onFinish: { cc.resume() },
                    onError: { cc.resume(throwing: $0) }
                )
            } catch {
                cc.resume(throwing: error)
            }
        }

        #expect(player.isIdle)
    }

    @Test
    @MainActor
    func acceleratedRateShortensWallClockPlayback() async throws {
        // Four seconds of audio at 4x takes one second of media time plus
        // whatever the audio device needs to start, which is 0.25s alone and
        // up to a second with other suites playing. The bounds sit well clear
        // of that: "rate silently not applied" takes 4s or more, "finished
        // without actually playing" returns near-instantly.
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(silencePCM(milliseconds: 4_000))
        continuation.finish()

        let start = ContinuousClock.now
        try await withCheckedThrowingContinuation { (cc: CheckedContinuation<Void, Error>) in
            do {
                try player.play(
                    stream: stream,
                    sampleRate: 44_100,
                    rate: 4.0,
                    onFinish: { cc.resume() },
                    onError: { cc.resume(throwing: $0) }
                )
            } catch {
                cc.resume(throwing: error)
            }
        }
        let elapsed = ContinuousClock.now - start

        #expect(elapsed < .seconds(3))
        #expect(elapsed > .seconds(0.7))
    }

    @Test
    @MainActor
    func lateAudioIsPlayedInFullInsteadOfClipped() async throws {
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        var finishedAt: ContinuousClock.Instant?
        try player.play(
            stream: stream,
            sampleRate: 44_100,
            onFinish: { finishedAt = .now },
            onError: { Issue.record($0) }
        )

        // The second chunk arrives long after the clock has passed its start
        // and its end. Left there, it would count as already played.
        continuation.yield(silencePCM(milliseconds: 100))
        try await Task.sleep(for: .milliseconds(1_200))
        let resumed = ContinuousClock.now
        continuation.yield(silencePCM(milliseconds: 500))
        continuation.finish()

        try await waitUntil(timeout: .seconds(5)) { finishedAt != nil }
        #expect(try #require(finishedAt) - resumed > .milliseconds(450))
    }

    // MARK: - Jumping

    @MainActor
    private final class Jumpable {
        let player = StreamingAudioPlayer()
        let continuation: AsyncThrowingStream<Data, Error>.Continuation
        private(set) var hasFinished = false

        init(rate: Double = 1) throws {
            let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
            self.continuation = continuation
            try player.play(
                stream: stream,
                sampleRate: 44_100,
                rate: rate,
                onFinish: { [weak self] in self?.hasFinished = true },
                onError: { Issue.record($0) }
            )
        }

        func waitForSound() async throws {
            try await waitUntil { (self.player.position ?? 0) > 0.05 }
        }
    }

    @Test
    @MainActor
    func jumpsMoveThePositionBothWays() async throws {
        let speech = try Jumpable()
        for _ in 1...20 { speech.continuation.yield(silencePCM(milliseconds: 500)) }
        speech.continuation.finish()
        try await speech.waitForSound()

        let start = try #require(speech.player.position)
        speech.player.jump(by: 5)
        let ahead = try #require(speech.player.position)
        #expect(abs(ahead - start - 5) < 0.2)
        speech.player.jump(by: -3)
        #expect(abs(try #require(speech.player.position) - ahead + 3) < 0.2)
        // The beginning is as far back as it goes.
        speech.player.jump(by: -60)
        #expect(try #require(speech.player.position) < 0.2)

        // It keeps playing from there, and still knows where the end is.
        speech.player.jump(by: 9.7)
        try await waitUntil { speech.hasFinished }
    }

    @Test
    @MainActor
    func jumpsCountListeningTimeWhenSpedUp() async throws {
        let speech = try Jumpable(rate: 2)
        speech.continuation.yield(silencePCM(milliseconds: 20_000))
        try await speech.waitForSound()
        let start = try #require(speech.player.position)
        speech.player.jump(by: 5)
        #expect(abs(try #require(speech.player.position) - start - 10) < 0.3)
        speech.player.stop()
    }

    @Test
    @MainActor
    func jumpingPastTheEndFinishes() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 3_000))
        speech.continuation.finish()
        try await speech.waitForSound()
        // Until the stream has ended, the end isn't known.
        try await Task.sleep(for: .milliseconds(50))
        speech.player.jump(by: 5)
        #expect(speech.hasFinished)
        #expect(speech.player.isIdle)
    }

    @Test
    @MainActor
    func jumpingWhilePausedStaysPaused() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 3_000))
        speech.continuation.finish()
        try await speech.waitForSound()
        speech.player.pause()

        speech.player.jump(by: 1)
        let position = try #require(speech.player.position)
        try await Task.sleep(for: .milliseconds(300))
        #expect(speech.player.position == position)

        // Past the end too: moving on to the next message is for resume.
        speech.player.jump(by: 30)
        try await Task.sleep(for: .milliseconds(600))
        #expect(speech.player.isPaused)
        #expect(!speech.hasFinished)
        speech.player.resume()
        try await waitUntil { speech.hasFinished }
    }

    @Test
    @MainActor
    func jumpingAheadOfTheAudioWaitsForIt() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 1_000))
        try await speech.waitForSound()
        speech.player.jump(by: 5)
        let target = try #require(speech.player.position)
        try await Task.sleep(for: .milliseconds(300))
        #expect(speech.player.position == target)

        // Not there yet, then past it.
        speech.continuation.yield(silencePCM(milliseconds: 2_000))
        try await Task.sleep(for: .milliseconds(200))
        #expect(speech.player.position == target)
        speech.continuation.yield(silencePCM(milliseconds: 3_000))
        try await waitUntil { (speech.player.position ?? 0) > target + 0.05 }
        speech.continuation.finish()
        try await waitUntil(timeout: .seconds(4)) { speech.hasFinished }
    }

    @Test
    @MainActor
    func jumpingPastAnEndThatIsNotKnownYetFinishesOnceItIs() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 1_000))
        try await speech.waitForSound()
        speech.player.jump(by: 30)
        #expect(!speech.hasFinished)
        // Back again before the rest arrives.
        speech.player.jump(by: -60)
        #expect(try #require(speech.player.position) < 0.2)
        speech.player.jump(by: 30)
        speech.continuation.finish()
        try await waitUntil { speech.hasFinished }
    }

    // MARK: - Ending while paused

    @Test
    @MainActor
    func streamEndingWhilePausedStaysPaused() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 200))
        // The audio runs dry with more apparently on its way.
        try await waitUntil { (speech.player.position ?? 0) >= 0.2 }
        speech.player.pause()
        speech.continuation.finish()

        try await Task.sleep(for: .milliseconds(500))
        #expect(speech.player.isPaused)
        #expect(!speech.hasFinished)
        speech.player.resume()
        try await waitUntil { speech.hasFinished }
    }

    @Test
    @MainActor
    func audioThatNeverCameIsAFailure() async throws {
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        var finished = false
        var failure: Error?
        try player.play(
            stream: stream,
            sampleRate: 44_100,
            onFinish: { finished = true },
            onError: { failure = $0 }
        )
        continuation.finish()
        try await waitUntil { finished || failure != nil }
        #expect(!finished)
        #expect(failure as? StreamingAudioPlayer.PlayerError == .noAudio)
    }

    // macOS drops what is playing when the output device changes, and reports
    // it a little later. The clock runs on meanwhile.
    @Test
    @MainActor
    func recoversFromWhereTheSoundStopped() async throws {
        let speech = try Jumpable()
        speech.continuation.yield(silencePCM(milliseconds: 5_000))
        try await waitUntil { (speech.player.position ?? 0) > 0.8 }

        let renderer = try #require(Mirror(reflecting: speech.player).children.first { $0.label == "renderer" }?.value)
        NotificationCenter.default.post(
            name: Notification.Name("AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification"),
            object: renderer,
            userInfo: ["AVSampleBufferAudioRendererFlushTimeKey": NSValue(time: CMTime(value: 300, timescale: 1_000))]
        )
        let position = try #require(speech.player.position)
        #expect(position >= 0.3)
        #expect(position < 0.5)
        speech.player.stop()
    }

    @Test
    @MainActor
    func stopBeforeFinishSuppressesCallbacks() async throws {
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        // Large buffer so playback takes real time
        continuation.yield(silencePCM(milliseconds: 2_000))

        var finishedCalls = 0
        var errorCalls = 0
        try player.play(
            stream: stream,
            sampleRate: 44_100,
            onFinish: { finishedCalls += 1 },
            onError: { _ in errorCalls += 1 }
        )
        #expect(player.isPlaying)

        // Let a couple of buffers get scheduled, then stop.
        try await Task.sleep(for: .milliseconds(50))
        player.stop()
        continuation.finish()

        #expect(player.isIdle)

        // Wait past the natural completion time to confirm no late callback fires.
        try await Task.sleep(for: .milliseconds(200))
        #expect(finishedCalls == 0)
        #expect(errorCalls == 0)
    }

    @Test
    @MainActor
    func pauseAndResumeTransitionState() async throws {
        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(silencePCM(milliseconds: 500))

        try player.play(
            stream: stream,
            sampleRate: 44_100,
            onFinish: {},
            onError: { _ in }
        )
        #expect(player.isPlaying)

        player.pause()
        #expect(player.isPaused)

        player.resume()
        #expect(player.isPlaying)

        // pause() from .paused should be a no-op, not a state flip
        player.pause()
        player.pause()
        #expect(player.isPaused)

        player.stop()
        continuation.finish()
        #expect(player.isIdle)
    }

    @Test
    @MainActor
    func streamErrorFiresOnError() async throws {
        struct SyntheticError: Error, Equatable {}

        let player = StreamingAudioPlayer()
        let (stream, continuation) = AsyncThrowingStream<Data, Error>.makeStream()
        continuation.yield(silencePCM(milliseconds: 20))
        continuation.finish(throwing: SyntheticError())

        try await withCheckedThrowingContinuation { (cc: CheckedContinuation<Void, Error>) in
            do {
                try player.play(
                    stream: stream,
                    sampleRate: 44_100,
                    onFinish: { cc.resume(throwing: SyntheticError()) },
                    onError: { _ in cc.resume() }
                )
            } catch {
                cc.resume(throwing: error)
            }
        }

        #expect(player.isIdle)
    }
}
