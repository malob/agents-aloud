import Foundation

// Decides when a changed transcript is read again.
//
// The first change is read at once, because every spoken reply waits for it.
// Changes that come during a read, or in the short rest after it, share one more
// read. So nothing written in the meantime is missed, no read is given up for a
// newer one, and a file that never stops changing can't keep a reply waiting or
// the app busy.
@MainActor
final class TranscriptReadScheduler {
    private let rest: Duration
    private let read: @MainActor (SessionSummary.ID) async -> Void
    // One per session being read or resting.
    private var tasks: [SessionSummary.ID: Task<Void, Never>] = [:]
    private var changedSinceRead: Set<SessionSummary.ID> = []

    init(
        rest: Duration = .milliseconds(100),
        read: @escaping @MainActor (SessionSummary.ID) async -> Void
    ) {
        self.rest = rest
        self.read = read
    }

    deinit {
        tasks.values.forEach { $0.cancel() }
    }

    func transcriptChanged(_ sessionID: SessionSummary.ID) {
        changedSinceRead.insert(sessionID)
        guard tasks[sessionID] == nil else { return }
        tasks[sessionID] = Task { [weak self, read, rest] in
            while self?.changedSinceRead.remove(sessionID) != nil {
                await read(sessionID)
                try? await Task.sleep(for: rest)
            }
            self?.tasks[sessionID] = nil
        }
    }
}
