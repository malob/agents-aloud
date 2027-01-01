import Foundation
import Testing
@testable import AgentsAloud

@MainActor
struct TranscriptReadSchedulerTests {
    // Reads take as long as the test says.
    @MainActor
    private final class Reader {
        private(set) var started: [String] = []
        private var waiting: [(id: String, continuation: CheckedContinuation<Void, Never>)] = []

        var inProgress: [String] { waiting.map(\.id) }

        func read(_ id: String) async {
            started.append(id)
            await withCheckedContinuation { waiting.append((id, $0)) }
        }

        func finish(_ id: String) throws {
            let index = try #require(waiting.firstIndex { $0.id == id })
            waiting.remove(at: index).continuation.resume()
        }
    }

    @Test
    func changesDuringAReadShareOneMoreAfterIt() async throws {
        let reader = Reader()
        let scheduler = TranscriptReadScheduler(rest: .milliseconds(1), read: reader.read)
        for _ in 1...3 { scheduler.transcriptChanged("a") }
        try await waitUntil { reader.started == ["a"] }

        for _ in 1...3 { scheduler.transcriptChanged("a") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(reader.started == ["a"])

        try reader.finish("a")
        try await waitUntil { reader.started == ["a", "a"] }
        try reader.finish("a")
        try await Task.sleep(for: .milliseconds(50))
        #expect(reader.started == ["a", "a"])

        // Quiet again, so the next change starts over.
        scheduler.transcriptChanged("a")
        try await waitUntil { reader.started == ["a", "a", "a"] }
        try reader.finish("a")
    }

    @Test
    func onlyTheReadAfterAnotherHasToRest() async throws {
        let reader = Reader()
        let scheduler = TranscriptReadScheduler(rest: .seconds(60), read: reader.read)
        scheduler.transcriptChanged("a")
        try await waitUntil { reader.inProgress == ["a"] }
        try reader.finish("a")
        scheduler.transcriptChanged("a")

        // Another session's file has nothing to do with it.
        scheduler.transcriptChanged("b")
        try await waitUntil { reader.inProgress == ["b"] }
        try reader.finish("b")
        #expect(reader.started == ["a", "b"])
    }

    @Test
    func constantChangesNeitherStarveNorFloodTheReader() async throws {
        var reads = 0
        let scheduler = TranscriptReadScheduler(rest: .milliseconds(50)) { _ in reads += 1 }
        let start = ContinuousClock.now
        while reads < 5, ContinuousClock.now - start < .seconds(10) {
            scheduler.transcriptChanged("a")
            try await Task.sleep(for: .milliseconds(2))
        }
        let elapsed = ContinuousClock.now - start
        #expect(reads >= 5)
        #expect(Double(reads) <= elapsed / .milliseconds(50) + 1)
    }
}
