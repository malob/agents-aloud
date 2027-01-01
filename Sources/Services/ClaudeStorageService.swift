import Foundation
import OSLog

actor ClaudeStorageService {
    private let fileManager = FileManager.default
    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "Storage")
    private let projectsRoot: URL
    private var sessionSummaryCache: [String: CachedSessionSummary] = [:]
    private var transcriptCache: [String: CachedTranscript] = [:]
    private var customTitleScanStates: [String: CustomTitleScanState] = [:]

    init(
        projectsRoot: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("projects", isDirectory: true)
    ) {
        self.projectsRoot = projectsRoot
    }

    // Summarize exactly the running sessions. The transcript path is
    // constructed from the registry's cwd + sessionID; a session whose
    // JSONL doesn't exist yet (brand-new, nothing said) still gets a
    // placeholder summary so it appears in the sidebar immediately.
    //
    // NB: One after another by design. An earlier version fanned out the
    // per-session summarize work over a `withThrowingTaskGroup` so cold-start
    // could use multiple cores, but under measurement that REGRESSED wall time
    // by 2-4x on Apple Silicon — each task's individual runtime ballooned
    // 20-50x under any concurrency level (cap=1..10 all tested). Root cause
    // appears to be memory-allocator / Foundation contention when many threads
    // churn through JSON decoder instances, ISO8601DateFormatter construction,
    // and per-line small-object allocation simultaneously. If this ever
    // becomes a bottleneck the right fix is probably an incremental /
    // streaming parser that allocates less per line, not parallelization.
    func loadSessions(live liveSessions: [LiveClaudeSession]) async -> [SessionSummary] {
        await PerfLog.time("Storage.loadSessionsLive") {
            var summaries: [SessionSummary] = []
            for live in liveSessions {
                do {
                    summaries.append(try await summaryForLiveSession(live))
                } catch {
                    // One unreadable or just-deleted transcript mustn't take
                    // every other live session down with it.
                    logger.error(
                        "Summarizing live session \(live.sessionID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)"
                    )
                    summaries.append(fallbackSummary(for: live))
                }
            }

            let runningPaths = Set(summaries.map(\.transcriptURL.path))
            sessionSummaryCache = sessionSummaryCache.filter { runningPaths.contains($0.key) }
            transcriptCache = transcriptCache.filter { runningPaths.contains($0.key) }
            customTitleScanStates = customTitleScanStates.filter { runningPaths.contains($0.key) }

            return summaries.sorted {
                ($0.modifiedAt ?? .distantPast) > ($1.modifiedAt ?? .distantPast)
            }
        }
    }

    // Last good summary for a session whose transcript can't be read right
    // now, else a row built from the registry entry alone.
    private func fallbackSummary(for live: LiveClaudeSession) -> SessionSummary {
        let transcriptURL = expectedTranscriptURL(for: live)
        let cached = sessionSummaryCache[transcriptURL.path]?.summary
        return SessionSummary(
            id: live.sessionID,
            summary: live.name ?? cached?.summary ?? "New session",
            firstPrompt: cached?.firstPrompt,
            modifiedAt: cached?.modifiedAt ?? live.startedAt,
            lastActivityAt: cached?.lastActivityAt,
            projectPath: cached?.projectPath ?? live.cwd,
            transcriptURL: transcriptURL,
            liveness: Self.liveness(for: live)
        )
    }

    private func expectedTranscriptURL(for live: LiveClaudeSession) -> URL {
        projectsRoot
            .appendingPathComponent(
                ClaudeSessionRegistry.projectDirectoryName(forCWD: live.cwd),
                isDirectory: true
            )
            .appendingPathComponent("\(live.sessionID).jsonl", isDirectory: false)
    }

    private func summaryForLiveSession(_ live: LiveClaudeSession) async throws -> SessionSummary {
        let expectedURL = expectedTranscriptURL(for: live)

        // The munged-cwd guess can miss (the registry reports the
        // process cwd, which can drift from where the transcript was
        // created). One cheap directory-name sweep for the session's
        // file before falling back to a placeholder.
        let transcriptURL: URL
        if fileManager.fileExists(atPath: expectedURL.path) {
            transcriptURL = expectedURL
        } else if let found = findTranscript(sessionID: live.sessionID) {
            transcriptURL = found
        } else {
            // No JSONL on disk yet. Show the session anyway — it's
            // live — with the registry's own metadata. The transcript
            // view's watcher retries ENOENT, so the row becomes
            // readable as soon as Claude writes the first line.
            return SessionSummary(
                id: live.sessionID,
                summary: live.name ?? "New session",
                firstPrompt: nil,
                modifiedAt: live.startedAt,
                projectPath: live.cwd,
                transcriptURL: expectedURL,
                liveness: Self.liveness(for: live)
            )
        }

        let modifiedAt = fileModificationDate(for: transcriptURL) ?? live.startedAt
        guard let summary = try await cachedOrComputedSummary(
            for: transcriptURL,
            modifiedAt: modifiedAt,
            needsTitle: live.name == nil
        ) else {
            // The artifact filter rejected the file's content (e.g.
            // nothing speakable yet) — but a live session is never an
            // artifact; placeholder until real content lands.
            return SessionSummary(
                id: live.sessionID,
                summary: live.name ?? "New session",
                firstPrompt: nil,
                modifiedAt: modifiedAt,
                projectPath: live.cwd,
                transcriptURL: transcriptURL,
                liveness: Self.liveness(for: live)
            )
        }

        return SessionSummary(
            source: summary.source,
            id: summary.id,
            summary: live.name ?? summary.summary,
            firstPrompt: summary.firstPrompt,
            modifiedAt: summary.modifiedAt,
            lastActivityAt: summary.lastActivityAt,
            projectPath: summary.projectPath,
            transcriptURL: summary.transcriptURL,
            liveness: Self.liveness(for: live)
        )
    }

    private nonisolated static func liveness(for live: LiveClaudeSession) -> SessionLiveness {
        switch live.activity {
        case .busy: return .liveBusy
        case .idle: return .liveIdle
        case nil: return .liveUnknown
        }
    }

    private func findTranscript(sessionID: String) -> URL? {
        guard let projectURLs = try? fileManager.contentsOfDirectory(
            at: projectsRoot,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for projectURL in projectURLs {
            let candidate = projectURL.appendingPathComponent("\(sessionID).jsonl", isDirectory: false)
            if fileManager.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    // The summary from last time if the transcript's mtime hasn't moved, else
    // a fresh head+tail summarize. Nil when the file holds no messages yet.
    // `needsTitle` is false when the registry already names the session, which
    // always wins over anything in the transcript.
    private func cachedOrComputedSummary(
        for url: URL,
        modifiedAt: Date,
        needsTitle: Bool
    ) async throws -> SessionSummary? {
        if let cached = sessionSummaryCache[url.path],
           cached.modifiedAt == modifiedAt,
           cached.titleWasScanned || !needsTitle {
            return cached.summary
        }

        // Deep title scan runs only on summary-cache misses (an
        // unchanged file can't have grown a rename) and is incremental:
        // full file once per session per launch, then only appended
        // bytes. See TranscriptCustomTitleScanner for why the head+tail
        // window alone misses dormant-session renames. A scan I/O
        // failure keeps the previous state (its checkpoint never
        // advanced) and leaves the summary marked unscanned, so the very
        // next refresh retries the same byte range instead of pinning a
        // titleless summary under the current mtime.
        var titleWasScanned = false
        if needsTitle {
            do {
                customTitleScanStates[url.path] = try PerfLog.time("Storage.customTitleScan") {
                    try TranscriptCustomTitleScanner.scan(
                        url: url,
                        resumingFrom: customTitleScanStates[url.path]
                    )
                }
                titleWasScanned = true
            } catch {
                logger.error(
                    "Custom-title scan failed for \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
            }
        }
        guard let summary = try await Self.summarize(
            url: url,
            modifiedAt: modifiedAt,
            deepScannedCustomTitle: customTitleScanStates[url.path]?.latestCustomTitle
        ) else {
            return nil
        }
        sessionSummaryCache[url.path] = CachedSessionSummary(
            modifiedAt: modifiedAt,
            titleWasScanned: titleWasScanned,
            summary: summary
        )
        return summary
    }

    // Per-file summarize work. Reads only a head chunk + a tail
    // chunk of the JSONL — far cheaper than slurping the whole file
    // (some active sessions are tens of MB), and gets us everything
    // the sidebar needs:
    //
    //   - Head (first N lines): first user message
    //     (L2-3), optional ai-title (L6-7), cwd (any record).
    //   - Tail (final ~32KB): the most recent
    //     `custom-title` record in the common case — while a session
    //     is running, Claude re-affirms the custom title roughly once
    //     per assistant turn, so the newest record rides near EOF.
    //
    // The tail is NOT sufficient for custom titles: renames land as a
    // single record while stale titles keep appending around them —
    // and since CLI 2.1.222 the auto title itself is a re-affirmed
    // custom-title record, indistinguishable in shape from a rename.
    // The caller therefore passes `deepScannedCustomTitle` from
    // TranscriptCustomTitleScanner's whole-file incremental scan
    // (first-occurrence ordering rule), and it OUTRANKS anything this
    // window parses. See the scanner's header comment.
    //
    // The parser's customTitle accumulator is last-wins; aiTitle is
    // deliberately FIRST-wins (later ai-titles are often stale
    // post-rename junk — don't trust ai-title recency). Feeding it
    // head + tail (including the rare overlap on small files) just
    // works; custom-title beats ai-title beats the first-prompt
    // fallback.
    //
    // `nonisolated` and `async` so that it runs off the actor: loading a
    // transcript to speak from needn't wait for the sidebar.
    private static let summaryHeadLineLimit = 20
    private static let summaryTailMaxBytes = 32 * 1024

    private nonisolated static func summarize(
        url: URL,
        modifiedAt: Date,
        deepScannedCustomTitle: String?
    ) async throws -> SessionSummary? {
        // Widen the tail until it holds at least one visible message or
        // covers the whole file. A fixed tail is not enough for
        // lastActivityAt: a single multi-MB tool-result line can fill
        // any fixed window with bytes that render nothing, which used
        // to pin lastActivityAt at the head's era — an actively-working
        // session showed as days idle and sank to the bottom of the
        // sidebar (observed live 2026-08-10: a session with constant
        // tool traffic labeled "6d"). Doubling from 32 KB keeps the
        // common case cheap; widened reads happen only on a summarize
        // cache miss, and the exponential retry totals at most 2x the
        // final window.
        var tailBytes = summaryTailMaxBytes
        var tail = try TranscriptTailReader.readTrailingWindow(url: url, windowSize: tailBytes)
        while !tail.coversWholeFile,
              !ClaudeTranscriptParser.containsVisibleMessage(String(decoding: tail.data, as: UTF8.self)) {
            tailBytes *= 2
            tail = try TranscriptTailReader.readTrailingWindow(url: url, windowSize: tailBytes)
        }
        if tailBytes != summaryTailMaxBytes {
            PerfLog.mark("Storage.summarize widenedTailTo=\(tailBytes)")
        }

        let head = try TranscriptTailReader.readLeadingLines(url: url, count: summaryHeadLineLimit)
        let combined = String(decoding: head + Data("\n".utf8) + tail.data, as: UTF8.self)
        return ClaudeTranscriptParser.summarizeTranscript(
            combined,
            fileURL: url,
            modifiedAt: modifiedAt,
            deepScannedCustomTitle: deepScannedCustomTitle
        )
    }

    func loadTranscript(
        for session: SessionSummary,
        filterToFinalOnly: Bool
    ) throws -> LoadedTranscript {
        try PerfLog.time("Storage.loadTranscript") {
            // URL caches resourceValues on the instance, which would make
            // mtime/fileSize reads stale when loadTranscript is invoked
            // multiple times for the same session after the file grows.
            // Flush the cache so the subsequent read hits disk.
            var transcriptURL = session.transcriptURL
            transcriptURL.removeAllCachedResourceValues()
            let cacheKey = transcriptURL.path
            let values = try transcriptURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            let modifiedAt = values.contentModificationDate ?? .distantPast
            let fileSize = values.fileSize ?? 0
            let messageCap = TranscriptDisplayLimits.messageCap(filterToFinalOnly: filterToFinalOnly)

            // Cache mode-aware: a cached entry produced for one filter
            // mode can't satisfy the other (different cap, different
            // filter applied during widening). On mode change we fall
            // through to a fresh tail-load.
            if let cached = transcriptCache[cacheKey],
               cached.filterToFinalOnly == filterToFinalOnly {
                if cached.modifiedAt == modifiedAt {
                    PerfLog.mark("Storage.loadTranscript cacheHit")
                    return cached.loaded
                }

                // Incremental path: Claude Code writes JSONL append-only, so when
                // the file only grew AND the bytes we already cached are still
                // intact we can seek past them and parse just the new tail.
                // Brings watcher-triggered refresh from ~280ms (full file parse)
                // down to a few ms for typical single-message appends.
                //
                // The tail-signature check below guards against rewind / edit /
                // session-fork scenarios where the prefix may have been
                // rewritten even though the new fileSize is larger than the
                // old. If the last ~128 cached bytes no longer match, something
                // modified content we had already parsed → fall back to a full
                // re-parse. See ClaudeStorageServiceTests for the forced
                // failure mode.
                // All offsets here are line-snapped: `parsedEndOffset`
                // always sits just after a '\n', and tailMessages only
                // consumes up to the last complete line it sees. That's
                // what keeps this path correct while Claude is mid-append:
                // a long JSONL line is written in several syscalls, and a
                // refresh can land between them. Resuming from a raw stat
                // size instead would either re-parse bytes twice (duplicate
                // messages) or resume mid-line (the straddling message
                // silently dropped forever).
                if fileSize > cached.parsedEndOffset,
                   let currentSignature = try? TranscriptTailReader.signature(of: transcriptURL, upTo: cached.parsedEndOffset),
                   currentSignature == cached.tailSignature,
                   let appended = try? tailMessages(
                       transcriptURL,
                       fromOffset: cached.parsedEndOffset,
                       upTo: fileSize
                   ),
                   !appended.containsInterruptionMarker {
                    // Roll the visible window forward: append the new
                    // messages, filter if needed, then trim back to the
                    // display cap. Drops the oldest messages from the
                    // cached list when a long-running session keeps
                    // growing past the cap.
                    let known = Set(cached.loaded.messages.map(\.id))
                    let appendedFiltered = appended.messages.filter {
                        !known.contains($0.id) && !(filterToFinalOnly && $0.isIntermediate)
                    }
                    let merged = mergeInTimestampOrder(cached.loaded.messages, appendedFiltered)
                    let capped = Array(merged.suffix(messageCap))
                    let loaded = LoadedTranscript(
                        messages: capped,
                        newestAssistantTimestamp: [
                            cached.loaded.newestAssistantTimestamp,
                            appended.messages.newestAssistantTimestamp,
                        ].compactMap(\.self).max()
                    )
                    let newSignature = (try? TranscriptTailReader.signature(of: transcriptURL, upTo: appended.endOffset)) ?? Data()
                    transcriptCache[cacheKey] = CachedTranscript(
                        modifiedAt: modifiedAt,
                        parsedEndOffset: appended.endOffset,
                        tailSignature: newSignature,
                        loaded: loaded,
                        filterToFinalOnly: filterToFinalOnly
                    )
                    PerfLog.mark("Storage.loadTranscript incremental appended=\(appended.messages.count) capped=\(capped.count) filterFinalOnly=\(filterToFinalOnly)")
                    return loaded
                }
            }

            // Cold read, cache miss, file shrank, prefix mutated, or in-place
            // edit: tail-load only as much of the file as we need to fill the
            // display cap. Long sessions parse a fixed-size tail (~256 KB)
            // instead of the whole multi-MB JSONL, which is the dominant
            // cold-load win for chatty sessions.
            let tailLoad = try PerfLog.time("Storage.loadTranscript.tailLoad") {
                try loadTranscriptTail(
                    url: transcriptURL,
                    targetCount: messageCap,
                    filterToFinalOnly: filterToFinalOnly
                )
            }
            let signature = (try? TranscriptTailReader.signature(of: transcriptURL, upTo: tailLoad.endOffset)) ?? Data()
            transcriptCache[cacheKey] = CachedTranscript(
                modifiedAt: modifiedAt,
                parsedEndOffset: tailLoad.endOffset,
                tailSignature: signature,
                loaded: tailLoad.loaded,
                filterToFinalOnly: filterToFinalOnly
            )
            return tailLoad.loaded
        }
    }

    // Read the file backward in expanding windows until we have at least
    // `targetCount` user/assistant messages (after applying the optional
    // intermediate-filter), or until we've read the entire file. The
    // window starts at 256 KB and doubles each iteration — bounding the
    // worst case (a session full of giant code-block messages, or a
    // chatty tool-use-heavy session under final-only mode where the
    // filter eats most of each window) without paying the huge-window
    // cost in the common case.
    private func loadTranscriptTail(
        url: URL,
        targetCount: Int,
        filterToFinalOnly: Bool
    ) throws -> (loaded: LoadedTranscript, endOffset: Int) {
        let nothing = LoadedTranscript(messages: [], newestAssistantTimestamp: nil)
        var windowSize = Self.initialTailWindowBytes
        while true {
            let window = try TranscriptTailReader.readTrailingWindow(url: url, windowSize: windowSize)
            let settled = ClaudeTranscriptParser.settledByteCount(of: window.data)
            let endOffset = window.endOffset - (window.data.count - settled)
            if settled == 0 {
                if window.coversWholeFile { return (nothing, endOffset) }
                // Single record longer than the window — widen.
                windowSize = max(windowSize * 2, windowSize + Self.initialTailWindowBytes)
                continue
            }
            let raw = String(decoding: window.data.prefix(settled), as: UTF8.self)
            let allMessages = ClaudeTranscriptParser.parseTranscript(raw)
            let filtered = filterToFinalOnly
                ? allMessages.filter { !$0.isIntermediate }
                : allMessages
            if filtered.count >= targetCount || window.coversWholeFile {
                let loaded = LoadedTranscript(
                    messages: Array(filtered.suffix(targetCount)),
                    newestAssistantTimestamp: allMessages.newestAssistantTimestamp
                )
                return (loaded, endOffset)
            }
            windowSize *= 2
        }
    }

    private static let initialTailWindowBytes = 256 * 1024

    // Read bytes [offset, limit), trim back to the last complete line, decode
    // as UTF-8, parse as JSONL. Returns the parsed messages plus the absolute
    // offset just past the last consumed newline — the caller stores that as
    // the resume point, so a line that straddles two reads (Claude mid-append)
    // is parsed exactly once, when it's complete. `offset` is always on a
    // clean line boundary because every stored resume point is itself
    // newline-snapped. Bounding the read at `limit` (the stat'd size) keeps
    // the parse window consistent with the size recorded alongside it even
    // when the file grows during the read.
    //
    // Invalid bytes are replaced while decoding, here and in the cold load: a
    // strict decode would fail on the same byte every time, hiding every
    // message after it.
    private func tailMessages(
        _ url: URL,
        fromOffset offset: Int,
        upTo limit: Int
    ) throws -> (messages: [TranscriptMessage], endOffset: Int, containsInterruptionMarker: Bool) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        guard limit > offset,
              let data = try handle.read(upToCount: limit - offset),
              !data.isEmpty,
              let lastNewline = data.lastIndex(of: 0x0A) else {
            // Nothing readable, or only a partial line so far — consume
            // nothing; the next refresh resumes from the same offset.
            return ([], offset, false)
        }
        let complete = Data(data[...lastNewline])
        let settled = ClaudeTranscriptParser.settledByteCount(of: complete)
        let tail = String(decoding: complete.prefix(settled), as: UTF8.self)
        // Escape-to-edit appends an interruption marker whose effect
        // reaches BACKWARD: the aborted prompt it cancels is usually
        // already in the cached window, where an append-only merge
        // can't remove it. The caller falls back to a full tail-load
        // when the marker shows up. Raw-text check (the parser hides
        // the marker from its output); a user literally typing the
        // marker text just costs one harmless full reload.
        let containsMarker = tail.contains(ClaudeTranscriptParser.interruptionMarkerPrefix)
        return (ClaudeTranscriptParser.parseTranscript(tail), offset + settled, containsMarker)
    }

    // Fast path: if the tail's earliest message is at-or-after the cached
    // tail, the merged list is already sorted. Only re-sort when we detect
    // an out-of-order timestamp (should be rare given JSONL is append-only
    // and Claude writes chronologically).
    private func mergeInTimestampOrder(
        _ cached: [TranscriptMessage],
        _ appended: [TranscriptMessage]
    ) -> [TranscriptMessage] {
        guard let lastCached = cached.last,
              let firstNew = appended.first,
              firstNew.timestamp < lastCached.timestamp else {
            return cached + appended
        }
        return (cached + appended).sorted { $0.timestamp < $1.timestamp }
    }

    private func fileModificationDate(for fileURL: URL) -> Date? {
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return nil
        }

        return try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
}

private struct CachedSessionSummary {
    let modifiedAt: Date
    // False when the title may be wrong: nobody needed it, or the scan failed.
    let titleWasScanned: Bool
    let summary: SessionSummary
}

private struct CachedTranscript {
    let modifiedAt: Date
    // Absolute byte offset just past the last line we parsed — NOT the
    // raw stat'd file size. Always newline-snapped so the incremental
    // path can resume mid-append without duplicating or dropping the
    // line in flight.
    let parsedEndOffset: Int
    let tailSignature: Data
    let loaded: LoadedTranscript
    // Mode this entry was produced under. The tail-loader widens
    // until it has enough post-filter messages for the right cap;
    // a cache entry produced for the other mode can't satisfy
    // current callers (different cap, different filtered set).
    let filterToFinalOnly: Bool
}
