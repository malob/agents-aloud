import Foundation
import Testing
@testable import AgentsAloud

struct ClaudeTranscriptParserTests {
    @Test
    func parseTranscriptReturnsSortedSpeakableMessagesOnly() {
        let rawTranscript = """
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:02Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"First paragraph."},{"type":"tool_use","name":"Read"},{"type":"text","text":"Second paragraph."}]}}
        {"type":"user","uuid":"meta-user","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","isMeta":true,"message":{"role":"user","content":"Hook output"}}
        {"type":"assistant","uuid":"assistant-2","timestamp":"2026-04-17T17:00:03Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"tool_use","name":"Bash"}]}}
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-123","message":{"role":"user","content":"Tell me what happened."}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.map(\.id) == ["user-1", "assistant-1"])
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.map(\.text) == [
            "Tell me what happened.",
            "First paragraph.\n\nSecond paragraph.",
        ])
        #expect(messages.map(\.content) == [
            .plainText("Tell me what happened."),
            .plainText("First paragraph.\n\nSecond paragraph."),
        ])
        #expect(messages.allSatisfy { $0.sessionID == "session-123" })
    }

    @Test
    func parseTranscriptRendersImageBearingUserMessagesFromArrayContent() {
        // A user prompt with attached images is stored as an array of
        // content blocks (text + image) rather than a bare string. The
        // text must still render. Sibling records must not surface as
        // user bubbles: the isMeta "[Image: source: …]" annotation and
        // a tool_result envelope (also array content, but no text block).
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-img","timestamp":"2026-04-17T17:00:00Z","sessionId":"s","message":{"role":"user","content":[{"type":"text","text":"Here's a screenshot, any idea?"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AAAA"}}]}}
        {"type":"user","uuid":"meta-img","timestamp":"2026-04-17T17:00:01Z","sessionId":"s","isMeta":true,"message":{"role":"user","content":[{"type":"text","text":"[Image: source: /tmp/shot.png]"}]}}
        {"type":"user","uuid":"tool-res","timestamp":"2026-04-17T17:00:02Z","sessionId":"s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"x","content":"output"}]}}
        {"type":"assistant","uuid":"a-1","timestamp":"2026-04-17T17:00:03Z","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"Looking now."}]}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.map(\.id) == ["user-img", "a-1"])
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.first?.text == "Here's a screenshot, any idea?")
    }

    @Test
    func parseTranscriptAcceptsFractionalAndStandardISO8601Timestamps() {
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00.250Z","sessionId":"session-123","message":{"role":"user","content":"Fractional time"}}
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"Standard time"}]}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.count == 2)
        #expect(messages[0].text == "Fractional time")
        #expect(messages[1].text == "Standard time")
        #expect(messages.allSatisfy {
            if case .plainText = $0.content {
                return true
            }

            return false
        })
    }

    @Test
    func parseTranscriptRecognizesMarkdownEdges() {
        let rawTranscript = """
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:02Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"1. item"}]}}
        {"type":"assistant","uuid":"assistant-2","timestamp":"2026-04-17T17:00:03Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"1.item"}]}}
        {"type":"assistant","uuid":"assistant-3","timestamp":"2026-04-17T17:00:04Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"`inline code`"}]}}
        {"type":"assistant","uuid":"assistant-4","timestamp":"2026-04-17T17:00:05Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"[link](https://example.com)"}]}}
        {"type":"assistant","uuid":"assistant-5","timestamp":"2026-04-17T17:00:06Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"![alt](https://example.com/image.png)"}]}}
        {"type":"assistant","uuid":"assistant-6","timestamp":"2026-04-17T17:00:07Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"**bold** __underline__ ~~strike~~"}]}}
        {"type":"assistant","uuid":"assistant-7","timestamp":"2026-04-17T17:00:08Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"> quote"}]}}
        {"type":"assistant","uuid":"assistant-8","timestamp":"2026-04-17T17:00:09Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"| head |\\n| --- |\\n| cell |"}]}}
        {"type":"assistant","uuid":"assistant-9","timestamp":"2026-04-17T17:00:10Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"---"}]}}
        {"type":"assistant","uuid":"assistant-10","timestamp":"2026-04-17T17:00:11Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"10. item"}]}}
        {"type":"assistant","uuid":"assistant-11","timestamp":"2026-04-17T17:00:12Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"1.2.3"}]}}
        {"type":"assistant","uuid":"assistant-12","timestamp":"2026-04-17T17:00:13Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"Normal prose paragraph."}]}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.map(\.content) == [
            .markdown("1. item"),
            .plainText("1.item"),
            .markdown("`inline code`"),
            .markdown("[link](https://example.com)"),
            .markdown("![alt](https://example.com/image.png)"),
            .markdown("**bold** __underline__ ~~strike~~"),
            .markdown("> quote"),
            .markdown("| head |\n| --- |\n| cell |"),
            .markdown("---"),
            .markdown("10. item"),
            .plainText("1.2.3"),
            .plainText("Normal prose paragraph."),
        ])
    }

    @Test
    func summarizeTranscriptPrefersCustomTitleOverAIAndMetadata() {
        let fileURL = URL(fileURLWithPath: "/tmp/project/session-123.jsonl")
        let modifiedAt = Date(timeIntervalSince1970: 1_713_374_400)
        var metadataIndex = ProjectMetadataIndex()
        metadataIndex.merge(
            SessionMetadata(summary: "Metadata Title", source: .sessionCache),
            forFilePath: fileURL.path,
            sessionID: "session-123"
        )
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","cwd":"/Users/malo/Code/project","message":{"role":"user","content":"Please review this branch."}}
        {"type":"ai-title","sessionId":"session-123","aiTitle":"AI Title"}
        {"type":"custom-title","sessionId":"session-123","customTitle":"Custom Title"}
        """

        let summary = ClaudeTranscriptParser.summarizeTranscript(
            rawTranscript,
            fileURL: fileURL,
            modifiedAt: modifiedAt,
            projectMetadataIndex: metadataIndex
        )

        #expect(summary != nil)
        #expect(summary?.id == "session-123")
        #expect(summary?.summary == "Custom Title")
        #expect(summary?.firstPrompt == "Please review this branch.")
        #expect(summary?.projectPath == "/Users/malo/Code/project")
    }

    @Test
    func summarizeTranscriptFallsBackToMetadataSummaryBeforePrompt() {
        let fileURL = URL(fileURLWithPath: "/tmp/project/session-123.jsonl")
        let modifiedAt = Date(timeIntervalSince1970: 1_713_374_400)
        var metadataIndex = ProjectMetadataIndex()
        metadataIndex.merge(
            SessionMetadata(summary: "Metadata Title", source: .sessionsIndex),
            forFilePath: fileURL.path,
            sessionID: "session-123"
        )
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","message":{"role":"user","content":"Prompt title should lose to metadata."}}
        """

        let summary = ClaudeTranscriptParser.summarizeTranscript(
            rawTranscript,
            fileURL: fileURL,
            modifiedAt: modifiedAt,
            projectMetadataIndex: metadataIndex
        )

        #expect(summary?.summary == "Metadata Title")
        #expect(summary?.firstPrompt == "Prompt title should lose to metadata.")
    }

    @Test
    func summarizeTranscriptSkipsMetaPromptAndFallsBackToVisiblePrompt() {
        let summary = ClaudeTranscriptParser.summarizeTranscript(
            """
            {"type":"user","uuid":"meta-user","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","isMeta":true,"message":{"role":"user","content":"Hook output"}}
            {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-123","message":{"role":"user","content":"Real first prompt"}}
            """,
            fileURL: URL(fileURLWithPath: "/tmp/project/session-123.jsonl"),
            modifiedAt: Date(timeIntervalSince1970: 1_713_374_400),
            projectMetadataIndex: ProjectMetadataIndex()
        )

        #expect(summary?.firstPrompt == "Real first prompt")
        #expect(summary?.summary == "Real first prompt")
    }

    // The title is spoken ("From ..."), so an untitled session is named after
    // something the user typed or its project, never after text Claude Code or
    // another agent put in their place.
    @Test
    func untitledSessionsAreNamedAfterWhatTheUserTyped() throws {
        func title(_ prompts: (content: String, origin: String?)..., cwd: String? = "/Users/demo/project") throws -> String? {
            let lines = try prompts.enumerated().map { index, prompt in
                var record: [String: Any] = [
                    "type": "user", "uuid": "u\(index)", "timestamp": "2026-12-31T20:00:0\(index).000Z",
                    "sessionId": "session-123", "message": ["role": "user", "content": prompt.content],
                ]
                record["cwd"] = cwd
                record["origin"] = prompt.origin.map { ["kind": $0] }
                return String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            }
            let reply = #"{"type":"assistant","uuid":"a","timestamp":"2026-12-31T20:01:00.000Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"On it."}]}}"#
            return ClaudeTranscriptParser.summarizeTranscript(
                (lines + [reply]).joined(separator: "\n"),
                fileURL: URL(fileURLWithPath: "/tmp/-Users-demo-project/session-123.jsonl"),
                modifiedAt: Date(timeIntervalSince1970: 1_713_374_400),
                projectMetadataIndex: ProjectMetadataIndex()
            )?.summary
        }
        let command = "<command-message>review</command-message>\n<command-name>/review</command-name>\n<command-args>main</command-args>"
        let brief = "You are one of several reviewers."
        let notice = "<task-notification>\n<task-id>a1</task-id>\n</task-notification>"

        #expect(try title((command, nil)) == "/review main")
        #expect(try title((brief, nil), (notice, "task-notification"), ("Look at the parser", "human")) == "Look at the parser")
        #expect(try title((brief, nil)) == "Session in project")
        #expect(try title((notice, "task-notification")) == "Session in project")
        #expect(try title((brief, nil), cwd: nil) == "Untitled session")
    }

    @Test
    func summarizeTranscriptUsesFilenameProjectWhenCwdIsMissingAndTruncatesPromptFallback() {
        let longPrompt = String(repeating: "A", count: 120)
        let summary = ClaudeTranscriptParser.summarizeTranscript(
            """
            {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","message":{"role":"user","content":"\(longPrompt)"}}
            """,
            fileURL: URL(fileURLWithPath: "/tmp/my-project/session-123.jsonl"),
            modifiedAt: Date(timeIntervalSince1970: 1_713_374_400),
            projectMetadataIndex: ProjectMetadataIndex()
        )

        #expect(summary?.projectPath == "my-project")
        #expect(summary?.summary.count == 88)
        #expect(summary?.summary.hasSuffix("…") == true)
    }

    // Our Claude-CLI speech rewriter runs `claude --print --no-session-
    // persistence`, which still writes a tiny one-line JSONL containing just
    // an `ai-title` record (no user/assistant turns). Those would flood the
    // sidebar with 0-message titled sessions; the summarizer drops them.
    @Test
    func summarizeTranscriptDropsAiTitleOnlyArtifacts() {
        let rawTranscript = """
        {"type":"ai-title","sessionId":"session-123","aiTitle":"Compare ML model performance benchmarks"}
        """

        let summary = ClaudeTranscriptParser.summarizeTranscript(
            rawTranscript,
            fileURL: URL(fileURLWithPath: "/tmp/project/session-123.jsonl"),
            modifiedAt: Date(timeIntervalSince1970: 1_713_374_400),
            projectMetadataIndex: ProjectMetadataIndex()
        )

        #expect(summary == nil)
    }

    // Claude Code appends bookkeeping records that render nothing:
    // `away_summary` recaps (fired while the user is away, so typically
    // minutes after the last real turn) and `turn_duration`. They still
    // advance the file's mtime, so sorting or flagging unread on mtime
    // made an idle session jump to the top of the sidebar wearing an
    // unread dot with nothing new to show. lastActivityAt has to ignore
    // them. Record shape verified against CLI 2.1.220.
    @Test
    func summarizeTranscriptIgnoresBookkeepingRecordsForLastActivity() {
        let lastRealTurn = Date(timeIntervalSince1970: 1_713_373_200)  // 2024-04-17T17:00:00Z
        let fileModifiedAt = Date(timeIntervalSince1970: 1_713_380_000)  // 18:53:20Z, after the recap
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2024-04-17T16:59:00Z","sessionId":"session-123","message":{"role":"user","content":"Ship the hold gate."}}
        {"type":"assistant","uuid":"assistant-1","timestamp":"2024-04-17T17:00:00Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"Done."}]}}
        {"type":"system","subtype":"turn_duration","uuid":"sys-1","timestamp":"2024-04-17T17:00:05Z","sessionId":"session-123","content":"42s"}
        {"type":"system","subtype":"away_summary","uuid":"sys-2","timestamp":"2024-04-17T17:30:00Z","sessionId":"session-123","content":"We built the hold gate. (disable recaps in /config)"}
        """

        let summary = ClaudeTranscriptParser.summarizeTranscript(
            rawTranscript,
            fileURL: URL(fileURLWithPath: "/tmp/project/session-123.jsonl"),
            modifiedAt: fileModifiedAt,
            projectMetadataIndex: ProjectMetadataIndex()
        )

        #expect(summary?.lastActivityAt == lastRealTurn)
        #expect(summary?.activityTimestamp == lastRealTurn)
        // modifiedAt keeps mtime semantics — the summary cache key and
        // the walk's recency window both depend on it.
        #expect(summary?.modifiedAt == fileModifiedAt)
    }

    // The live path builds placeholder summaries for sessions whose
    // JSONL doesn't exist yet (the registry entry lands at process
    // launch, the transcript only at the first prompt). Those parse no
    // messages, so activityTimestamp has to fall back to the file's
    // mtime rather than reading as .distantPast and sinking a
    // just-started session to the bottom of the sidebar.
    @Test
    func activityTimestampFallsBackToModifiedAtWithoutParsedMessages() {
        let modifiedAt = Date(timeIntervalSince1970: 1_713_373_200)
        let summary = SessionSummary(
            id: "session-123",
            summary: "New session",
            firstPrompt: nil,
            modifiedAt: modifiedAt,
            projectPath: "/tmp/project",
            transcriptURL: URL(fileURLWithPath: "/tmp/project/session-123.jsonl")
        )

        #expect(summary.lastActivityAt == nil)
        #expect(summary.activityTimestamp == modifiedAt)
    }

    // A real session that happens to have only one assistant turn (e.g.
    // --print output piped back) should still be summarized — the filter
    // keys on "no turns AND no user prompt," not on turn count alone.
    @Test
    func summarizeTranscriptKeepsSessionsWithOnlyAssistantTurns() {
        let rawTranscript = """
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-123","message":{"role":"assistant","content":[{"type":"text","text":"Rewritten output."}]}}
        """

        let summary = ClaudeTranscriptParser.summarizeTranscript(
            rawTranscript,
            fileURL: URL(fileURLWithPath: "/tmp/project/session-123.jsonl"),
            modifiedAt: Date(timeIntervalSince1970: 1_713_374_400),
            projectMetadataIndex: ProjectMetadataIndex()
        )

        #expect(summary != nil)
    }

    @Test
    func escapeEditDropsTheAbortedPromptAndTheMarker() {
        // Escape-to-edit-and-resend is recorded linearly: the aborted
        // prompt stays in the JSONL, followed by a
        // "[Request interrupted by user]" entry, followed by the
        // edited resend. Only the resend should display.
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-original","timestamp":"2026-06-11T20:08:52Z","sessionId":"s","message":{"role":"user","content":"First draft with a typo."}}
        {"type":"user","uuid":"marker-1","timestamp":"2026-06-11T20:08:58Z","sessionId":"s","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}
        {"type":"user","origin":{"kind":"human"},"uuid":"user-edited","timestamp":"2026-06-11T20:08:59Z","sessionId":"s","message":{"role":"user","content":"First draft, fixed."}}
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-06-11T20:09:05Z","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"Reply to the fixed draft."}]}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.map(\.id) == ["user-edited", "assistant-1"])
    }

    @Test
    func midResponseInterruptionKeepsTheRealTurn() {
        // Escaping while the model is RESPONDING also writes the
        // marker, but the aborted prompt produced real assistant
        // output — that turn happened and must stay. Only the marker
        // itself is hidden.
        let rawTranscript = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-06-11T20:00:00Z","sessionId":"s","message":{"role":"user","content":"Long question."}}
        {"type":"assistant","uuid":"assistant-partial","timestamp":"2026-06-11T20:00:05Z","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"Partial answer before the escape."}]}}
        {"type":"user","uuid":"marker-1","timestamp":"2026-06-11T20:00:08Z","sessionId":"s","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}
        {"type":"user","origin":{"kind":"human"},"uuid":"user-2","timestamp":"2026-06-11T20:00:15Z","sessionId":"s","message":{"role":"user","content":"New direction."}}
        """

        let messages = ClaudeTranscriptParser.parseTranscript(rawTranscript)

        #expect(messages.map(\.id) == ["user-1", "assistant-partial", "user-2"])
    }

    @Test
    func unicodeLineSeparatorsInsideAMessageDoNotDropIt() {
        for separator in ["\u{2028}", "\u{2029}", "\u{85}"] {
            let claude = """
            {"type":"assistant","uuid":"a1","timestamp":"2026-12-31T20:00:00.000Z","sessionId":"s","message":{"role":"assistant","content":[{"type":"text","text":"before\(separator)after"}]}}
            """
            #expect(ClaudeTranscriptParser.parseTranscript(claude).map(\.text) == ["before\(separator)after"])

            let codex = """
            {"timestamp":"2026-12-31T20:00:00.000Z","type":"response_item","payload":{"type":"message","role":"assistant","phase":"final_answer","content":[{"type":"output_text","text":"before\(separator)after"}]}}
            """
            #expect(
                CodexTranscriptParser.parseTranscript(data: Data(codex.utf8), sessionID: "s").map(\.text)
                    == ["before\(separator)after"]
            )
        }
    }

    @Test
    func fillerIsHiddenButErrorsAndQuotesOfItAreNot() {
        func line(_ id: String, model: String, _ text: String) -> String {
            "{\"type\":\"assistant\",\"uuid\":\"\(id)\",\"timestamp\":\"2026-12-31T20:00:00.000Z\",\"sessionId\":\"s\",\"message\":{\"role\":\"assistant\",\"model\":\"\(model)\",\"content\":[{\"type\":\"text\",\"text\":\"\(text)\"}]}}"
        }
        let transcript = [
            line("filler", model: "<synthetic>", "No response requested."),
            line("error", model: "<synthetic>", "API Error: 500"),
            line("model-filler", model: "claude-opus-5-6", "No response requested."),
            line("quote", model: "claude-opus-5-6", "It said: No response requested."),
        ].joined(separator: "\n")
        #expect(ClaudeTranscriptParser.parseTranscript(transcript).map(\.id) == ["error", "quote"])
    }

    @Test
    func systemRemindersAreRemovedFromPromptsButPastedTagsStay() throws {
        func prompt(_ content: Any) throws -> [String] {
            let record: [String: Any] = [
                "type": "user", "origin": ["kind": "human"], "uuid": "u", "timestamp": "2026-12-31T20:00:00.000Z", "sessionId": "s",
                "message": ["role": "user", "content": content],
            ]
            let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            return ClaudeTranscriptParser.parseTranscript(line).map(\.text)
        }
        let reminder = "<system-reminder>\nInjected.\n</system-reminder>"

        #expect(try prompt("\(reminder)\n\(reminder)\nFix the bug") == ["Fix the bug"])
        #expect(try prompt([["type": "text", "text": reminder], ["type": "text", "text": "Fix the bug"]]) == ["Fix the bug"])
        #expect(try prompt([["type": "text", "text": "Fix the bug"], ["type": "text", "text": reminder]]) == ["Fix the bug"])
        // Nothing the user wrote, so no row at all.
        #expect(try prompt(reminder) == [])
        #expect(try prompt("Why do I see \(reminder) here?") == ["Why do I see \(reminder) here?"])
        #expect(try prompt("<system-reminder>never closed") == ["<system-reminder>never closed"])
        #expect(try prompt("  spaced prompt") == ["spaced prompt"])
    }

    // Claude Code writes each content block as its own record; the records of
    // one API message share its ID.
    private func assistantRecord(
        _ uuid: String,
        messageID: String,
        stopReason: String = "tool_use",
        content: String,
        second: Int
    ) -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"s","message":{"id":"\#(messageID)","role":"assistant","stop_reason":"\#(stopReason)","content":[\#(content)]}}"#
    }

    private func textBlock(_ text: String) -> String {
        #"{"type":"text","text":"\#(text)"}"#
    }

    private let questionBlock = #"{"type":"tool_use","id":"t","name":"AskUserQuestion","input":{"questions":[{"question":"Which color?","header":"Color","multiSelect":false,"options":[{"label":"Red","description":"Stands out"},{"label":"Blue","description":""}]},{"question":"Ship today?","header":"Ship","options":[]}]}}"#

    @Test
    func questionsAndTheTextLeadingIntoThemAreForTheUser() {
        let messages = ClaudeTranscriptParser.parseTranscript([
            assistantRecord("narration", messageID: "m1", content: textBlock("Checking the palette."), second: 1),
            assistantRecord("call", messageID: "m1", content: #"{"type":"tool_use","id":"t0","name":"Bash","input":{"command":"ls"}}"#, second: 2),
            assistantRecord("lead-in", messageID: "m2", content: textBlock("Both would work."), second: 3),
            assistantRecord("question", messageID: "m2", content: questionBlock, second: 4),
        ].joined(separator: "\n"))

        #expect(messages.map(\.id) == ["narration", "lead-in", "question"])
        #expect(messages.map(\.isIntermediate) == [true, false, false])
        #expect(messages.last?.text == "Which color?\n1. Red: Stands out\n2. Blue\n\nShip today?")
    }

    @Test
    func malformedQuestionDoesNotHideTheTextBesideIt() {
        let messages = ClaudeTranscriptParser.parseTranscript(assistantRecord(
            "mixed",
            messageID: "m1",
            content: textBlock("Quick one.") + #",{"type":"tool_use","id":"t","name":"AskUserQuestion","input":{"questions":"oops"}}"#,
            second: 1
        ))

        #expect(messages.map(\.text) == ["Quick one."])
    }

    @Test
    func fullAnswersGivenMidTurnAreForTheUser() {
        let limit = ClaudeTranscriptParser.fullAnswerLength
        let messages = ClaudeTranscriptParser.parseTranscript([
            assistantRecord("short", messageID: "m1", content: textBlock(String(repeating: "a", count: limit - 1)), second: 1),
            assistantRecord("full", messageID: "m2", content: textBlock(String(repeating: "a", count: limit)), second: 2),
            assistantRecord("end", messageID: "m3", stopReason: "end_turn", content: textBlock("Done."), second: 3),
        ].joined(separator: "\n"))

        #expect(messages.map(\.isIntermediate) == [true, false, false])
    }

    @Test
    func progressUpdatesAreMidWorkMessagesAndOtherThinkingStaysHidden() {
        func thinking(_ uuid: String, display: String?, _ text: String, messageID: String = "m1", second: Int) -> String {
            let label = display.map { #""thinkingDisplay":"\#($0)","# } ?? ""
            return assistantRecord(uuid, messageID: messageID, content: #"{"type":"thinking","thinking":"\#(text)","signature":"x"}"#, second: second)
                .replacingOccurrences(of: #"{"type":"assistant","#, with: #"{"type":"assistant",\#(label)"#)
        }
        let long = String(repeating: "a", count: ClaudeTranscriptParser.fullAnswerLength)
        let messages = ClaudeTranscriptParser.parseTranscript([
            thinking("update", display: "updates", "Found the cause, fixing it now.", second: 1),
            thinking("empty", display: "updates", "", second: 2),
            thinking("unlabelled", display: nil, "Private.", second: 3),
            thinking("summarized", display: "summarized", "Private.", second: 4),
            thinking("omitted", display: "omitted", "Private.", second: 5),
            thinking("long", display: "updates", long, second: 6),
            thinking("before-question", display: "updates", "Two ways to go.", messageID: "m2", second: 7),
            assistantRecord("question", messageID: "m2", content: questionBlock, second: 8),
        ].joined(separator: "\n"))

        #expect(messages.map(\.id) == ["update", "long", "before-question", "question"])
        #expect(messages.map(\.isIntermediate) == [true, true, true, false])
        #expect(messages.first?.text == "Found the cause, fixing it now.")
    }

    private func queuedPrompt(
        _ uuid: String,
        source: String,
        origin: String?,
        mode: String = "prompt",
        prompt: String,
        second: Int
    ) -> String {
        let label = origin.map { #""origin":{"kind":"\#($0)"},"# } ?? ""
        return #"{"type":"attachment","uuid":"\#(uuid)","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"s","attachment":{"type":"queued_command","commandMode":"\#(mode)",\#(label)"source_uuid":"\#(source)","prompt":\#(prompt)}}"#
    }

    private func typedPrompt(_ uuid: String, _ text: String, second: Int) -> String {
        #"{"type":"user","origin":{"kind":"human"},"uuid":"\#(uuid)","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"s","message":{"role":"user","content":"\#(text)"}}"#
    }

    private func interruptionMarker(_ uuid: String, second: Int) -> String {
        #"{"type":"user","uuid":"\#(uuid)","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"s","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#
    }

    @Test
    func promptsTypedMidTurnAppearOnceAndAutomaticOnesDoNot() {
        let messages = ClaudeTranscriptParser.parseTranscript([
            assistantRecord("working", messageID: "m1", content: textBlock("On it."), second: 1),
            queuedPrompt("q1", source: "typed", origin: "human", prompt: #""Use blue.""#, second: 2),
            queuedPrompt("q2", source: "blocks", origin: "human", prompt: #"[{"type":"text","text":"Like this."},{"type":"image"}]"#, second: 3),
            queuedPrompt("q3", source: "image", origin: "human", prompt: #"[{"type":"image"}]"#, second: 4),
            queuedPrompt("q4", source: "peer", origin: "peer", prompt: #""From another agent.""#, second: 5),
            queuedPrompt("q5", source: "task", origin: "task-notification", mode: "task-notification", prompt: #""Done.""#, second: 6),
            queuedPrompt("q6", source: "unlabelled", origin: nil, prompt: #""Who sent this?""#, second: 7),
            #"{"type":"attachment","uuid":"other","timestamp":"2026-12-31T17:00:08Z","attachment":{"type":"model","origin":"odd","prompt":5}}"#,
            queuedPrompt("q7", source: "typed", origin: "human", prompt: #""Use blue.""#, second: 9),
        ].joined(separator: "\n"))

        #expect(messages.map(\.id) == ["working", "typed", "blocks"])
        #expect(messages.map(\.text) == ["On it.", "Use blue.", "Like this."])
        #expect(messages.map(\.role) == [.assistant, .user, .user])
    }

    @Test
    func interruptingAfterAMidTurnPromptKeepsIt() {
        let marker = #"{"type":"user","uuid":"stop","timestamp":"2026-12-31T17:00:09Z","sessionId":"s","message":{"role":"user","content":"[Request interrupted by user]"}}"#
        let messages = ClaudeTranscriptParser.parseTranscript([
            assistantRecord("working", messageID: "m1", content: textBlock("On it."), second: 1),
            queuedPrompt("q1", source: "typed", origin: "human", prompt: #""Use blue.""#, second: 2),
            marker,
        ].joined(separator: "\n"))

        #expect(messages.map(\.id) == ["working", "typed"])
    }

    // Work that shows no text, here a tool call, still means the prompt was
    // acted on. Thinking alone doesn't: that is the usual state of a prompt
    // the user takes back.
    @Test
    func interruptingToolWorkKeepsThePromptThatStartedIt() {
        func shown(_ work: String...) -> [String] {
            ClaudeTranscriptParser.parseTranscript(
                ([typedPrompt("before", "First.", second: 1), typedPrompt("prompt", "Second.", second: 2)]
                    + work
                    + [interruptionMarker("marker", second: 8), typedPrompt("after", "Third.", second: 9)])
                    .joined(separator: "\n")
            ).map(\.id)
        }
        let toolCall = assistantRecord(
            "call", messageID: "m1", content: #"{"type":"tool_use","id":"t1","name":"Bash","input":{}}"#, second: 4
        )
        let toolResult = #"{"type":"user","uuid":"result","timestamp":"2026-12-31T17:00:05Z","sessionId":"s","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#
        let thinking = assistantRecord(
            "thought", messageID: "m1", content: #"{"type":"thinking","thinking":"Hmm."}"#, second: 3
        )

        #expect(shown(thinking, toolCall, toolResult) == ["before", "prompt", "after"])
        #expect(shown(toolCall) == ["before", "prompt", "after"])
        #expect(shown(thinking) == ["before", "after"])
        #expect(shown() == ["before", "after"])
        // Tool work for an earlier prompt says nothing about a later one.
        #expect(
            shown(toolCall, toolResult, typedPrompt("aborted", "Never mind.", second: 6))
                == ["before", "prompt", "after"]
        )
    }

    @Test
    func recordsRepeatedAtCompactionCountOnce() {
        let original = [
            typedPrompt("aborted", "Draft.", second: 1),
            interruptionMarker("marker", second: 2),
            typedPrompt("sent", "Final.", second: 3),
            assistantRecord("reply", messageID: "m1", content: textBlock("Done."), second: 4),
            queuedPrompt("q1", source: "typed", origin: "human", prompt: #""Use blue.""#, second: 5),
            typedPrompt("waiting", "And then?", second: 6),
        ]
        let messages = ClaudeTranscriptParser.parseTranscript(
            (original + original.dropLast() + [#"{"type":"system","subtype":"compact_boundary","uuid":"compacted"}"#])
                .joined(separator: "\n")
        )

        // Were the repeated marker still acted on, it would take "waiting",
        // the last prompt before the repeats, for an aborted one.
        #expect(messages.map(\.id) == ["sent", "reply", "typed", "waiting"])
    }

    @Test
    func onlyWhatTheUserTypedIsShownAsTheirs() throws {
        func shown(_ content: String, origin: Any?) throws -> [String] {
            var record: [String: Any] = [
                "type": "user", "uuid": "u", "timestamp": "2026-12-31T20:00:00.000Z", "sessionId": "s",
                "message": ["role": "user", "content": content],
            ]
            record["origin"] = origin
            let line = String(decoding: try JSONSerialization.data(withJSONObject: record), as: UTF8.self)
            return ClaudeTranscriptParser.parseTranscript(line).map(\.text)
        }
        let human = ["kind": "human"]
        let notice = "<task-notification>\n<task-id>a1</task-id>\n</task-notification>"

        #expect(try shown("Fix the bug", origin: human) == ["Fix the bug"])
        // Quoting a notice doesn't make it one.
        #expect(try shown(notice, origin: human) == [notice])
        #expect(try shown(notice, origin: ["kind": "task-notification"]) == [])
        #expect(try shown("Background (from the session that started this)", origin: nil) == [])
        #expect(try shown("Unknown label shape", origin: "human") == [])
        #expect(try shown("<local-command-stdout>Done</local-command-stdout>", origin: nil) == [])

        // Typed commands, in both orders Claude Code writes the tags.
        let withArguments = "<command-name>/review</command-name>\n<command-message>review</command-message>\n<command-args>main --fix</command-args>"
        #expect(try shown(withArguments, origin: nil) == ["/review main --fix"])
        let bare = "<command-message>compact</command-message>\n<command-name>/compact</command-name>"
        #expect(try shown(bare, origin: nil) == ["/compact"])
        #expect(try shown(bare, origin: human) == ["/compact"])
    }
}
