import Foundation
import Testing
@testable import AgentsAloud

// Helper: build a controller wired to a single fake driver (acting as
// the SystemVoice driver, since that's the post-AVSpeech default
// backend) plus an optional controllable processor. Default processor
// is passthrough so tests that don't care about rewrite timing get
// near-instant .ready items (still one Task-yield away from sync).
@MainActor
private func makeController(
    processor: any SpeechTextProcessor = PassthroughSpeechProcessor()
) -> (controller: SpeechController, fakeDriver: FakeSpeechBackendDriver) {
    let fakeDriver = FakeSpeechBackendDriver(
        availableVoices: [
            SpeechVoiceOption(id: "voice-1", name: "Voice One", language: "en-US")
        ]
    )
    let controller = SpeechController(
        systemVoiceDriver: fakeDriver,
        speechTextProcessor: processor
    )
    return (controller, fakeDriver)
}

@Suite
struct SpeechControllerTests {

    // MARK: - Basic playback via insertAuto / insertManual

    @Test
    @MainActor
    func insertAutoOnIdleStartsPlaybackAfterRewriteCompletes() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "Queued first", sessionID: "s")

        // Passthrough rewrite lands via a Task hop — wait for it.
        try await waitUntil { controller.currentMessageID == "m1" }
        #expect(fakeDriver.startedRequests.count == 1)
        #expect(fakeDriver.startedRequests.first?.messageID == "m1")
    }

    @Test
    @MainActor
    func finishingCurrentPlaybackAdvancesToNext() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")

        try await waitUntil { controller.currentMessageID == "m1" }
        try await waitUntil { controller.queue.first?.id == "m2" && controller.queue.first?.readyText != nil }

        let firstPlaybackID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(firstPlaybackID))

        try await waitUntil { controller.currentMessageID == "m2" }
        #expect(fakeDriver.startedRequests.count == 2)
    }

    // MARK: - Manual vs Auto insert ordering

    @Test
    @MainActor
    func manualInsertKeepsClickOrderAheadOfAutomaticWork() async throws {
        let (controller, fakeDriver) = makeController()

        // m1 starts playing (manual, idle → speak).
        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        // Preparing x does not reserve its playback slot.
        controller.insertAuto(messageID: "x", sourceText: "X", sessionID: "s")
        controller.insertAuto(messageID: "y", sourceText: "Y", sessionID: "s")
        // Manual clicks stay FIFO ahead of both automatic items.
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")
        controller.insertManual(messageID: "m3", sourceText: "M3", sessionID: "s")

        #expect(controller.queue.map(\.id) == ["m2", "m3", "x", "y"])

        // Manual priority takes effect at the next message boundary.
        let m1ID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(m1ID))
        try await waitUntil { controller.currentMessageID == "m2" }
    }

    @Test
    @MainActor
    func manualSequenceStaysContiguousAheadOfAutomaticWork() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        // Live Speak starts preparing x while manual audio is playing.
        controller.insertAuto(messageID: "x", sourceText: "X", sessionID: "s")

        // Speak from Here keeps its entire block ahead of x.
        controller.insertManualSequence([
            (messageID: "b", sourceText: "B", sessionID: "s"),
            (messageID: "c", sourceText: "C", sessionID: "s"),
            (messageID: "d", sourceText: "D", sessionID: "s"),
        ])

        #expect(controller.queue.map(\.id) == ["b", "c", "d", "x"])

        let m1ID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(m1ID))
        try await waitUntil { controller.currentMessageID == "b" }
    }

    @Test
    @MainActor
    func autoInsertWhileManualQueuedGoesAtTail() async throws {
        let (controller, _) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")
        controller.insertAuto(messageID: "x", sourceText: "X", sessionID: "s")

        #expect(controller.queue.map(\.id) == ["m2", "x"])
    }

    // MARK: - Dedupe

    @Test
    @MainActor
    func insertManualDedupesAgainstActiveAndQueuedMessages() async throws {
        let (controller, _) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        // Second click on the already-playing message: no-op.
        controller.insertManual(messageID: "m1", sourceText: "First", sessionID: "s")

        controller.insertManual(messageID: "m2", sourceText: "Second", sessionID: "s")
        // Second click on a queued message: also no-op.
        controller.insertManual(messageID: "m2", sourceText: "Second", sessionID: "s")

        #expect(controller.queue.map(\.id) == ["m2"])
        #expect(controller.currentMessageID == "m1")
    }

    // MARK: - Rewrite state exposed to UI

    @Test
    @MainActor
    func isRewritingReflectsRewriteStateForQueuedItems() async throws {
        let processor = ControllableSpeechTextProcessor()
        let (controller, _) = makeController(processor: processor)

        controller.insertManual(messageID: "m1", sourceText: "First", sessionID: "s")

        // Wait for the rewrite to reach the processor fixture.
        try await waitUntil { processor.pendingCount == 1 }
        // m1 is in-flight rewrite — still in queue, label should show.
        #expect(controller.status(for: "m1") == .rewriting)
        #expect(controller.currentMessageID == nil)

        // Release — m1 transitions to .ready, gets promoted, starts
        // playing. isRewriting flips back to false (item left the queue).
        processor.releaseAll()
        try await waitUntil { controller.currentMessageID == "m1" }
        #expect(controller.status(for: "m1") != .rewriting)
    }

    @Test
    @MainActor
    func manualInsertTakesPlaybackPriorityWithoutCancellingAutoRewrite() async throws {
        // In-flight work finishes and is retained, but no longer pins
        // playback order ahead of a subsequent explicit manual request.
        let processor = ControllableSpeechTextProcessor()
        let (controller, _) = makeController(processor: processor)
        defer {
            controller.stop()
            processor.releaseAll()
        }

        // Live Speak arrival starts rewriting.
        controller.insertAuto(messageID: "auto-1", sourceText: "Auto", sessionID: "s")
        try await waitUntil { processor.pendingCount == 1 }
        #expect(controller.status(for: "auto-1") == .rewriting)

        controller.insertManual(messageID: "manual-1", sourceText: "Manual", sessionID: "s")
        #expect(controller.queue.map(\.id) == ["manual-1", "auto-1"])

        // manual-1 gets a rewrite of its own, and auto-1's carries on. That
        // one being done first doesn't put it ahead.
        try await waitUntil { processor.pendingCount == 2 }
        #expect(controller.status(for: "auto-1") == .rewriting)
        processor.releaseNext()
        try await waitUntil { controller.status(for: "auto-1") != .rewriting }
        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.last?.readyText == "Auto [processed]")
        processor.releaseNext()
        try await waitUntil { controller.currentMessageID == "manual-1" }
    }

    @Test
    @MainActor
    func manualInsertPrecedesAutomaticItemsRegardlessOfPreparation() async throws {
        let processor = ControllableSpeechTextProcessor()
        let (controller, _) = makeController(processor: processor)
        defer {
            controller.stop()
            processor.releaseAll()
        }

        // auto-1 starts rewriting.
        controller.insertAuto(messageID: "auto-1", sourceText: "A1", sessionID: "s")
        try await waitUntil { processor.pendingCount == 1 }
        // auto-2 arrives behind it, still .pending.
        controller.insertAuto(messageID: "auto-2", sourceText: "A2", sessionID: "s")
        #expect(controller.queue.map(\.id) == ["auto-1", "auto-2"])

        // Manual click precedes both rewriting and pending auto items.
        controller.insertManual(messageID: "manual-1", sourceText: "M1", sessionID: "s")
        #expect(controller.queue.map(\.id) == ["manual-1", "auto-1", "auto-2"])
    }

    // MARK: - Pause / resume / stop

    @Test
    @MainActor
    func pauseAndResumeEmitMatchingEvents() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        let playbackID = try #require(fakeDriver.startedRequests.first?.playbackID)

        controller.pause()
        #expect(fakeDriver.pauseCallCount == 1)
        fakeDriver.emit(.didPause(playbackID))
        #expect(controller.isPaused)

        controller.resume()
        #expect(fakeDriver.resumeCallCount == 1)
        fakeDriver.emit(.didResume(playbackID))
        #expect(controller.isSpeaking)
        #expect(!controller.isPaused)
    }

    @Test
    @MainActor
    func stopClearsQueueAndActivePlayback() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        controller.stop()

        #expect(fakeDriver.stopCallCount == 1)
        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.isEmpty)
    }

    // MARK: - Per-item cancel

    @Test
    @MainActor
    func cancelRemovesQueuedItemWithoutAffectingOthers() async throws {
        let (controller, _) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")
        controller.insertManual(messageID: "m3", sourceText: "M3", sessionID: "s")
        try await waitUntil { controller.queue.map(\.id) == ["m2", "m3"] }

        controller.cancel(messageID: "m2")

        #expect(controller.currentMessageID == "m1")  // untouched
        #expect(controller.queue.map(\.id) == ["m3"])
    }

    @Test
    @MainActor
    func cancelSkipsCurrentPlaybackAndAdvancesToQueue() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")
        try await waitUntil { controller.queue.first?.readyText != nil }

        let stopCallsBefore = fakeDriver.stopCallCount
        controller.cancel(messageID: "m1")

        // m1's driver was stopped, next queued (m2) promotes.
        #expect(fakeDriver.stopCallCount == stopCallsBefore + 1)
        try await waitUntil { controller.currentMessageID == "m2" }
        #expect(controller.queue.isEmpty)
    }

    @Test
    @MainActor
    func cancelOnInFlightRewriteTargetAdvancesToNextPending() async throws {
        let processor = ControllableSpeechTextProcessor()
        let (controller, _) = makeController(processor: processor)

        // Insert two items; m1 starts rewriting, m2 waits.
        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { processor.pendingCount == 1 }
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")

        #expect(controller.status(for: "m1") == .rewriting)

        controller.cancel(messageID: "m1")

        // m1's rewrite is cancelled, m1 leaves the queue, rewriter
        // kicks off on m2.
        #expect(!controller.queue.contains(where: { $0.id == "m1" }))
        try await waitUntil { controller.status(for: "m2") == .rewriting }

        processor.releaseAll()
    }

    @Test
    @MainActor
    func cancelOnUnknownMessageIsNoOp() async throws {
        let (controller, _) = makeController()

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        controller.cancel(messageID: "does-not-exist")

        #expect(controller.currentMessageID == "m1")
    }

    @Test
    @MainActor
    func drainAutoQueueRemovesAutoButPreservesManualAndCurrent() async throws {
        let (controller, _) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.insertManual(messageID: "m2", sourceText: "M2", sessionID: "s")
        controller.insertAuto(messageID: "m3", sourceText: "M3", sessionID: "s")
        // Give the passthrough rewriter time to mark m2/m3 ready.
        try await waitUntil { controller.queue.count == 2 }

        controller.drainAutoQueue(for: "s")

        // m1 still playing (active, not in queue). m2 manual preserved,
        // m3 auto dropped.
        #expect(controller.currentMessageID == "m1")
        #expect(controller.queue.map(\.id) == ["m2"])
    }

    // MARK: - Hold (auto-item gate)

    @Test
    @MainActor
    func holdKeepsAutoItemsQueuedInsteadOfPlayingThem() async throws {
        let (controller, fakeDriver) = makeController()
        controller.isHoldingAutoItems = true

        controller.insertAuto(messageID: "a1", sourceText: "A1", sessionID: "s")

        // The rewriter still runs under a hold — that's what makes
        // release instant — so the item goes .ready and just sits there.
        try await waitUntil { controller.queue.first?.readyText != nil }
        #expect(controller.currentMessageID == nil)
        #expect(fakeDriver.startedRequests.isEmpty)
    }

    @Test
    @MainActor
    func releasingHoldPlaysTheWholeBacklogInOrder() async throws {
        let (controller, fakeDriver) = makeController()
        controller.isHoldingAutoItems = true

        controller.insertAuto(messageID: "a1", sourceText: "A1", sessionID: "s")
        controller.insertAuto(messageID: "a2", sourceText: "A2", sessionID: "s")
        try await waitUntil {
            controller.queue.count == 2 && controller.queue.allSatisfy { $0.readyText != nil }
        }
        #expect(controller.currentMessageID == nil)

        // No collapsing to newest-per-session: everything held plays,
        // oldest first. Skip/Stop are how you shed a stale backlog.
        controller.isHoldingAutoItems = false

        try await waitUntil { controller.currentMessageID == "a1" }
        let firstPlaybackID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(firstPlaybackID))
        try await waitUntil { controller.currentMessageID == "a2" }
    }

    @Test
    @MainActor
    func manualSpeakPlaysThroughAHoldWithPreparedAutoItems() async throws {
        // Prepared automatic work must neither reserve playback nor
        // prevent manual requests from playing through Hold.
        let (controller, _) = makeController()
        controller.isHoldingAutoItems = true

        controller.insertAuto(messageID: "a1", sourceText: "A1", sessionID: "s")
        try await waitUntil { controller.queue.first?.readyText != nil }

        controller.insertManual(messageID: "m1", sourceText: "M1", sessionID: "s")
        #expect(controller.queue.map(\.id) == ["m1", "a1"])

        // m1 plays; a1 stays held.
        try await waitUntil { controller.currentMessageID == "m1" }
        #expect(controller.queue.map(\.id) == ["a1"])
    }

    @Test
    @MainActor
    func holdDoesNotInterruptWhatIsAlreadyPlaying() async throws {
        // Hold is a gate on the queue, not a transport control:
        // engaging it mid-utterance leaves the current message alone.
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "a1", sourceText: "A1", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "a1" }

        controller.isHoldingAutoItems = true

        #expect(controller.currentMessageID == "a1")
        #expect(controller.isSpeaking)
        #expect(fakeDriver.stopCallCount == 0)

        // The next auto item does get gated once a1 finishes.
        controller.insertAuto(messageID: "a2", sourceText: "A2", sessionID: "s")
        try await waitUntil { controller.queue.first?.readyText != nil }
        let firstPlaybackID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(firstPlaybackID))

        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.map(\.id) == ["a2"])
    }

    // NOTE: the old test that asserted "switching backends stops the
    // active driver + clears the queue" was removed. Under the current
    // architecture the queue is backend-neutral — items don't store
    // voice IDs, so a mid-playback backend switch lets the current
    // utterance finish on its original driver and the next item in
    // the queue starts on the newly-selected one. See
    // backendSwitchDoesNotClearQueueOrInterruptCurrent below.

    // MARK: - Error surfacing

    @Test
    @MainActor
    func startFailureSurfacesPlaybackError() async throws {
        let (controller, fakeDriver) = makeController()
        fakeDriver.startError = FakeSpeechBackendDriver.StartFailure(description: "Voice not available")

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")

        try await waitUntil { controller.playbackError?.message == "Voice not available" }
        #expect(controller.currentMessageID == nil)
    }

    @Test
    @MainActor
    func driverFailureSurfacesPlaybackErrorAndAdvancesQueue() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        let firstPlaybackID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFail(firstPlaybackID, description: "Mid-playback hiccup"))

        #expect(controller.playbackError?.message == "Mid-playback hiccup")
        try await waitUntil { controller.currentMessageID == "m2" }
    }

    @Test
    @MainActor
    func dismissPlaybackErrorClearsToast() async throws {
        let (controller, fakeDriver) = makeController()
        fakeDriver.startError = FakeSpeechBackendDriver.StartFailure(description: "Voice not available")

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.playbackError != nil }
        controller.dismissPlaybackError()

        #expect(controller.playbackError == nil)
    }

    @Test
    @MainActor
    func readsVoiceAndRateFromProvidersAtSpeakTime() async throws {
        // Queue items don't carry voice/rate; the controller looks
        // them up at speak() time via injected providers. Swapping
        // the provider values between enqueue and playback means the
        // driver receives the latest values.
        let (controller, fakeDriver) = makeController()
        var currentVoice: String? = "voice-1"
        var currentWPM: Int = 350
        controller.voiceIdentifierProvider = { currentVoice }
        controller.wordsPerMinuteProvider = { currentWPM }

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")

        try await waitUntil { fakeDriver.startedRequests.count == 1 }
        let firstRequest = try #require(fakeDriver.startedRequests.first)
        #expect(firstRequest.wordsPerMinute == 350)
        #expect(firstRequest.voiceIdentifier == "voice-1")

        // Change the providers BEFORE the next item starts. When m2
        // promotes, it should read the new values.
        currentVoice = "voice-2"
        currentWPM = 425
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        // Simulate m1 finishing so m2 promotes.
        fakeDriver.emit(.didFinish(firstRequest.playbackID))
        try await waitUntil { fakeDriver.startedRequests.count == 2 }
        let secondRequest = try #require(fakeDriver.startedRequests.last)
        #expect(secondRequest.wordsPerMinute == 425)
        #expect(secondRequest.voiceIdentifier == "voice-2")
    }

    @Test
    @MainActor
    func backendSwitchDoesNotClearQueueOrInterruptCurrent() async throws {
        // The queue is cross-backend by design: items don't carry a
        // voice ID or rate, so they survive a backend switch and pick
        // up whatever's selected when their turn comes. This test
        // covers the "switch flips while m1 is playing" path: m1 must
        // continue to the end on its original driver, and the queue
        // (with m2 still pending) must not be cleared.
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        // Switch backend mid-playback. Choose ElevenLabs as the
        // target — it's the only other backend now that AVSpeech is
        // gone. We don't try to verify m2 starts there because the
        // ElevenLabs driver requires a real API client to actually
        // synthesize; this test focuses solely on the "no clear / no
        // interrupt" guarantee.
        controller.backend = .elevenLabs

        #expect(fakeDriver.stopCallCount == 0)
        #expect(controller.currentMessageID == "m1")
        #expect(!controller.queue.isEmpty)
    }

    @Test
    @MainActor
    func driverEventsUpdatePauseAndResumeState() async throws {
        let (controller, fakeDriver) = makeController()

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        let playbackID = try #require(fakeDriver.startedRequests.first?.playbackID)

        fakeDriver.emit(.didPause(playbackID))
        #expect(controller.isPaused)

        fakeDriver.emit(.didResume(playbackID))
        #expect(controller.isSpeaking)
    }

    // MARK: - Currently-speaking session

    @Test
    @MainActor
    func currentSessionIDTracksActivePlaybackAndClearsOnIdle() async throws {
        let (controller, fakeDriver) = makeController()
        #expect(controller.currentSessionID == nil)

        controller.insertAuto(messageID: "m1", sourceText: "Hi", sessionID: "sX")
        try await waitUntil { controller.currentMessageID == "m1" }
        #expect(controller.currentSessionID == "sX")

        let playbackID = try #require(fakeDriver.startedRequests.first?.playbackID)
        fakeDriver.emit(.didFinish(playbackID))
        try await waitUntil { controller.currentMessageID == nil }
        #expect(controller.currentSessionID == nil)
    }

    // MARK: - Cross-session attribution cue

    @Test
    @MainActor
    func attributionPrefixSpokenWhenSessionChanges() async throws {
        let (controller, fakeDriver) = makeController()
        controller.sessionLabelProvider = { id in
            switch id {
            case "sA": return "Project A"
            case "sB": return "Project B"
            default: return nil
            }
        }

        // First utterance of a fresh stream: no prior context, so no
        // attribution — only genuine transitions get announced.
        controller.insertAuto(messageID: "m1", sourceText: "Hello from A", sessionID: "sA")
        try await waitUntil { controller.currentMessageID == "m1" }
        let first = try #require(fakeDriver.startedRequests.first)
        #expect(first.text == "Hello from A")

        // A message from a DIFFERENT session plays next → prefixed.
        controller.insertAuto(messageID: "m2", sourceText: "Hello from B", sessionID: "sB")
        fakeDriver.emit(.didFinish(first.playbackID))
        try await waitUntil { controller.currentMessageID == "m2" }
        let second = try #require(fakeDriver.startedRequests.last)
        #expect(second.text == "From Project B. Hello from B")
    }

    @Test
    @MainActor
    func noAttributionPrefixWithinSameSession() async throws {
        let (controller, fakeDriver) = makeController()
        controller.sessionLabelProvider = { _ in "Project A" }

        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        let first = try #require(fakeDriver.startedRequests.first)
        fakeDriver.emit(.didFinish(first.playbackID))

        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m2" }
        let second = try #require(fakeDriver.startedRequests.last)
        #expect(second.text == "Second")
    }

    @Test
    @MainActor
    func firstUtteranceAttributedWhenMultipleSourcesLive() async throws {
        // With more than one session able to auto-speak, even the first
        // utterance of a cold stream is ambiguous — so it gets a cue,
        // unlike the single-source case (which the test above pins).
        let (controller, fakeDriver) = makeController()
        controller.sessionLabelProvider = { _ in "Project A" }
        controller.shouldAttributeFirstUtteranceProvider = { true }

        controller.insertAuto(messageID: "m1", sourceText: "Hello", sessionID: "sA")
        try await waitUntil { controller.currentMessageID == "m1" }
        let first = try #require(fakeDriver.startedRequests.first)
        #expect(first.text == "From Project A. Hello")
    }

    @Test
    @MainActor
    func stopResetsAttributionContext() async throws {
        let (controller, fakeDriver) = makeController()
        controller.sessionLabelProvider = { id in id == "sB" ? "Project B" : "Project A" }

        controller.insertAuto(messageID: "m1", sourceText: "A", sessionID: "sA")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.stop()

        // A full stop ends the stream. The next message — even from a
        // different session — is the start of a new stream, so there's
        // no prior context to transition from and no prefix.
        controller.insertAuto(messageID: "m2", sourceText: "B", sessionID: "sB")
        try await waitUntil { controller.currentMessageID == "m2" }
        let last = try #require(fakeDriver.startedRequests.last)
        #expect(last.text == "B")
    }

    @Test
    @MainActor
    func voiceGetsReadyWhileAMessageIsBeingRewritten() async throws {
        let processor = ControllableSpeechTextProcessor()
        let (controller, fakeDriver) = makeController(processor: processor)
        controller.insertAuto(messageID: "m1", sourceText: "M1", sessionID: "s")
        try await waitUntil { processor.pendingCount == 1 }
        let count = fakeDriver.prepareCallCount
        #expect(count > 0)
        #expect(fakeDriver.startedRequests.isEmpty)

        // With nothing else coming there is nothing to get ready for.
        processor.releaseAll()
        try await waitUntil { controller.currentMessageID == "m1" }
        #expect(fakeDriver.prepareCallCount == count)
    }

    enum Delay: CaseIterable { case longMessage, pause, hold }

    @Test(arguments: Delay.allCases)
    @MainActor
    func voiceStaysReadyForAsLongAsAnythingIsQueued(behind delay: Delay) async throws {
        let fakeDriver = FakeSpeechBackendDriver()
        let controller = SpeechController(
            systemVoiceDriver: fakeDriver,
            voiceReadinessInterval: .milliseconds(10)
        )
        if delay == .hold {
            controller.isHoldingAutoItems = true
        } else {
            controller.insertAuto(messageID: "m1", sourceText: "M1", sessionID: "s")
            try await waitUntil { controller.currentMessageID == "m1" }
            if delay == .pause { controller.pause() }
        }
        controller.insertAuto(messageID: "m2", sourceText: "M2", sessionID: "s")
        try await waitUntil { controller.queue.first?.readyText != nil }

        // Nothing changes from here on, except that time passes.
        let count = fakeDriver.prepareCallCount
        try await waitUntil { fakeDriver.prepareCallCount >= count + 5 }

        controller.cancel(messageID: "m2")
        let countOnceEmpty = fakeDriver.prepareCallCount
        try await Task.sleep(for: .milliseconds(100))
        #expect(fakeDriver.prepareCallCount == countOnceEmpty)
        controller.stop()
    }

    // MARK: - Settings voice preview

    @Test
    @MainActor
    func previewPlaysImmediatelyAndSkipsTheRewriter() async throws {
        let processor = ControllableSpeechTextProcessor()
        let (controller, fakeDriver) = makeController(processor: processor)
        // Neither a Hold nor session names have any bearing on it.
        controller.isHoldingAutoItems = true
        controller.sessionLabelProvider = { _ in "Some Label" }
        controller.shouldAttributeFirstUtteranceProvider = { true }

        controller.speakPreview()
        #expect(controller.isPreviewing)
        #expect(fakeDriver.previewDriver.startedRequests.map(\.text) == [SpeechController.previewSampleText])
        #expect(fakeDriver.startedRequests.isEmpty)
        #expect(processor.invocationCount == 0)

        controller.stopPreview()
        #expect(!controller.isPreviewing)
        #expect(fakeDriver.previewDriver.stopCallCount == 1)
    }

    @Test
    @MainActor
    func previewPausesTheCurrentMessageAndResumesItAfterwards() async throws {
        let (controller, fakeDriver) = makeController()
        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        controller.speakPreview()
        #expect(controller.currentMessageID == "m1")
        #expect(controller.isPaused)
        #expect(controller.isPausedForPreview)

        let preview = try #require(fakeDriver.previewDriver.startedRequests.last)
        fakeDriver.previewDriver.emit(.didFinish(preview.playbackID))
        #expect(!controller.isPreviewing)
        #expect(controller.currentMessageID == "m1")
        #expect(controller.isSpeaking)
        #expect(controller.queue.map(\.id) == ["m2"])
    }

    @Test
    @MainActor
    func previewLeavesAPausedMessagePaused() async throws {
        let (controller, fakeDriver) = makeController()
        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        controller.insertAuto(messageID: "m2", sourceText: "Second", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }
        controller.pause()

        controller.speakPreview()
        #expect(!controller.isPausedForPreview)
        let preview = try #require(fakeDriver.previewDriver.startedRequests.last)
        fakeDriver.previewDriver.emit(.didFinish(preview.playbackID))

        #expect(controller.currentMessageID == "m1")
        #expect(controller.isPaused)
        #expect(fakeDriver.startedRequests.count == 1)
    }

    @Test
    @MainActor
    func nothingElseSpeaksOverAPreview() async throws {
        let (controller, fakeDriver) = makeController()
        controller.speakPreview()
        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.queue.first?.readyText != nil }
        #expect(fakeDriver.startedRequests.isEmpty)

        controller.stopPreview()
        #expect(controller.currentMessageID == "m1")
    }

    @Test
    @MainActor
    func playbackControlsEndAPreview() async throws {
        let (controller, fakeDriver) = makeController()
        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        controller.speakPreview()
        controller.resume()
        #expect(!controller.isPreviewing)
        #expect(controller.isSpeaking)

        controller.speakPreview()
        controller.stop()
        #expect(!controller.isPreviewing)
        #expect(controller.currentMessageID == nil)
        #expect(fakeDriver.previewDriver.stopCallCount == 2)
    }

    // It is how the user checks a fix, so it plays while the queue is stopped
    // by a failure, and failing itself doesn't count against the messages.
    @Test
    @MainActor
    func failedPreviewIsReportedAndChangesNothingElse() async throws {
        let (controller, fakeDriver) = makeController()
        controller.insertAuto(messageID: "m1", sourceText: "First", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "m1" }

        controller.speakPreview()
        let preview = try #require(fakeDriver.previewDriver.startedRequests.last)
        fakeDriver.previewDriver.emit(.didFail(preview.playbackID, description: "No voice"))
        #expect(controller.playbackError?.message == "No voice")
        #expect(controller.playbackSuspension == nil)
        #expect(controller.currentMessageID == "m1")
        #expect(controller.isSpeaking)
    }

    // MARK: - Failures that would use up the queue

    @MainActor
    private func makePreparedBacklog(
        _ count: Int
    ) async throws -> (SpeechController, FakeSpeechBackendDriver) {
        let (controller, fakeDriver) = makeController()
        controller.isHoldingAutoItems = true
        for index in 1...count {
            controller.insertAuto(messageID: "m\(index)", sourceText: "M\(index)", sessionID: "s")
        }
        try await waitUntil {
            controller.queue.count == count && controller.queue.allSatisfy { $0.readyText != nil }
        }
        return (controller, fakeDriver)
    }

    @Test
    @MainActor
    func failureThatAffectsEveryMessageKeepsTheWholeQueue() async throws {
        let (controller, fakeDriver) = try await makePreparedBacklog(3)
        fakeDriver.startError = URLError(.notConnectedToInternet)
        controller.isHoldingAutoItems = false

        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.map(\.id) == ["m1", "m2", "m3"])
        #expect(controller.playbackSuspension != nil)

        // Arrivals keep queueing without another attempt, and trying again
        // while still offline loses nothing either.
        controller.insertAuto(messageID: "m4", sourceText: "M4", sessionID: "s")
        controller.resume()
        #expect(controller.queue.map(\.id) == ["m1", "m2", "m3", "m4"])

        fakeDriver.startError = nil
        controller.resume()
        #expect(controller.currentMessageID == "m1")
        #expect(controller.playbackSuspension == nil)
    }

    @Test
    @MainActor
    func repeatedUnexplainedFailuresStopAfterOneSkip() async throws {
        let (controller, fakeDriver) = try await makePreparedBacklog(5)
        fakeDriver.startError = FakeSpeechBackendDriver.StartFailure(description: "Broken")
        controller.isHoldingAutoItems = false

        #expect(controller.queue.map(\.id) == ["m2", "m3", "m4", "m5"])
        #expect(controller.playbackSuspension?.message == "Broken")
    }

    @Test
    @MainActor
    func failureWhilePausedStaysQuiet() async throws {
        let (controller, fakeDriver) = try await makePreparedBacklog(2)
        controller.isHoldingAutoItems = false
        let playbackID = try #require(fakeDriver.startedRequests.first?.playbackID)

        fakeDriver.emit(.didPause(playbackID))
        fakeDriver.emit(.didFail(playbackID, description: "Connection lost"))

        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.map(\.id) == ["m1", "m2"])
        controller.resume()
        #expect(controller.currentMessageID == "m1")
    }

    @Test
    @MainActor
    func askingForAMessageOrStoppingEndsTheSuspension() async throws {
        let (controller, fakeDriver) = try await makePreparedBacklog(2)
        fakeDriver.startError = URLError(.timedOut)
        controller.isHoldingAutoItems = false
        fakeDriver.startError = nil

        controller.insertManual(messageID: "clicked", sourceText: "Clicked", sessionID: "s")
        try await waitUntil { controller.currentMessageID == "clicked" }

        fakeDriver.startError = URLError(.timedOut)
        controller.cancel(messageID: "clicked")
        #expect(controller.playbackSuspension != nil)
        controller.stop()
        #expect(controller.playbackSuspension == nil)
        #expect(controller.queue.isEmpty)
    }
}
