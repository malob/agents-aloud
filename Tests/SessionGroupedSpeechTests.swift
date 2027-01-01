import Foundation
import Testing
@testable import AgentsAloud

@Suite
@MainActor
struct SessionGroupedSpeechTests {
    @Test
    func interleavedBacklogPlaysCompleteSessionRuns() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.controller.isHoldingAutoItems = true
        h.auto("a1", "A")
        h.auto("b1", "B")
        h.auto("a2", "A")
        h.auto("b2", "B")

        try await h.readyQueue(["a1", "a2", "b1", "b2"])
        #expect(h.driver.startedRequests.isEmpty)
        h.controller.isHoldingAutoItems = false
        try await h.finishRun(["a1", "a2", "b1", "b2"])
        #expect(h.played == ["a1", "a2", "b1", "b2"])
        #expect(h.controller.currentMessageID == nil)
    }

    @Test
    func newArrivalsExtendThePlayingSessionAheadOfAlreadyPreparedMessages() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.auto("b1", "B")
        h.auto("b2", "B")
        try await h.readyQueue(["b1", "b2"])

        h.auto("a2", "A")
        try await h.readyQueue(["a2", "b1", "b2"])
        try h.finish("a1")
        try await h.playing("a2")
        h.auto("a3", "A")
        try await h.readyQueue(["a3", "b1", "b2"])

        try await h.finishRun(["a2", "a3", "b1", "b2"])
        #expect(h.played == ["a1", "a2", "a3", "b1", "b2"])
    }

    @Test
    func activeSessionRewritesTakePriorityOverOlderUnstartedWork() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")

        h.auto("a2", "A")
        try await processor.waitForCalls(["a1", "a2"])
        h.auto("b1", "B")
        h.auto("b2", "B")
        h.auto("a3", "A")
        try processor.release("a2")
        try await processor.waitForCalls(["a1", "a2", "a3"])
        #expect(h.controller.queue.map(\.id) == ["a2", "a3", "b1", "b2"])
        #expect(h.controller.status(for: "b1") == .queued(position: 2))

        try processor.release("a3")
        try await processor.waitForCalls(["a1", "a2", "a3", "b1"])
    }

    @Test
    func arrivalForThePlayingSessionDoesNotWaitForAnotherSessionsRewrite() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")

        h.auto("b1", "B")
        try await processor.waitForCalls(["a1", "b1"])
        h.auto("b2", "B")
        h.auto("a2", "A")
        #expect(h.controller.queue.map(\.id) == ["a2", "b1", "b2"])
        try await processor.waitForCalls(["a1", "b1", "a2"])
        #expect(h.controller.status(for: "b1") == .rewriting)

        try h.finish("a1")
        #expect(h.controller.currentMessageID == nil)
        try processor.release("a2")
        try await h.playing("a2")
        try processor.release("b1")
        try await processor.waitForCalls(["a1", "b1", "a2", "b2"])
        #expect(processor.cancelledTexts.isEmpty)
        try processor.release("b2")
        try await h.readyQueue(["b1", "b2"])
        try await h.finishRun(["a2", "b1", "b2"])
        #expect(h.played == ["a1", "a2", "b1", "b2"])
        #expect(h.driver.startedRequests.first(where: { $0.messageID == "b1" })?.text == "b1 [prepared]")
        #expect(processor.calls.filter { $0 == "b1" }.count == 1)
    }

    @Test
    func preparedOtherSessionWaitsForCurrentSessionsPendingRewrite() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b1", "B")
        try await processor.waitForCalls(["a1", "b1"])
        try processor.release("b1")
        try await h.readyQueue(["b1"])

        h.auto("a2", "A")
        try await processor.waitForCalls(["a1", "b1", "a2"])
        try h.finish("a1")
        #expect(h.controller.currentMessageID == nil)
        #expect(h.played == ["a1"])
        #expect(h.controller.queue.map(\.id) == ["a2", "b1"])

        try processor.release("a2")
        try await h.finishRun(["a2", "b1"])
        #expect(h.played == ["a1", "a2", "b1"])
    }

    @Test
    func handoffChoosesSessionWithOldestWaitingMessage() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.controller.isHoldingAutoItems = true
        h.auto("a1", "A")
        h.auto("b1", "B")
        h.auto("c1", "C")
        h.auto("a2", "A")
        h.auto("c2", "C")
        h.auto("b2", "B")
        try await h.readyQueue(["a1", "a2", "b1", "b2", "c1", "c2"])

        h.controller.isHoldingAutoItems = false
        try await h.finishRun(["a1", "a2", "b1", "b2", "c1", "c2"])
        #expect(h.played == ["a1", "a2", "b1", "b2", "c1", "c2"])
    }

    @Test
    func lateArrivalCannotReclaimRunAfterHandoffWhileNextSessionRewrites() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b1", "B")
        try await processor.waitForCalls(["a1", "b1"])

        try h.finish("a1")
        #expect(h.controller.currentMessageID == nil)
        h.auto("a2", "A")
        h.auto("b2", "B")
        #expect(h.controller.queue.map(\.id) == ["b1", "b2", "a2"])
        try processor.release("b1")
        try await h.playing("b1")
        try await processor.waitForCalls(["a1", "b1", "b2"])
        try processor.release("b2")
        try await processor.waitForCalls(["a1", "b1", "b2", "a2"])
        try processor.release("a2")
        try await h.readyQueue(["b2", "a2"])

        try await h.finishRun(["b1", "b2", "a2"])
        #expect(h.played == ["a1", "b1", "b2", "a2"])
    }

    @Test
    func manualFIFOAndSpeakFromHereStayContiguousThenResumeTheAutoRun() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.auto("b1", "B")
        h.auto("a2", "A")
        try await h.readyQueue(["a2", "b1"])

        h.manual("m1", "M")
        h.controller.insertManualSequence([
            (messageID: "x1", sourceText: "x1", sessionID: "X"),
            (messageID: "x2", sourceText: "x2", sessionID: "X"),
        ])
        h.manual("m2", "M")
        try await h.readyQueue(["m1", "x1", "x2", "m2", "a2", "b1"])
        #expect(h.controller.currentMessageID == "a1")
        #expect(h.driver.stopCallCount == 0)

        try h.finish("a1")
        try await h.playing("m1")
        h.auto("b2", "B")
        h.auto("a3", "A")
        try await h.readyQueue(["x1", "x2", "m2", "a2", "a3", "b1", "b2"])
        try await h.finishRun(["m1", "x1", "x2", "m2", "a2", "a3", "b1", "b2"])
        #expect(h.played == ["a1", "m1", "x1", "x2", "m2", "a2", "a3", "b1", "b2"])
    }

    @Test
    func speakFromHereClaimsPreparedAutoItemWithoutRewritingItAgain() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b2", "B")
        try await processor.waitForCalls(["a1", "b2"])
        try processor.release("b2")
        try await h.readyQueue(["b2"])
        h.auto("a2", "A")
        try await processor.waitForCalls(["a1", "b2", "a2"])
        try processor.release("a2")
        try await h.readyQueue(["a2", "b2"])

        h.controller.insertManualSequence([
            (messageID: "b1", sourceText: "b1", sessionID: "B"),
            (messageID: "b2", sourceText: "b2 from refreshed transcript", sessionID: "B"),
            (messageID: "b3", sourceText: "b3", sessionID: "B"),
        ])
        #expect(h.controller.queue.map(\.id) == ["b1", "b2", "b3", "a2"])
        let claimed = try #require(h.controller.queue.first(where: { $0.id == "b2" }))
        #expect(claimed.source == .manual)
        #expect(claimed.sourceText == "b2")
        #expect(claimed.sessionID == "B")
        #expect(claimed.readyText == "b2 [prepared]")
        try await processor.waitForCalls(["a1", "b2", "a2", "b1"])
        try processor.release("b1")
        try await processor.waitForCalls(["a1", "b2", "a2", "b1", "b3"])
        try processor.release("b3")
        try await h.readyQueue(["b1", "b2", "b3", "a2"])

        try await h.finishRun(["a1", "b1", "b2", "b3", "a2"])
        #expect(h.played == ["a1", "b1", "b2", "b3", "a2"])
        #expect(processor.calls.filter { $0 == "b2" }.count == 1)
        #expect(h.driver.startedRequests.first(where: { $0.messageID == "b2" })?.text == "b2 [prepared]")
    }

    @Test
    func speakFromHereClaimsInFlightAutoItemWithoutCancellingOrBreakingSequence() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b2", "B")
        try await processor.waitForCalls(["a1", "b2"])
        h.auto("a2", "A")

        h.controller.insertManualSequence([
            (messageID: "b1", sourceText: "b1", sessionID: "B"),
            (messageID: "b2", sourceText: "b2", sessionID: "B"),
            (messageID: "b3", sourceText: "b3", sessionID: "B"),
        ])
        #expect(h.controller.queue.map(\.id) == ["b1", "b2", "b3", "a2"])
        #expect(h.controller.queue.first(where: { $0.id == "b2" })?.source == .manual)
        #expect(h.controller.status(for: "b2") == .rewriting)
        // a2 was next until the sequence came in, and b1 has to wait for one
        // of the two to finish.
        try await processor.expectNoFurtherCalls(after: ["a1", "b2", "a2"])
        h.controller.drainAutoQueue(for: "B")
        #expect(h.controller.queue.map(\.id) == ["b1", "b2", "b3", "a2"])
        #expect(h.controller.status(for: "b2") == .rewriting)
        try h.finish("a1")
        try processor.release("b2")
        try await processor.waitForCalls(["a1", "b2", "a2", "b1"])
        #expect(processor.cancelledTexts.isEmpty)
        #expect(h.controller.currentMessageID == nil)
        #expect(h.controller.queue.first(where: { $0.id == "b2" })?.readyText == "b2 [prepared]")

        try processor.release("b1")
        try await h.playing("b1")
        try processor.release("a2")
        try await processor.waitForCalls(["a1", "b2", "a2", "b1", "b3"])
        try processor.release("b3")
        try await h.readyQueue(["b2", "b3", "a2"])
        try await h.finishRun(["b1", "b2", "b3", "a2"])
        #expect(h.played == ["a1", "b1", "b2", "b3", "a2"])
        #expect(processor.calls.filter { $0 == "b2" }.count == 1)
    }

    @Test
    func singleManualRequestClaimsPendingAutoItemAndSurvivesAutoDrain() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("a2", "A")
        try await processor.waitForCalls(["a1", "a2"])
        h.auto("b1", "B")
        h.auto("b2", "B")

        h.manual("b2", "B")
        #expect(h.controller.queue.map(\.id) == ["b2", "a2", "b1"])
        #expect(h.controller.queue.first?.source == .manual)
        try await processor.waitForCalls(["a1", "a2", "b2"])
        h.controller.drainAutoQueue(for: "B")
        #expect(h.controller.currentMessageID == "a1")
        #expect(h.controller.queue.map(\.id) == ["b2", "a2"])
        try processor.release("a2")
        try processor.release("b2")
        try await h.readyQueue(["b2", "a2"])
        try await h.finishRun(["a1", "b2", "a2"])
        #expect(h.played == ["a1", "b2", "a2"])
        #expect(processor.cancelledTexts.isEmpty)
    }

    @Test
    func claimingAutoItemsDoesNotReplayActiveOrReorderExistingManualRequests() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.manual("m1", "M")
        h.manual("m2", "M")
        h.auto("b1", "B")
        try await h.readyQueue(["m1", "m2", "b1"])

        h.manual("a1", "A")
        h.controller.insertManualSequence([
            (messageID: "m2", sourceText: "m2", sessionID: "M"),
            (messageID: "b1", sourceText: "b1", sessionID: "B"),
            (messageID: "m1", sourceText: "m1", sessionID: "M"),
            (messageID: "a1", sourceText: "a1", sessionID: "A"),
            (messageID: "m3", sourceText: "m3", sessionID: "M"),
        ])
        h.manual("m1", "M")
        h.auto("m2", "M")
        try await h.readyQueue(["m1", "m2", "b1", "m3"])
        #expect(h.controller.queue.allSatisfy { $0.source == .manual })
        #expect(h.controller.currentMessageID == "a1")
        try await h.finishRun(["a1", "m1", "m2", "b1", "m3"])
        #expect(h.played == ["a1", "m1", "m2", "b1", "m3"])
    }

    @Test
    func statusesUseProjectedPlaybackPositionsEvenWithRewriteFurtherBack() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b1", "B")
        try await processor.waitForCalls(["a1", "b1"])
        h.auto("b2", "B")
        h.auto("a2", "A")
        h.auto("a3", "A")
        #expect(h.controller.status(for: "a2") == .rewriting)
        #expect(h.controller.status(for: "a3") == .queued(position: 1))
        #expect(h.controller.status(for: "b1") == .rewriting)
        #expect(h.controller.status(for: "b2") == .queued(position: 3))

        h.manual("m1", "M")
        #expect(h.controller.queue.map(\.id) == ["m1", "a2", "a3", "b1", "b2"])
        #expect(h.controller.status(for: "m1") == .queued(position: 0))
        #expect(h.controller.status(for: "a3") == .queued(position: 2))
        #expect(h.controller.status(for: "b2") == .queued(position: 4))
        try await processor.waitForCalls(["a1", "b1", "a2"])
        try processor.release("b1")
        try await processor.waitForCalls(["a1", "b1", "a2", "m1"])
        #expect(h.controller.status(for: "m1") == .rewriting)
        #expect(h.controller.status(for: "b1") == .queued(position: 3))
        #expect(processor.cancelledTexts.isEmpty)
    }

    @Test
    func skippingCurrentMessageContinuesItsSessionUntilExhausted() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.controller.isHoldingAutoItems = true
        h.auto("a1", "A")
        h.auto("b1", "B")
        h.auto("a2", "A")
        h.auto("b2", "B")
        try await h.readyQueue(["a1", "a2", "b1", "b2"])
        h.controller.isHoldingAutoItems = false
        try await h.playing("a1")

        h.controller.cancel(messageID: "a1")
        try await h.playing("a2")
        #expect(h.driver.stopCallCount == 1)
        h.controller.cancel(messageID: "a2")
        try await h.playing("b1")
        #expect(h.played == ["a1", "a2", "b1"])
        #expect(h.controller.queue.map(\.id) == ["b2"])
    }

    @Test
    func drainingSessionPreservesCurrentAudioManualWorkAndOtherSessions() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.auto("b1", "B")
        h.auto("a2", "A")
        h.auto("b2", "B")
        h.manual("manual-a", "A")
        try await h.readyQueue(["manual-a", "a2", "b1", "b2"])

        h.controller.drainAutoQueue(for: "A")
        #expect(h.controller.currentMessageID == "a1")
        #expect(h.driver.stopCallCount == 0)
        #expect(h.controller.queue.map(\.id) == ["manual-a", "b1", "b2"])
        try await h.finishRun(["a1", "manual-a", "b1", "b2"])
        #expect(h.played == ["a1", "manual-a", "b1", "b2"])
    }

    @Test
    func drainingWaitingRunPromotesPreparedNextSessionAndDiscardsCancelledResult() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("a1", "A")
        try await processor.waitForCalls(["a1"])
        try processor.release("a1")
        try await h.playing("a1")
        h.auto("b1", "B")
        try await processor.waitForCalls(["a1", "b1"])
        try processor.release("b1")
        try await h.readyQueue(["b1"])
        h.auto("a2", "A")
        try await processor.waitForCalls(["a1", "b1", "a2"])
        try h.finish("a1")
        #expect(h.controller.currentMessageID == nil)

        h.controller.drainAutoQueue(for: "A")
        try await h.playing("b1")
        try processor.release("a2")
        try await waitUntil { processor.cancelledTexts == ["a2"] }
        #expect(h.controller.queue.isEmpty)
        #expect(h.played == ["a1", "b1"])
        #expect(h.controller.currentMessageID == "b1")
    }

    @Test
    func stopStartsAFreshSessionRunInsteadOfRetainingPreviousAffinity() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.auto("b1", "B")
        h.auto("a2", "A")
        try await h.readyQueue(["a2", "b1"])
        h.controller.stop()

        h.controller.isHoldingAutoItems = true
        h.auto("b2", "B")
        h.auto("a3", "A")
        h.auto("b3", "B")
        try await h.readyQueue(["b2", "b3", "a3"])
        h.controller.isHoldingAutoItems = false
        try await h.finishRun(["b2", "b3", "a3"])
        #expect(h.played == ["a1", "b2", "b3", "a3"])
    }

    @Test
    func holdPreservesRunAndPreparationWhileManualSpeechStillPlays() async throws {
        let h = GroupedSpeechHarness()
        defer { h.controller.stop() }
        h.auto("a1", "A")
        try await h.playing("a1")
        h.auto("b1", "B")
        try await h.readyQueue(["b1"])
        h.controller.isHoldingAutoItems = true
        h.auto("a2", "A")
        try await h.readyQueue(["a2", "b1"])
        #expect(h.controller.currentMessageID == "a1")
        #expect(h.driver.stopCallCount == 0)
        try h.finish("a1")
        #expect(h.controller.currentMessageID == nil)

        h.manual("m1", "M")
        try await h.playing("m1")
        try h.finish("m1")
        #expect(h.controller.currentMessageID == nil)
        #expect(h.controller.queue.map(\.id) == ["a2", "b1"])
        h.controller.isHoldingAutoItems = false
        try await h.finishRun(["a2", "b1"])
        #expect(h.played == ["a1", "m1", "a2", "b1"])
    }

    // MARK: - A second rewrite for the message that should play next

    @Test
    func clickedMessageDoesNotWaitForAnotherMessagesRewrite() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("b1", "B")
        try await processor.waitForCalls(["b1"])

        h.manual("m1", "M")
        try await processor.waitForCalls(["b1", "m1"])
        try processor.release("m1")
        try await h.playing("m1")

        // The other one carried on, and its result is used.
        #expect(h.controller.status(for: "b1") == .rewriting)
        try processor.release("b1")
        try await h.readyQueue(["b1"])
        try await h.finishRun(["m1", "b1"])
        #expect(h.played == ["m1", "b1"])
        #expect(processor.calls == ["b1", "m1"])
        #expect(processor.cancelledTexts.isEmpty)
    }

    @Test
    func neverMoreThanTwoRewritesAtOnce() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("b1", "B")
        try await processor.waitForCalls(["b1"])
        h.manual("m1", "M")
        h.manual("m2", "M")
        h.auto("c1", "C")
        try await processor.waitForCalls(["b1", "m1"])

        // m1 should play next and is under way, so nothing is in a hurry.
        try processor.release("b1")
        try await waitUntil { h.controller.queue.contains { $0.id == "b1" && $0.readyText != nil } }
        try await processor.expectNoFurtherCalls(after: ["b1", "m1"])

        try processor.release("m1")
        try await h.playing("m1")
        try await processor.waitForCalls(["b1", "m1", "m2"])
        try processor.release("m2")
        try await processor.waitForCalls(["b1", "m1", "m2", "c1"])
        try processor.release("c1")
        try await h.finishRun(["m1", "m2", "b1", "c1"])
        #expect(h.played == ["m1", "m2", "b1", "c1"])
        #expect(processor.cancelledTexts.isEmpty)
    }

    @Test
    func workingAheadStaysOneAtATime() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.controller.isHoldingAutoItems = true
        h.auto("a1", "A")
        h.auto("b1", "B")
        try await processor.expectNoFurtherCalls(after: ["a1"])

        // Held messages aren't about to play. Releasing them changes nothing
        // either while the one that will is the one being rewritten.
        h.controller.isHoldingAutoItems = false
        try await processor.expectNoFurtherCalls(after: ["a1"])
    }

    @Test
    func stopCancelsBothRewrites() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { processor.releaseAll() }
        h.auto("b1", "B")
        h.manual("m1", "M")
        try await processor.waitForCalls(["b1", "m1"])

        h.controller.stop()
        // Asked for again while the stopped one is still winding down.
        h.manual("m1", "M")
        try await processor.waitForCalls(["b1", "m1", "m1"])
        try processor.release("b1")
        try processor.release("m1")
        try await waitUntil { processor.cancelledTexts.sorted() == ["b1", "m1"] }
        #expect(h.controller.status(for: "m1") == .rewriting)
        #expect(h.played.isEmpty)

        try processor.release("m1")
        try await h.playing("m1")
        #expect(h.controller.queue.isEmpty)
    }

    @Test
    func removingOneMessageLeavesTheOtherRewriteAlone() async throws {
        let processor = GroupedRewriteGate()
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        h.auto("b1", "B")
        h.manual("m1", "M")
        h.auto("c1", "C")
        try await processor.waitForCalls(["b1", "m1"])

        // b1 is next once m1 is gone, and it is already under way.
        h.controller.cancel(messageID: "m1")
        try await processor.expectNoFurtherCalls(after: ["b1", "m1"])
        #expect(h.controller.status(for: "b1") == .rewriting)

        h.manual("m2", "M")
        try await processor.waitForCalls(["b1", "m1", "m2"])
        h.controller.drainAutoQueue(for: "B")
        #expect(h.controller.queue.map(\.id) == ["m2", "c1"])
        #expect(h.controller.status(for: "m2") == .rewriting)

        for text in ["b1", "m1", "m2"] { try processor.release(text) }
        try await h.playing("m2")
        #expect(processor.cancelledTexts.sorted() == ["b1", "m1"])
        try await processor.waitForCalls(["b1", "m1", "m2", "c1"])
    }

    @Test
    func twoFailuresAtOnceAreOneRunOfFailures() async throws {
        let processor = GroupedRewriteGate(failing: true)
        let h = GroupedSpeechHarness(processor: processor)
        defer { h.controller.stop(); processor.releaseAll() }
        var notices: [String] = []
        h.controller.rewriteFailureHandler = { notices.append($0) }
        h.auto("b1", "B")
        h.manual("m1", "M")
        try await processor.waitForCalls(["b1", "m1"])

        try processor.release("b1")
        try processor.release("m1")
        try await h.playing("m1")
        try await h.readyQueue(["b1"])
        #expect(notices.count == 1)
        #expect(h.driver.startedRequests.map(\.text) == ["m1"])
    }

    // Both were started by the rewriter the user has since replaced. What
    // happens to them says nothing about the new one.
    @Test
    func replacedRewriterNeitherReportsNorHidesFailures() async throws {
        let old = GroupedRewriteGate(failing: true)
        let h = GroupedSpeechHarness(processor: old)
        defer { h.controller.stop(); old.releaseAll() }
        var notices: [String] = []
        h.controller.rewriteFailureHandler = { notices.append($0) }
        h.auto("b1", "B")
        h.manual("m1", "M")
        try await old.waitForCalls(["b1", "m1"])

        let new = GroupedRewriteGate(failing: true)
        defer { new.releaseAll() }
        h.controller.setSpeechTextProcessor(new)
        h.auto("b2", "B")
        try old.release("m1")
        try await h.playing("m1")
        #expect(notices.isEmpty)
        try old.release("b1")
        try await new.waitForCalls(["b2"])
        try new.release("b2")
        try await h.readyQueue(["b1", "b2"])
        #expect(notices == ["b2 failed"])
    }
}

@MainActor
private struct GroupedSpeechHarness {
    let controller: SpeechController
    let driver: FakeSpeechBackendDriver

    init(processor: any SpeechTextProcessor = PassthroughSpeechProcessor()) {
        driver = FakeSpeechBackendDriver()
        controller = SpeechController(systemVoiceDriver: driver, speechTextProcessor: processor)
    }

    var played: [String] { driver.startedRequests.map(\.messageID) }

    func auto(_ id: String, _ session: String) {
        controller.insertAuto(messageID: id, sourceText: id, sessionID: session)
    }

    func manual(_ id: String, _ session: String) {
        controller.insertManual(messageID: id, sourceText: id, sessionID: session)
    }

    func playing(_ id: String) async throws {
        try await waitUntil { controller.currentMessageID == id }
        try #require(controller.currentMessageID == id)
    }

    func readyQueue(_ ids: [String]) async throws {
        try await waitUntil {
            controller.queue.map(\.id) == ids && controller.queue.allSatisfy { $0.readyText != nil }
        }
        try #require(controller.queue.map(\.id) == ids)
        try #require(controller.queue.allSatisfy { $0.readyText != nil })
    }

    func finish(_ id: String) throws {
        try #require(controller.currentMessageID == id)
        let request = try #require(driver.startedRequests.last)
        try #require(request.messageID == id)
        driver.emit(.didFinish(request.playbackID))
    }

    func finishRun(_ ids: [String]) async throws {
        for id in ids {
            try await playing(id)
            try finish(id)
        }
    }
}

// A rewrite only completes when the test releases that exact input. This
// distinguishes genuine priority changes from incidental Task scheduling.
@MainActor
private final class GroupedRewriteGate: SpeechTextProcessor {
    private var waiters: [(text: String, continuation: CheckedContinuation<Void, Never>)] = []
    private(set) var calls: [String] = []
    private(set) var cancelledTexts: [String] = []
    private let isFailing: Bool

    init(failing: Bool = false) { isFailing = failing }

    func rewrite(text: String) async -> SpeechRewrite {
        let result = await process(text: text)
        return isFailing ? SpeechRewrite(text: text, failure: "\(text) failed") : SpeechRewrite(text: result)
    }

    func process(text: String) async -> String {
        calls.append(text)
        guard !Task.isCancelled else {
            cancelledTexts.append(text)
            return text
        }
        await withCheckedContinuation { continuation in
            waiters.append((text, continuation))
        }
        if Task.isCancelled { cancelledTexts.append(text) }
        return text + " [prepared]"
    }

    func waitForCalls(_ expected: [String]) async throws {
        try await waitUntil { self.calls.count >= expected.count }
        try #require(calls == expected)
    }

    // For a call that must not happen: gives one that would time to.
    func expectNoFurtherCalls(after expected: [String]) async throws {
        try await waitForCalls(expected)
        try await Task.sleep(for: .milliseconds(50))
        #expect(calls == expected)
    }

    func release(_ text: String) throws {
        let index = try #require(waiters.firstIndex { $0.text == text })
        waiters.remove(at: index).continuation.resume()
    }

    func releaseAll() {
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.continuation.resume() }
    }
}
