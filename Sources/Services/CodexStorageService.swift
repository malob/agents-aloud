import Foundation
import OSLog

// Codex's sessions and transcripts, behind the same load-sessions /
// load-transcript surface AppModel uses for the Claude side.
//
// - **The session list comes only from Codex's own database.** See
//   CodexThreadDatabase for why the rollout files are no substitute.
//
// - **Rollouts can be enormous.** Long-lived threads reach many gigabytes,
//   nearly all of it tool output and compaction records, so the last few
//   messages can sit more than a gigabyte from the end. Loads walk
//   backward line by line with bounded memory and give up on filling the
//   message cap after `maximumScanBytes`; after that only appended bytes
//   are parsed.
actor CodexStorageService {
    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "CodexStorage")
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
        threadDatabase: CodexThreadDatabase = CodexThreadDatabase(),
        maximumScanBytes: Int = 256 * 1024 * 1024
    ) {
        self.threadDatabase = threadDatabase
        self.maximumScanBytes = maximumScanBytes
    }

    // Same shape as ClaudeStorageService.loadSessions: only return
    // sessions whose transcript was modified since `since`, padded
    // up to `minimumCount` from the next-most-recent set if too few
    // qualify.
    //
    // No database means Codex isn't installed, so there are no sessions. Any
    // other failure throws: the caller then keeps the sessions it last had,
    // where an empty list would drop them all.
    func loadSessions(
        since: Date = .distantPast,
        minimumCount: Int = 5
    ) throws -> [SessionSummary] {
        try PerfLog.time("CodexStorage.loadSessions") {
            let rows: [CodexThreadDatabase.Row]
            do {
                rows = try threadDatabase.loadThreads()
            } catch CodexThreadDatabase.DBError.databaseUnavailable {
                return []
            }
            logger.info("Codex DB returned \(rows.count, privacy: .public) thread rows")
            return Self.applyRecencyWindow(
                rows.map(Self.summary(from:)),
                since: since,
                minimumCount: minimumCount
            )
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
}
