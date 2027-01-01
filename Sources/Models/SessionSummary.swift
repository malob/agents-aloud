import Foundation

struct SessionSummary: Identifiable, Hashable {
    // Where this transcript came from. Drives sidebar visuals (per-row
    // source icon, filter chip behavior) and lets the unified
    // storage layer route loadTranscript() to the right backend.
    // Default-defaulted to .claude for migration ease — old call
    // sites and tests don't have to be touched all at once.
    let source: TranscriptSource
    let id: String
    let summary: String
    let firstPrompt: String?
    // When the transcript last changed: the file's mtime for Claude,
    // Codex's own record of it for Codex.
    let modifiedAt: Date?
    // When something the USER CAN SEE last happened — the timestamp of
    // the newest line that parses into a TranscriptMessage. Distinct
    // from modifiedAt because Claude Code appends bookkeeping records
    // that render nothing: `{"type":"system","subtype":"away_summary"}`
    // recaps (fired while you're away, so typically minutes after the
    // last real turn) and `turn_duration`. Those advance the mtime, and
    // sorting or flagging unread on mtime made an idle session jump to
    // the top of the sidebar wearing an unread dot with nothing new to
    // show. Deriving this from parsed messages rather than a subtype
    // denylist means the next bookkeeping record type is inert too.
    // nil when nothing visible was found in the summarized window;
    // callers fall back to modifiedAt.
    let lastActivityAt: Date?
    let projectPath: String
    let transcriptURL: URL
    // Whether a running CLI process currently owns this session.
    // Drives the sidebar status dot. Codex has no such signal, so its
    // sessions keep the default.
    let liveness: SessionLiveness

    init(
        source: TranscriptSource = .claude,
        id: String,
        summary: String,
        firstPrompt: String?,
        modifiedAt: Date?,
        // Defaulted so the Codex path and test fixtures — neither of
        // which has bookkeeping records to filter — keep mtime
        // semantics without touching every construction site.
        lastActivityAt: Date? = nil,
        projectPath: String,
        transcriptURL: URL,
        liveness: SessionLiveness = .notLive
    ) {
        self.source = source
        self.id = id
        self.summary = summary
        self.firstPrompt = firstPrompt
        self.modifiedAt = modifiedAt
        self.lastActivityAt = lastActivityAt
        self.projectPath = projectPath
        self.transcriptURL = transcriptURL
        self.liveness = liveness
    }

    // What the sidebar sorts and flags unread on. One place for the
    // fallback so callers can't disagree about it.
    var activityTimestamp: Date? { lastActivityAt ?? modifiedAt }

    var projectName: String {
        let trimmedPath = projectPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPath.isEmpty else {
            return "Unknown Project"
        }

        return URL(fileURLWithPath: trimmedPath).lastPathComponent
    }
}
