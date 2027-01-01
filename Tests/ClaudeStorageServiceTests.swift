import Foundation
import Testing
@testable import AgentsAloud

struct ClaudeStorageServiceTests {
    @Test
    func loadTranscriptIncorporatesAppendedJSONLLines() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        let initialMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(initialMessages.map(\.id) == ["user-1", "assistant-1"])

        // Appending a new line exercises the incremental tail-parse path: the
        // cached file length is preserved, we seek past it, parse the new
        // suffix, and merge. If this test ever fails after the `.jsonl`
        // content is appended to, the incremental path in
        // ClaudeStorageService.loadTranscript has regressed.
        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appendedLine.utf8))
        try handle.close()

        let updatedMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(updatedMessages.map(\.id) == ["user-1", "assistant-1", "user-2"])
        #expect(updatedMessages.last?.text == "Follow-up prompt.")
    }

    @Test
    func loadTranscriptParsesLineStraddlingTwoRefreshesExactlyOnce() async throws {
        // Claude writes long JSONL lines in several syscalls, so a
        // watcher-triggered refresh can observe the file mid-line. The
        // incremental path must neither drop the straddling line (the
        // old failure: the cached resume offset landed mid-line, so
        // the fragment never decoded as JSON and the message was lost
        // until a full reparse) nor parse any line twice (duplicate
        // message IDs in the cached window).
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        let initialMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(initialMessages.map(\.id) == ["user-1", "assistant-1"])

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        // First half of the next record, no trailing newline — the
        // state a refresh sees mid-append.
        let splitIndex = appendedLine.index(appendedLine.startIndex, offsetBy: 60)
        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        try append(String(appendedLine[..<splitIndex]))

        let midMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(midMessages.map(\.id) == ["user-1", "assistant-1"])

        // Complete the straddling line and add one more full record.
        try await Task.sleep(for: .milliseconds(50))
        try append(String(appendedLine[splitIndex...]) + secondAppendedLine)

        let finalMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(finalMessages.map(\.id) == ["user-1", "assistant-1", "user-2", "user-3"])
    }

    @Test
    func escapeEditAcrossRefreshesRemovesTheAbortedPrompt() async throws {
        // The interruption marker's effect reaches BACKWARD: the
        // prompt it cancels is usually already in the cached window
        // from an earlier refresh, where an append-only merge can't
        // remove it. The incremental path must detect the marker in
        // the appended tail and fall back to a full tail-load.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        // The user sends a prompt — it lands in the cached window via
        // the incremental path.
        try await Task.sleep(for: .milliseconds(50))
        try append(#"{"type":"user","origin":{"kind":"human"},"uuid":"user-aborted","timestamp":"2026-04-17T17:00:02Z","sessionId":"session-1","message":{"role":"user","content":"Draft with a mistake."}}"# + "\n")
        let midMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(midMessages.map(\.id) == ["user-1", "assistant-1", "user-aborted"])

        // Escape-edit: marker + edited resend arrive in the next
        // appended tail. The aborted prompt must disappear.
        try await Task.sleep(for: .milliseconds(50))
        try append(
            #"{"type":"user","uuid":"marker-1","timestamp":"2026-04-17T17:00:08Z","sessionId":"session-1","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"# + "\n"
            + #"{"type":"user","origin":{"kind":"human"},"uuid":"user-edited","timestamp":"2026-04-17T17:00:09Z","sessionId":"session-1","message":{"role":"user","content":"Draft, corrected."}}"# + "\n"
        )

        let finalMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(finalMessages.map(\.id) == ["user-1", "assistant-1", "user-edited"])
    }

    @Test
    func loadTranscriptFallsBackToFullParseWhenPrefixMutated() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        _ = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages

        // Simulate a rewind / fork / in-place edit by replacing the file with
        // strictly larger but entirely different content. The cache thinks the
        // prefix is intact (fileSize > cached.fileSize triggers the incremental
        // fast path), but the bytes at the cached offset no longer match the
        // stored tail signature, so the code must fall back to a full parse.
        try await Task.sleep(for: .milliseconds(50))
        try rewrittenTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let updatedMessages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(updatedMessages.map(\.id) == ["user-A", "assistant-A", "user-B"])
        #expect(updatedMessages.last?.text == "Follow-up on the new branch.")
    }

    @Test
    func loadSessionsFiltersBySinceAndHonorsMinimumFloor() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        // Write three transcripts at three different mtimes.
        let now = Date()
        let ancient = now.addingTimeInterval(-10 * 24 * 60 * 60)  // 10 days ago
        let old = now.addingTimeInterval(-2 * 24 * 60 * 60)       // 2 days ago
        let fresh = now.addingTimeInterval(-60 * 60)              // 1 hour ago

        try writeTranscript(at: projectDirectory.appendingPathComponent("ancient.jsonl"), mtime: ancient)
        try writeTranscript(at: projectDirectory.appendingPathComponent("old.jsonl"), mtime: old)
        try writeTranscript(at: projectDirectory.appendingPathComponent("fresh.jsonl"), mtime: fresh)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)

        // 24h window with no minimum floor → only the fresh one.
        let twentyFourHoursAgo = now.addingTimeInterval(-24 * 60 * 60)
        let recentOnly = try await service.loadSessions(since: twentyFourHoursAgo, minimumCount: 0)
        #expect(recentOnly.count == 1)
        #expect(recentOnly.first?.transcriptURL.lastPathComponent == "fresh.jsonl")

        // Same window, minimum floor of 2 → falls back to the two most recent
        // (fresh + old), even though `old` is outside the window.
        let withFloor = try await service.loadSessions(since: twentyFourHoursAgo, minimumCount: 2)
        #expect(withFloor.count == 2)
        let names = withFloor.map(\.transcriptURL.lastPathComponent)
        #expect(names.contains("fresh.jsonl"))
        #expect(names.contains("old.jsonl"))
        #expect(!names.contains("ancient.jsonl"))
    }

    @Test
    func loadSessionsFloorIsNotInflatedByAiTitleOnlyArtifacts() async throws {
        // Regression: the old code precomputed `targetCount` as
        // `max(withinWindowRawCount, floor)` where withinWindowRawCount
        // included ai-title-only CLI rewriter artifacts. With a handful
        // of real sessions and many artifacts clustered at the top of
        // the mtime list, the loop walked much deeper into old history
        // than the 24-hour-plus-floor policy intended. The walk-until-
        // enough fix bases the stop condition on accreted valid-summary
        // count, so artifacts don't inflate anything.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        let now = Date()
        // Ten CLI-rewriter artifacts within the last hour — newest
        // mtime, ai-title-only, no real turns.
        for index in 0..<10 {
            let url = projectDirectory.appendingPathComponent("artifact-\(index).jsonl")
            try writeAiTitleOnlyArtifact(at: url, sessionID: "artifact-\(index)",
                                         mtime: now.addingTimeInterval(-60 * Double(index)))
        }
        // Two real sessions inside the 24-hour window.
        try writeTranscript(at: projectDirectory.appendingPathComponent("real-recent-1.jsonl"),
                            mtime: now.addingTimeInterval(-2 * 60 * 60))
        try writeTranscript(at: projectDirectory.appendingPathComponent("real-recent-2.jsonl"),
                            mtime: now.addingTimeInterval(-3 * 60 * 60))
        // Five older real sessions well outside the window. If the old
        // inflation bug resurfaces, some of these would get pulled in.
        for index in 0..<5 {
            let url = projectDirectory.appendingPathComponent("old-\(index).jsonl")
            try writeTranscript(at: url, mtime: now.addingTimeInterval(-Double(10 + index) * 24 * 60 * 60))
        }

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let twentyFourHoursAgo = now.addingTimeInterval(-24 * 60 * 60)

        // Floor 2: within-window gives us the two real recent sessions,
        // exactly hitting the floor. Should NOT backfill into old
        // history. Artifacts should be filtered out entirely.
        let result = try await service.loadSessions(since: twentyFourHoursAgo, minimumCount: 2)
        let names = Set(result.map(\.transcriptURL.lastPathComponent))
        #expect(result.count == 2)
        #expect(names == ["real-recent-1.jsonl", "real-recent-2.jsonl"])

        // Floor 5: within-window gives 2, floor requires 5 → backfill
        // three of the older ones, still no artifacts.
        let withFloor = try await service.loadSessions(since: twentyFourHoursAgo, minimumCount: 5)
        let withFloorNames = withFloor.map(\.transcriptURL.lastPathComponent)
        #expect(withFloor.count == 5)
        #expect(withFloorNames.contains("real-recent-1.jsonl"))
        #expect(withFloorNames.contains("real-recent-2.jsonl"))
        #expect(withFloorNames.allSatisfy { !$0.hasPrefix("artifact-") })
    }

    private func writeTranscript(at url: URL, mtime: Date) throws {
        try initialTranscript.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    private func writeAiTitleOnlyArtifact(at url: URL, sessionID: String, mtime: Date) throws {
        // Matches what `claude --print --no-session-persistence` drops:
        // a single-line JSONL with nothing but the post-session ai-title
        // record. No user/assistant turns, no cwd.
        let line = "{\"type\":\"ai-title\",\"sessionId\":\"\(sessionID)\",\"aiTitle\":\"Artifact\"}\n"
        try line.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: url.path)
    }

    @Test
    func loadSessionsRecomputesSummaryWhenMetadataChangesWithoutTranscriptChange() async throws {
        // Regression: the summary cache was keyed on transcript mtime only,
        // so Claude updating a session title in .session_cache.json or
        // sessions-index.json without touching the JSONL left the sidebar
        // showing a stale summary until the transcript was re-touched.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        let sessionsIndexURL = projectDirectory.appendingPathComponent("sessions-index.json", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        // Start with a transcript whose first prompt is "Initial prompt.";
        // no metadata yet so the summary falls back to the first prompt.
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let firstPass = try await service.loadSessions()
        let initialSummary = try #require(firstPass.first?.summary)
        #expect(initialSummary.contains("Initial prompt"))

        // Now write a sessions-index.json with an AI-generated title,
        // WITHOUT touching the transcript. Old cache logic would keep
        // returning the first-prompt fallback.
        let indexJSON = """
        {
          "entries": [
            {
              "sessionId": "session-1",
              "fullPath": "\(transcriptURL.path)",
              "summary": "AI-generated distinctive title"
            }
          ]
        }
        """
        // Small sleep to ensure metadata mtime advances past transcript mtime
        // on filesystems with 1-second mtime resolution.
        try await Task.sleep(for: .milliseconds(50))
        try indexJSON.write(to: sessionsIndexURL, atomically: true, encoding: .utf8)

        let secondPass = try await service.loadSessions()
        let refreshedSummary = try #require(secondPass.first?.summary)
        #expect(refreshedSummary == "AI-generated distinctive title")
    }

    @Test
    func loadTranscriptCapsAtDisplayLimitForLongSessions() async throws {
        // Long-session cold-load contract: only the most recent
        // TranscriptDisplayLimits.messageCapIncludingIntermediates user/assistant messages
        // should come back, and they should be the *last* messages
        // chronologically (not the first cap, not a random slice).
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        let total = TranscriptDisplayLimits.messageCapIncludingIntermediates + 20  // exceed the cap by enough to be unambiguous
        try generatedTranscript(messageCount: total)
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        let messages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(messages.count == TranscriptDisplayLimits.messageCapIncludingIntermediates)
        // Last `cap` of `total` → starts at id index (total - cap).
        let firstReturnedIndex = total - TranscriptDisplayLimits.messageCapIncludingIntermediates
        #expect(messages.first?.id == "msg-\(firstReturnedIndex)")
        #expect(messages.last?.id == "msg-\(total - 1)")
    }

    @Test
    func loadTranscriptKeepsRollingWindowAcrossAppends() async throws {
        // Rolling-cap contract: when the cache is already full and new
        // messages are appended, the oldest cached messages drop out
        // of the returned list so the visible window stays bounded.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        // Start at exactly the cap so the very next append must shift
        // the window — this is the boundary where rolling kicks in.
        let initialCount = TranscriptDisplayLimits.messageCapIncludingIntermediates
        try generatedTranscript(messageCount: initialCount)
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        let initial = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(initial.count == TranscriptDisplayLimits.messageCapIncludingIntermediates)
        #expect(initial.first?.id == "msg-0")
        #expect(initial.last?.id == "msg-\(initialCount - 1)")

        // Append 5 more messages — should exercise the incremental
        // tail-parse path, not a cold reload.
        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        let extra = 5
        let appendBlock = (initialCount..<(initialCount + extra))
            .map { generatedLine(index: $0) }
            .joined()
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(appendBlock.utf8))
        try handle.close()

        let updated = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
        #expect(updated.count == TranscriptDisplayLimits.messageCapIncludingIntermediates)
        // Window slid forward by `extra`: oldest five are dropped.
        #expect(updated.first?.id == "msg-\(extra)")
        #expect(updated.last?.id == "msg-\(initialCount + extra - 1)")
    }

    @Test
    func compactionRepeatsDoNotUseUpTheWindow() async throws {
        let projectsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectsRoot) }

        let lines = (0..<80).map(generatedLine(index:))
        try lines[..<79].joined().write(to: transcriptURL, atomically: true, encoding: .utf8)
        let before = ClaudeStorageService(projectsRoot: projectsRoot)
        let session = try #require(try await before.loadSessions().first)
        _ = try await before.loadTranscript(for: session, filterToFinalOnly: false)

        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((lines[39..<79] + lines[79...]).joined().utf8))
        try handle.close()

        let newest = (30..<80).map { "msg-\($0)" }
        for service in [before, ClaudeStorageService(projectsRoot: projectsRoot)] {
            let messages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
            #expect(messages.map(\.id) == newest)
        }
    }

    // One damaged byte costs at most its own character, whether it is there when
    // the session is opened or arrives later.
    @Test
    func anInvalidByteDoesNotSilenceTheSession() async throws {
        let projectsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        func reply(_ id: String, _ text: String, second: Int) -> Data {
            let line = #"{"type":"assistant","uuid":"\#(id)","timestamp":"2026-12-31T20:00:0\#(second)Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"#
            // "?" stands for a byte that is never valid UTF-8.
            return Data((line + "\n").utf8.map { $0 == UInt8(ascii: "?") ? 0xFF : $0 })
        }
        func append(_ data: Data) async throws {
            try await Task.sleep(for: .milliseconds(20))  // ensure mtime advances
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.close()
        }

        try reply("a1", "one", second: 1).write(to: transcriptURL)
        let running = ClaudeStorageService(projectsRoot: projectsRoot)
        let session = try #require(try await running.loadSessions().first)
        _ = try await running.loadTranscript(for: session, filterToFinalOnly: false)

        try await append(reply("a2", "t?o", second: 2) + Data([0xFF, 0x0A]))
        try await append(reply("a3", "three", second: 3))
        for service in [running, ClaudeStorageService(projectsRoot: projectsRoot)] {
            let messages = try await service.loadTranscript(for: session, filterToFinalOnly: false).messages
            #expect(messages.map(\.text) == ["one", "t\u{FFFD}o", "three"])
        }
    }

    @Test
    func loadTranscriptFinalOnlyDropsIntermediateAssistantMessages() async throws {
        // Filter contract: with filterToFinalOnly: true, assistant
        // messages whose stop_reason is "tool_use" are dropped from
        // the returned list. Final assistants (any other stop_reason
        // or none) pass through. The cap is the smaller messageCapFinalOnly,
        // so on a fixture exceeding it, only the most recent finals
        // come back.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        // 15 intermediate assistants (stop_reason "tool_use"), then
        // 12 final assistants (stop_reason "end_turn"). All assistant
        // role for simplicity; the filter keys on isIntermediate, not
        // role.
        var lines: [String] = []
        for i in 0..<15 {
            lines.append(assistantLine(index: i, stopReason: "tool_use"))
        }
        for i in 15..<27 {
            lines.append(assistantLine(index: i, stopReason: "end_turn"))
        }
        try lines.joined().write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let session = try #require(sessions.first)

        let messages = try await service.loadTranscript(for: session, filterToFinalOnly: true).messages
        #expect(messages.count == TranscriptDisplayLimits.messageCapFinalOnly)
        // 12 finals (indices 15..26), last 10 → indices 17..26.
        #expect(messages.first?.id == "msg-17")
        #expect(messages.last?.id == "msg-26")
        // Sanity: all returned are non-intermediate.
        #expect(messages.allSatisfy { !$0.isIntermediate })
    }

    @Test(arguments: [false, true])
    func leadInWaitsForTheQuestionWrittenAfterIt(cachesFirst: Bool) async throws {
        // The text and the question it leads into are separate records. A
        // load that lands between the two can't tell the text from narration,
        // so it must leave it for the next one instead of deciding early.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        let prompt = #"{"type":"user","origin":{"kind":"human"},"uuid":"prompt","timestamp":"2026-12-31T17:00:00Z","sessionId":"session-1","cwd":"/tmp/demo","message":{"role":"user","content":"Pick a color."}}"# + "\n"
        let leadIn = #"{"type":"assistant","uuid":"lead-in","timestamp":"2026-12-31T17:00:01Z","sessionId":"session-1","message":{"id":"m1","role":"assistant","stop_reason":"tool_use","content":[{"type":"text","text":"Both would work."}]}}"# + "\n"
        let question = #"{"type":"assistant","uuid":"question","timestamp":"2026-12-31T17:00:02Z","sessionId":"session-1","message":{"id":"m1","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t","name":"AskUserQuestion","input":{"questions":[{"question":"Red or blue?","options":[]}]}}]}}"# + "\n"

        try prompt.write(to: transcriptURL, atomically: true, encoding: .utf8)
        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let session = try #require(try await service.loadSessions().first)
        func load() async throws -> [String] {
            try await service.loadTranscript(for: session, filterToFinalOnly: true).messages.map(\.id)
        }
        func append(_ text: String, second: Double) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try fileManager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(second)],
                ofItemAtPath: transcriptURL.path
            )
        }

        if cachesFirst { #expect(try await load() == ["prompt"]) }
        try append(leadIn, second: 10)
        #expect(try await load() == ["prompt"])
        try append(question, second: 20)
        #expect(try await load() == ["prompt", "lead-in", "question"])
    }

    // Generate a synthetic transcript with `messageCount` user/assistant
    // messages alternating, all timestamped sequentially so the parser's
    // chronological sort is well-defined. IDs are msg-0, msg-1, … so
    // tests can assert which slice came back.
    private func generatedTranscript(messageCount: Int) -> String {
        (0..<messageCount).map { generatedLine(index: $0) }.joined()
    }

    private func generatedLine(index: Int) -> String {
        let role = index.isMultiple(of: 2) ? "user" : "assistant"
        // Pad timestamp seconds so even 1000 messages sort lexically.
        let seconds = String(format: "%05d", index)
        let timestamp = "2026-04-17T17:00:00.\(seconds)Z"
        let id = "msg-\(index)"
        if role == "user" {
            return #"""
            {"type":"user","origin":{"kind":"human"},"uuid":"\#(id)","timestamp":"\#(timestamp)","sessionId":"session-1","cwd":"/tmp/demo-project","message":{"role":"user","content":"User message \#(index)."}}
            """# + "\n"
        } else {
            return #"""
            {"type":"assistant","uuid":"\#(id)","timestamp":"\#(timestamp)","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Assistant reply \#(index)."}]}}
            """# + "\n"
        }
    }

    // Assistant-only line generator with explicit stop_reason. Used by
    // the final-only filter test to construct a fixture with a known
    // mix of intermediate and final messages.
    private func assistantLine(index: Int, stopReason: String) -> String {
        let seconds = String(format: "%05d", index)
        let timestamp = "2026-04-17T17:00:00.\(seconds)Z"
        let id = "msg-\(index)"
        return #"""
        {"type":"assistant","uuid":"\#(id)","timestamp":"\#(timestamp)","sessionId":"session-1","cwd":"/tmp/demo-project","message":{"role":"assistant","stop_reason":"\#(stopReason)","content":[{"type":"text","text":"Assistant reply \#(index)."}]}}
        """# + "\n"
    }

    private var rewrittenTranscript: String {
        """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-A","timestamp":"2026-04-17T18:00:00Z","sessionId":"session-1","cwd":"/tmp/demo-project","message":{"role":"user","content":"A different first prompt after the rewind."}}
        {"type":"assistant","uuid":"assistant-A","timestamp":"2026-04-17T18:00:01Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"A different reply that takes the conversation a new direction."}]}}
        {"type":"user","origin":{"kind":"human"},"uuid":"user-B","timestamp":"2026-04-17T18:00:02Z","sessionId":"session-1","message":{"role":"user","content":"Follow-up on the new branch."}}

        """
    }

    private var initialTranscript: String {
        """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-1","cwd":"/tmp/demo-project","message":{"role":"user","content":"Initial prompt."}}
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Reply."}]}}

        """
    }

    // A rename whose sole custom-title record sits past the 20-line head
    // and more than 32 KB before EOF must still title the sidebar row.
    // This is the dormant-session desktop rename shape: one custom-title
    // record, never re-affirmed, with stale ai-title records appended
    // after it (observed CLI 2.1.219, 2026-08). Without the deep scan,
    // the tail-window ai-title wins and the rename never shows.
    @Test
    func sidebarTitleUsesCustomTitleBuriedBeyondTheSummarizeWindow() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        try buriedRenameTranscript(customTitle: "My real name")
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "My real name")
    }

    @Test
    func sidebarTitlePicksUpARenameAppendedAfterTheInitialLoad() async throws {
        // Exercises the incremental resume path: the first load scans the
        // whole file and finds no custom-title; the rename then lands in
        // the appended region, which is all the second scan reads.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        try (generatedTranscript(messageCount: 30) + aiTitleLine(title: "Auto title"))
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let beforeRename = try await service.loadSessions()
        #expect(beforeRename.first?.summary == "Auto title")

        // The rename, then enough further traffic to bury it past the
        // tail window — the shape a later refresh actually sees.
        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        var appended = customTitleLine(title: "Renamed later")
        for index in 30..<330 {
            appended += generatedLine(index: index)
        }
        appended += aiTitleLine(title: "Auto title")
        try handle.write(contentsOf: Data(appended.utf8))
        try handle.close()

        let afterRename = try await service.loadSessions()
        #expect(afterRename.first?.summary == "Renamed later")
    }

    @Test
    func sidebarTitlePrefersTheNewestCustomTitleWhenSeveralExist() async throws {
        // The re-affirm case: an old rename deep in the file, a newer one
        // near EOF. The tail-window parse must win over the deep scan.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        try (buriedRenameTranscript(customTitle: "Old name") + customTitleLine(title: "New name"))
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "New name")
    }

    @Test
    func sidebarTitleIgnoresCustomTitleTextInsideMessageContent() async throws {
        // A message QUOTING a custom-title record (this very bug being
        // discussed in a session, say) JSON-escapes the inner quotes, so
        // the raw-byte scan must not match it — and even a matched line
        // only counts when the record itself decodes as type
        // custom-title.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        let quotingLine = #"{"type":"user","origin":{"kind":"human"},"uuid":"user-q","timestamp":"2026-04-17T17:10:00Z","sessionId":"session-1","cwd":"/tmp/demo-project","message":{"role":"user","content":"Why does {\"type\":\"custom-title\",\"customTitle\":\"Fake name\"} not show up?"}}"# + "\n"
        try (generatedTranscript(messageCount: 4) + quotingLine + aiTitleLine(title: "Auto title"))
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "Auto title")
    }

    @Test
    func sidebarTitleDropsAStaleCustomTitleAfterTheFileIsRewritten() async throws {
        // Session fork / rewind can replace the file wholesale. A shrink
        // resets the scan state, so a custom-title that only existed in
        // the discarded content must not linger.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        try buriedRenameTranscript(customTitle: "Doomed name")
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let beforeRewrite = try await service.loadSessions()
        #expect(beforeRewrite.first?.summary == "Doomed name")

        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        try (generatedTranscript(messageCount: 6) + aiTitleLine(title: "Fresh auto title"))
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let afterRewrite = try await service.loadSessions()
        #expect(afterRewrite.first?.summary == "Fresh auto title")
    }

    // A single >32 KB record that renders nothing (giant tool results,
    // base64 screenshots) used to fill the fixed summarize tail, so
    // lastActivityAt fell back to whatever the 20-line head saw — an
    // actively-working session showed as days idle and sank to the
    // bottom of the sidebar. The tail must widen until it reaches a
    // visible message.
    @Test
    func sidebarActivityTimestampSurvivesGiantToolResultRecordsInTheTail() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        // 30 visible messages (newest outside the 20-line head), one
        // final visible message a full minute later — generatedLine
        // timestamps differ only in sub-millisecond fractions that
        // collapse to equal Dates, so the assertion needs a genuinely
        // distinct instant — then a 48 KB meta record that renders
        // nothing and swallows the whole default 32 KB tail window.
        var transcript = generatedTranscript(messageCount: 30)
        transcript += #"{"type":"user","origin":{"kind":"human"},"uuid":"msg-final","timestamp":"2026-04-17T17:01:00Z","sessionId":"session-1","message":{"role":"user","content":"The newest visible message."}}"#
            + "\n"
        transcript += #"{"type":"user","isMeta":true,"message":{"role":"user","content":""#
            + String(repeating: "x", count: 48 * 1024) + "\"}}\n"
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        let summary = try #require(sessions.first)

        let expected = try #require(ISO8601DateFormatter().date(from: "2026-04-17T17:01:00Z"))
        #expect(summary.lastActivityAt == expected)
    }

    // Old-format (≤2.1.219) rename cycle: the process re-affirms the
    // CURRENT rename, so renaming A → B → back to A must show A. The
    // ai-title record marks the file old-format, where last-wins (not
    // first-occurrence) is the sound rule.
    // JSON allows these characters unescaped inside a string, where they don't
    // end the record.
    @Test(arguments: ["\u{2028}", "\u{2029}", "\u{85}"])
    func sidebarReadsRecordsContainingUnicodeLineSeparators(separator: String) async throws {
        let projectsRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectsRoot) }
        // Long enough for the newest message to be found from the end of the
        // file, not among the opening lines.
        let filler = (0..<400).map { _ in #"{"type":"mode","sessionId":"session-1"}"# + "\n" }.joined()
        try (#"{"type":"user","origin":{"kind":"human"},"uuid":"u1","timestamp":"2026-12-31T20:00:00Z","sessionId":"session-1","cwd":"/tmp/demo","message":{"role":"user","content":"First\#(separator)prompt"}}"# + "\n"
            + filler
            + #"{"type":"assistant","uuid":"a1","timestamp":"2026-12-31T20:05:00Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Newest\#(separator)reply"}]}}"# + "\n"
        ).write(
            to: projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false),
            atomically: true,
            encoding: .utf8
        )

        let session = try #require(try await ClaudeStorageService(projectsRoot: projectsRoot).loadSessions().first)
        #expect(session.firstPrompt == "First\(separator)prompt")
        #expect(session.summary == "First\(separator)prompt")
        #expect(session.lastActivityAt == ISO8601DateFormatter().date(from: "2026-12-31T20:05:00Z"))
    }

    @Test
    func sidebarTitleOldFormatRenameCycleShowsTheRevertedName() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        var transcript = aiTitleLine(title: "Auto title")
        transcript += generatedTranscript(messageCount: 2)
        transcript += customTitleLine(title: "Alpha")
        transcript += customTitleLine(title: "Beta")
        transcript += generatedLine(index: 2)
        transcript += customTitleLine(title: "Alpha")  // the revert, re-affirmed
        transcript += customTitleLine(title: "Alpha")
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "Alpha")
    }

    // Cross-version resume: an old-format session renamed while dormant
    // (one custom-title record, ai-titles before it), then resumed on
    // 2.1.222+ where the process re-affirms its stale pre-rename AUTO
    // title as custom-title records. The ai-title strings mark that
    // title as machine-generated, so the rename must survive.
    @Test
    func sidebarTitleCrossVersionResumeKeepsTheRenameOverStaleAutoReaffirms() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        var transcript = aiTitleLine(title: "Check status of pending pull requests")
        transcript += generatedTranscript(messageCount: 2)
        transcript += aiTitleLine(title: "Check status of pending pull requests")
        transcript += customTitleLine(title: "Gmail send/draft parity")  // dormant rename
        transcript += generatedLine(index: 2)
        transcript += customTitleLine(title: "Check status of pending pull requests")  // 2.1.222 resume
        transcript += customTitleLine(title: "Check status of pending pull requests")
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "Gmail send/draft parity")
    }

    @Test
    func sidebarTitlePicksUpACustomTitleLineCompletedAcrossRefreshes() async throws {
        // Claude writes long lines in several syscalls; a refresh can land
        // mid-record. The half-written record must not corrupt anything,
        // and the completed record must be picked up by the NEXT refresh
        // (the scan checkpoint only advances past complete lines).
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        try generatedTranscript(messageCount: 4)
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        _ = try await service.loadSessions()

        let fullLine = customTitleLine(title: "Landed in two writes")
        let splitIndex = fullLine.index(fullLine.startIndex, offsetBy: 30)

        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        try append(String(fullLine[..<splitIndex]))
        let midWrite = try await service.loadSessions()
        #expect(midWrite.first?.summary.contains("User message") == true)

        try await Task.sleep(for: .milliseconds(50))
        try append(String(fullLine[splitIndex...]))
        let completed = try await service.loadSessions()
        #expect(completed.first?.summary == "Landed in two writes")
    }

    @Test
    func sidebarTitleFindsARecordStraddlingTheScanChunkBoundary() async throws {
        // The scanner reads in 4 MiB chunks with a small carry so a
        // pattern split across the boundary still matches. Build a file
        // where the `"custom-title"` bytes span exactly that boundary.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        let chunkSize = 4 * 1024 * 1024
        var transcript = generatedTranscript(messageCount: 2)
        // Pad with a filler record so the NEXT line starts 7 bytes before
        // the chunk boundary — putting the boundary in the middle of the
        // `{"type":"custom-title"` prefix (pattern starts at line offset 8).
        let targetLineStart = chunkSize - 7
        let fillerPrefix = #"{"type":"filler","text":""#
        let fillerSuffix = "\"}\n"
        let padding = targetLineStart - transcript.utf8.count - fillerPrefix.utf8.count - fillerSuffix.utf8.count
        transcript += fillerPrefix + String(repeating: "x", count: padding) + fillerSuffix
        transcript += customTitleLine(title: "Across the boundary")
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "Across the boundary")
    }

    // CLI 2.1.222+ shape: no ai-title records at all — the AUTO title is
    // written as custom-title records re-affirmed every turn, identical
    // in shape to a real rename. The user's rename appears ONCE with
    // auto re-affirms before AND after it. Last-wins would regress to
    // the auto title the moment the next turn lands (the shipped bug:
    // the rename showed briefly, then reverted); the first-occurrence
    // rule keeps the rename.
    @Test
    func sidebarTitleKeepsARenameDespiteAutoTitleReaffirmsAfterIt() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        var transcript = customTitleLine(title: "Yo yo yo")
        transcript += generatedTranscript(messageCount: 4)
        transcript += customTitleLine(title: "Yo yo yo")
        transcript += customTitleLine(title: "Memory consolidation")  // the rename
        transcript += generatedLine(index: 4)
        transcript += customTitleLine(title: "Yo yo yo")  // stale auto re-affirm, last in file
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let sessions = try await service.loadSessions()
        #expect(sessions.first?.summary == "Memory consolidation")
    }

    @Test
    func sidebarTitleSurvivesAutoReaffirmsAppendedAfterTheInitialLoad() async throws {
        // The regression as the user actually hits it, across refreshes:
        // auto title shows first, the rename lands and shows correctly,
        // then the next turn's stale auto re-affirm must NOT flip it
        // back. Exercises seenTitles carrying across incremental scans.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-StorageTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        try (customTitleLine(title: "Auto title") + generatedTranscript(messageCount: 4))
            .write(to: transcriptURL, atomically: true, encoding: .utf8)

        let service = ClaudeStorageService(projectsRoot: projectsRoot)
        let beforeRename = try await service.loadSessions()
        #expect(beforeRename.first?.summary == "Auto title")

        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        try append(customTitleLine(title: "Renamed by user"))
        let atRename = try await service.loadSessions()
        #expect(atRename.first?.summary == "Renamed by user")

        try await Task.sleep(for: .milliseconds(50))
        try append(generatedLine(index: 4) + customTitleLine(title: "Auto title"))
        let afterReaffirm = try await service.loadSessions()
        #expect(afterReaffirm.first?.summary == "Renamed by user")
    }

    // ~30 real turns, the rename, then enough further turns (~60 KB)
    // that the custom-title sits beyond both the 20-line head and the
    // 32 KB tail of the summarize window, with a stale ai-title in the
    // tail trying to win.
    private func buriedRenameTranscript(customTitle: String) -> String {
        var transcript = generatedTranscript(messageCount: 30)
        transcript += customTitleLine(title: customTitle)
        for index in 30..<330 {
            transcript += generatedLine(index: index)
        }
        transcript += aiTitleLine(title: "Stale auto title")
        return transcript
    }

    private func customTitleLine(title: String) -> String {
        #"{"type":"custom-title","customTitle":"\#(title)","sessionId":"session-1"}"# + "\n"
    }

    private func aiTitleLine(title: String) -> String {
        #"{"type":"ai-title","aiTitle":"\#(title)","sessionId":"session-1"}"# + "\n"
    }

    private var appendedLine: String {
        #"{"type":"user","origin":{"kind":"human"},"uuid":"user-2","timestamp":"2026-04-17T17:00:02Z","sessionId":"session-1","message":{"role":"user","content":"Follow-up prompt."}}"# + "\n"
    }

    private var secondAppendedLine: String {
        #"{"type":"user","origin":{"kind":"human"},"uuid":"user-3","timestamp":"2026-04-17T17:00:03Z","sessionId":"session-1","message":{"role":"user","content":"Another follow-up."}}"# + "\n"
    }
}
