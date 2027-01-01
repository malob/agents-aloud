import Foundation
import OSLog

// Codex CLI storage layer. Walks `~/.codex/sessions/YYYY/MM/DD/` (and
// optionally archived_sessions) to enumerate rollout files, parses
// session metadata via CodexTranscriptParser, and exposes the same
// load-sessions / load-transcript surface AppModel uses for the
// Claude side.
//
// Differences from the Claude flow worth knowing about:
//
// - **Date-bucketed paths.** Codex layout is `YYYY/MM/DD/rollout-*.jsonl`
//   instead of Claude's per-project subdirectories. We walk three
//   levels (year → month → day) but bound the walk by the date filter
//   to avoid scanning years of sessions for a 24-hour sidebar window.
//
// - **No project association in the path.** A Codex session's
//   "project" lives inside the file as `session_meta.cwd`. We have to
//   peek at the first line to derive it.
//
// - **Subagent sessions are noise.** AgentControl-spawned sub-agents
//   (guardian, etc.) leave rollout files, but they aren't user
//   conversations. CodexTranscriptParser flags them via
//   `Summary.isSubagent` based on `session_meta.agent_nickname` /
//   `agent_role` / `source.subagent`; we filter them out here.
//
// - **Rollouts can be enormous.** Long-lived threads reach many gigabytes,
//   nearly all of it tool output and compaction records, so the last few
//   messages can sit more than a gigabyte from the end. Loads walk
//   backward line by line with bounded memory and give up on filling the
//   message cap after `maximumScanBytes`; after that only appended bytes
//   are parsed.
actor CodexStorageService {
    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "CodexStorage")
    private let parser = CodexTranscriptParser()
    private let sessionsRoot: URL
    private let archivedSessionsRoot: URL
    private let threadDatabase: CodexThreadDatabase
    private let maximumScanBytes: Int
    // Keyed by transcript path. An unchanged mtime returns the messages as
    // they are; a grown file parses only what was appended.
    private var transcriptCache: [String: CachedTranscript] = [:]

    private struct CachedTranscript {
        let modifiedAt: Date
        // Just past the last complete line parsed, plus a fingerprint of the
        // bytes before it: if those changed, the file was rewritten rather
        // than appended to and needs a full load.
        let parsedEndOffset: Int
        let tailSignature: Data
        let loaded: LoadedTranscript
        // Mode this entry was produced under. The tail-loader widens
        // until enough post-filter messages are in hand for the right
        // cap; a cache entry produced for the other mode can't satisfy
        // current callers (different cap, different filtered set).
        let filterToFinalOnly: Bool
    }

    init(
        sessionsRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true),
        archivedSessionsRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
            .appendingPathComponent("archived_sessions", isDirectory: true),
        threadDatabase: CodexThreadDatabase = CodexThreadDatabase(),
        maximumScanBytes: Int = 256 * 1024 * 1024
    ) {
        self.sessionsRoot = sessionsRoot
        self.archivedSessionsRoot = archivedSessionsRoot
        self.threadDatabase = threadDatabase
        self.maximumScanBytes = maximumScanBytes
    }

    // Same shape as ClaudeStorageService.loadSessions: only return
    // sessions whose transcript was modified since `since`, padded
    // up to `minimumCount` from the next-most-recent set if too few
    // qualify.
    //
    // No-op (returns []) if the sessions directory doesn't exist —
    // user might not have Codex installed at all.
    func loadSessions(
        since: Date = .distantPast,
        minimumCount: Int = 5
    ) throws -> [SessionSummary] {
        try PerfLog.time("CodexStorage.loadSessions") {
            // Try the SQLite fast path first. Codex maintains
            // ~/.codex/state_5.sqlite as the authoritative index of
            // all threads — one query gets us everything we need
            // for the sidebar, no JSONL parsing required. The DB
            // returns the newest 50 threads; the window + floor
            // policy is applied here so both paths behave the same.
            do {
                let rows = try threadDatabase.loadThreads()
                logger.info("Codex DB returned \(rows.count, privacy: .public) thread rows")
                return Self.applyRecencyWindow(
                    rows.map(Self.summary(from:)),
                    since: since,
                    minimumCount: minimumCount
                )
            } catch {
                // DB missing, schema too old, or any other read
                // failure ⇒ fall back to the original filesystem
                // walk. Logs at info level (not error) because the
                // most common cause is "user doesn't have Codex
                // installed and the file doesn't exist."
                logger.info(
                    "Codex DB unavailable (\(String(describing: error), privacy: .public)); falling back to filesystem walk"
                )
                return try _loadSessionsFromFilesystem(since: since, minimumCount: minimumCount)
            }
        }
    }

    // Same recency policy as the Claude side's walk-until-enough:
    // everything inside the window always qualifies; older sessions
    // only pad the result up to `minimumCount` when the window alone
    // falls short. Assumes `summaries` is sorted newest-first (the DB
    // query orders by updated_ms DESC), so `prefix` takes the most
    // recent older sessions as padding.
    private nonisolated static func applyRecencyWindow(
        _ summaries: [SessionSummary],
        since: Date,
        minimumCount: Int
    ) -> [SessionSummary] {
        let inWindow = summaries.filter { ($0.modifiedAt ?? .distantPast) >= since }
        if inWindow.count >= minimumCount {
            return inWindow
        }
        return Array(summaries.prefix(minimumCount))
    }

    private nonisolated static func summary(from row: CodexThreadDatabase.Row) -> SessionSummary {
        SessionSummary(
            source: .codex,
            id: row.id,
            summary: deriveTitle(row: row),
            firstPrompt: row.firstUserMessage.isEmpty ? nil : row.firstUserMessage,
            modifiedAt: row.updatedAt,
            projectPath: row.cwd,
            transcriptURL: URL(fileURLWithPath: row.rolloutPath)
        )
    }

    // `name` is Codex's display name; `title` can remain the first
    // prompt after a rename. Unnamed sessions still need a useful label.
    private nonisolated static func deriveTitle(row: CodexThreadDatabase.Row) -> String {
        for candidate in [row.name, row.title] {
            let trimmedTitle = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedTitle.isEmpty {
                return trimmedTitle.count > 80 ? String(trimmedTitle.prefix(80)) + "…" : trimmedTitle
            }
        }
        let trimmedPrompt = row.firstUserMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedPrompt.isEmpty {
            let firstLine = trimmedPrompt.split(whereSeparator: \.isNewline).first.map(String.init) ?? trimmedPrompt
            return firstLine.count > 80 ? String(firstLine.prefix(80)) + "…" : firstLine
        }
        let name = URL(fileURLWithPath: row.cwd).lastPathComponent
        return name.isEmpty ? "Untitled session" : "Session in \(name)"
    }

    private func _loadSessionsFromFilesystem(since: Date, minimumCount: Int) throws -> [SessionSummary] {
        var allCandidates: [URL] = []
        if fileManager.fileExists(atPath: sessionsRoot.path) {
            allCandidates.append(contentsOf: try enumerateRolloutFiles(under: sessionsRoot))
        }
        if fileManager.fileExists(atPath: archivedSessionsRoot.path) {
            allCandidates.append(contentsOf: try enumerateRolloutFiles(under: archivedSessionsRoot))
        }

        // Sort by mtime desc — same ordering policy as Claude.
        let sorted = try allCandidates
            .map { url -> (URL, Date) in
                let mtime = try fileMTime(of: url) ?? .distantPast
                return (url, mtime)
            }
            .sorted { $0.1 > $1.1 }

        var summaries: [SessionSummary] = []
        for (url, mtime) in sorted {
            // Walk-until-enough policy mirroring Claude: include
            // everything within window, then keep walking older
            // entries until we hit minimumCount valid summaries.
            let withinWindow = mtime >= since
            if !withinWindow && summaries.count >= minimumCount {
                break
            }

            guard let summary = try? parser.summarize(transcriptAt: url) else {
                continue
            }
            // Filter sub-agent runs from the sidebar.
            if summary.isSubagent {
                continue
            }
            // Filter rollouts that died before any user/assistant
            // turn (or compacted summary) happened.
            if !summary.hasContent {
                continue
            }

            summaries.append(SessionSummary(
                source: .codex,
                id: summary.sessionID,
                summary: summary.derivedTitle,
                firstPrompt: summary.firstUserPrompt,
                modifiedAt: mtime,
                projectPath: summary.cwd,
                transcriptURL: url
            ))
        }

        return summaries
    }

    func loadTranscript(
        for session: SessionSummary,
        filterToFinalOnly: Bool
    ) throws -> LoadedTranscript {
        try PerfLog.time("CodexStorage.loadTranscript") {
            // URL caches resourceValues on the instance; flush so we
            // see the current mtime even after the file has grown
            // since the URL was first constructed.
            var transcriptURL = session.transcriptURL
            transcriptURL.removeAllCachedResourceValues()
            let cacheKey = transcriptURL.path
            let modifiedAt = (try? transcriptURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                ?? .distantPast
            let messageCap = TranscriptDisplayLimits.messageCap(filterToFinalOnly: filterToFinalOnly)

            if let cached = transcriptCache[cacheKey],
               cached.modifiedAt == modifiedAt,
               cached.filterToFinalOnly == filterToFinalOnly {
                PerfLog.mark("CodexStorage.loadTranscript cacheHit")
                return cached.loaded
            }

            let result: (loaded: LoadedTranscript, endOffset: Int)
            if let cached = transcriptCache[cacheKey],
               cached.filterToFinalOnly == filterToFinalOnly,
               let appended = appendedMessages(
                   to: cached,
                   url: transcriptURL,
                   filterToFinalOnly: filterToFinalOnly
               ) {
                PerfLog.mark("CodexStorage.loadTranscript incremental appended=\(appended.loaded.messages.count)")
                result = (
                    LoadedTranscript(
                        messages: Array((cached.loaded.messages + appended.loaded.messages).suffix(messageCap)),
                        newestAssistantTimestamp: [
                            cached.loaded.newestAssistantTimestamp,
                            appended.loaded.newestAssistantTimestamp,
                        ].compactMap(\.self).max()
                    ),
                    appended.endOffset
                )
            } else {
                result = try loadTranscriptTail(
                    url: transcriptURL,
                    targetCount: messageCap,
                    filterToFinalOnly: filterToFinalOnly
                )
            }

            transcriptCache[cacheKey] = CachedTranscript(
                modifiedAt: modifiedAt,
                parsedEndOffset: result.endOffset,
                tailSignature: (try? TranscriptTailReader.signature(of: transcriptURL, upTo: result.endOffset)) ?? Data(),
                loaded: result.loaded,
                filterToFinalOnly: filterToFinalOnly
            )
            return result.loaded
        }
    }

    // Messages in the complete lines written since `cached`, or nil when the
    // file wasn't simply appended to and has to be loaded afresh.
    private func appendedMessages(
        to cached: CachedTranscript,
        url: URL,
        filterToFinalOnly: Bool
    ) -> (loaded: LoadedTranscript, endOffset: Int)? {
        guard cached.parsedEndOffset > 0,
              !cached.tailSignature.isEmpty,
              let signature = try? TranscriptTailReader.signature(of: url, upTo: cached.parsedEndOffset),
              signature == cached.tailSignature,
              let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard let fileSize = try? Int(handle.seekToEnd()),
              fileSize >= cached.parsedEndOffset,
              fileSize - cached.parsedEndOffset <= maximumScanBytes,
              (try? handle.seek(toOffset: UInt64(cached.parsedEndOffset))) != nil else {
            return nil
        }

        let data = (try? handle.read(upToCount: fileSize - cached.parsedEndOffset)) ?? Data()
        guard let lastNewline = data.lastIndex(of: 0x0A) else {
            return (LoadedTranscript(messages: [], newestAssistantTimestamp: nil), cached.parsedEndOffset)
        }
        let known = Set(cached.loaded.messages.map(\.id))
        let parsed = CodexTranscriptParser.parseTranscript(
            data: Data(data[...lastNewline]),
            sessionID: CodexTranscriptParser.sessionID(from: url)
        )
        let loaded = LoadedTranscript(
            messages: parsed.filter { !known.contains($0.id) && !(filterToFinalOnly && $0.isIntermediate) },
            newestAssistantTimestamp: parsed.newestAssistantTimestamp
        )
        return (loaded, cached.parsedEndOffset + lastNewline + 1)
    }

    // Collect the newest `targetCount` messages (after the optional
    // intermediate filter) by walking back from the end. A thread whose
    // messages are buried under gigabytes of tool output returns fewer
    // instead of reading on indefinitely, but never nothing.
    private func loadTranscriptTail(
        url: URL,
        targetCount: Int,
        filterToFinalOnly: Bool
    ) throws -> (loaded: LoadedTranscript, endOffset: Int) {
        let sessionID = CodexTranscriptParser.sessionID(from: url)
        var messageLines: [Data] = []
        var newestAssistantTimestamp: Date?
        let endOffset = try BackwardLineReader.forEachLine(of: url) { line, distanceFromEnd in
            if Self.mayHoldMessage(line) {
                let messages = CodexTranscriptParser.parseTranscript(data: line, sessionID: sessionID)
                // Newest first, so the first one found is the newest.
                newestAssistantTimestamp = newestAssistantTimestamp ?? messages.newestAssistantTimestamp
                if messages.contains(where: { !(filterToFinalOnly && $0.isIntermediate) }) {
                    messageLines.append(Data(line))
                }
            }
            if messageLines.count >= targetCount { return false }
            return messageLines.isEmpty || distanceFromEnd < maximumScanBytes
        }

        // Parsed again as one block, in file order: exact duplicates are told
        // apart by a counter that spans a single parse.
        let block = Data(messageLines.reversed().joined(separator: Data([0x0A])))
        let loaded = LoadedTranscript(
            messages: CodexTranscriptParser.parseTranscript(data: block, sessionID: sessionID),
            newestAssistantTimestamp: newestAssistantTimestamp
        )
        return (loaded, endOffset)
    }

    // Skips decoding the multi-megabyte tool outputs and compaction records
    // that make rollouts large. (A compaction record embeds the messages it
    // replaced, but current Codex leaves its own text empty.) Only long lines
    // are judged by their opening bytes, so a change in key order can't hide
    // ordinary messages.
    private static func mayHoldMessage(_ line: Data) -> Bool {
        let isLong = line.count > 64 * 1024
        let searched = isLong ? line.prefix(512) : line
        guard searched.range(of: Data("\"message\"".utf8)) != nil
            || searched.range(of: Data("\"AgentMessage\"".utf8)) != nil else { return false }
        return !isLong || searched.range(of: Data("\"compacted\"".utf8)) == nil
    }

    // MARK: - Filesystem walk

    private func enumerateRolloutFiles(under root: URL) throws -> [URL] {
        var results: [URL] = []
        let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )
        while let next = enumerator?.nextObject() as? URL {
            // Codex rollout file: `rollout-*.jsonl`.
            let name = next.lastPathComponent
            if name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                results.append(next)
            }
        }
        return results
    }

    private func fileMTime(of url: URL) throws -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        return values.contentModificationDate
    }
}
