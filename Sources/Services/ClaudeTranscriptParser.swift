import Foundation
import OSLog

enum ClaudeTranscriptParser {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "TranscriptParser")

    // NB: JSONDecoder is documented as NOT thread-safe. Each call creates its
    // own instance so this parser is safe to call concurrently. Allocation
    // is microseconds; the parse itself dominates runtime.

    static func parseTranscript(_ rawTranscript: String) -> [TranscriptMessage] {
        PerfLog.time("Parser.parseTranscript") {
            let decoder = JSONDecoder()
            let dateParsers = ISO8601DateParsers()
            var messages: [TranscriptMessage] = []
            var droppedLineCount = 0
            var questionMessageIDs: Set<String> = []
            var messageIDsByUUID: [TranscriptMessage.ID: String] = [:]
            var midTurnPromptIDs: Set<TranscriptMessage.ID> = []
            var recordIDs: Set<String> = []
            var toolCallFollowsLastPrompt = false

            for lineSlice in jsonLines(in: rawTranscript) {
                guard let data = String(lineSlice).data(using: .utf8),
                      let entry = try? decoder.decode(TranscriptLine.self, from: data) else {
                    droppedLineCount += 1
                    continue
                }

                // Compaction sometimes writes earlier records out again,
                // unchanged. Skipped before the marker rule below: a repeated
                // marker would take the newest prompt for an aborted one.
                if let recordID = entry.uuid, !recordIDs.insert(recordID).inserted {
                    continue
                }

                // Escape-to-edit-and-resend is recorded LINEARLY in the
                // JSONL (verified against a live session, 2026-06): the
                // aborted prompt stays in the file, followed by a
                // "[Request interrupted by user]" user entry, followed
                // by the edited resend. The marker is what the real CLI
                // keys on to hide the original. If the message directly
                // before the marker is a user prompt, it's the aborted
                // one — drop it. If an assistant reply or a tool call
                // landed in between, the user interrupted mid-RESPONSE:
                // that was a real turn and everything stays. Tool calls
                // are tracked apart because they never become messages.
                // (The marker itself is never displayed.)
                // A prompt sent mid-turn was already delivered to a turn
                // under way, so it stays too.
                if Self.isInterruptionMarker(entry) {
                    if let last = messages.last, last.role == .user,
                       !toolCallFollowsLastPrompt, !midTurnPromptIDs.contains(last.id) {
                        messages.removeLast()
                    }
                    continue
                }

                if entry.type == "assistant", entry.message?.content.callsTool == true {
                    toolCallFollowsLastPrompt = true
                }

                guard let message = makeTranscriptMessage(from: entry, using: dateParsers) else {
                    droppedLineCount += 1
                    continue
                }
                if message.role == .user {
                    toolCallFollowsLastPrompt = false
                }

                if entry.attachment?.userPrompt != nil,
                   !midTurnPromptIDs.insert(message.id).inserted {
                    continue
                }

                messages.append(message)
                // A progress update stays one even right before a question.
                if let messageID = entry.message?.id, entry.progressUpdate == nil {
                    messageIDsByUUID[message.id] = messageID
                    if entry.message?.content.questionText != nil {
                        questionMessageIDs.insert(messageID)
                    }
                }
            }

            // Each content block is a record of its own, so the explanation
            // before a question is only recognizable once the question itself
            // has been read. The two share the API message's ID.
            if !questionMessageIDs.isEmpty {
                messages = messages.map { message in
                    guard message.isIntermediate,
                          let messageID = messageIDsByUUID[message.id],
                          questionMessageIDs.contains(messageID) else {
                        return message
                    }
                    return message.markedForUser()
                }
            }

            logDroppedLineCount(droppedLineCount, operation: "parse")
            PerfLog.mark("Parser.parseTranscript kept=\(messages.count) dropped=\(droppedLineCount)")

            return messages.sorted { $0.timestamp < $1.timestamp }
        }
    }

    // Returns nil when the file is a dead-artifact session — no user turns,
    // no assistant turns. This primarily catches the tiny
    // one-line JSONLs that `claude --print --no-session-persistence` writes
    // to `~/.claude/projects/-private-var-folders-.../` containing only an
    // `ai-title` record. Our own Claude-CLI speech rewriter produces one
    // per invocation; without this filter the sidebar floods with
    // 0-message "sessions" titled after whatever message was rewritten.
    static func summarizeTranscript(
        _ rawTranscript: String,
        fileURL: URL,
        modifiedAt: Date,
        projectMetadataIndex: ProjectMetadataIndex,
        deepScannedCustomTitle: String? = nil
    ) -> SessionSummary? {
        let decoder = JSONDecoder()
        let dateParsers = ISO8601DateParsers()
        var sessionID = fileURL.deletingPathExtension().lastPathComponent
        var customTitle: String?
        var aiTitle: String?
        var firstPrompt: String?
        var projectPath: String?
        var lastActivityAt: Date?
        var droppedLineCount = 0

        for lineSlice in jsonLines(in: rawTranscript) {
            guard let data = String(lineSlice).data(using: .utf8),
                  let entry = try? decoder.decode(TranscriptLine.self, from: data) else {
                droppedLineCount += 1
                continue
            }

            // Every line, not just until the first hit, because we want
            // the NEWEST visible message rather than merely "is there
            // one." Reusing makeTranscriptMessage keeps a single
            // definition of "visible" — deliberately not a cheaper
            // timestamp-only variant, which would duplicate the isMeta /
            // interruption-marker / empty-text rules and let them drift.
            // The extra cost is bounded: this runs over ~20 head lines
            // plus a 32 KB tail, and only when the mtime cache misses.
            //
            // Max rather than last-seen: the scanned text is head lines
            // followed by a tail chunk, so it is not one contiguous
            // ordered run.
            if let message = makeTranscriptMessage(from: entry, using: dateParsers) {
                lastActivityAt = max(lastActivityAt ?? message.timestamp, message.timestamp)
                // Only what the user typed: this can become the title, which
                // is spoken.
                if firstPrompt == nil, message.role == .user {
                    firstPrompt = message.text
                }
            }

            if let decodedSessionID = normalized(entry.sessionID) {
                sessionID = decodedSessionID
            }

            if projectPath == nil, let cwd = normalized(entry.cwd) {
                projectPath = cwd
            }

            if entry.type == "custom-title",
               let decodedTitle = normalized(entry.customTitle) {
                customTitle = decodedTitle
            }

            // FIRST-wins on purpose, unlike customTitle: later ai-titles
            // in the window are often stale post-rename re-affirmations,
            // so recency means nothing here.
            if aiTitle == nil,
               entry.type == "ai-title",
               let decodedTitle = normalized(entry.aiTitle) {
                aiTitle = decodedTitle
            }
        }

        logDroppedLineCount(droppedLineCount, operation: "summarize")

        // Drop sessions that are purely metadata (ai-title / custom-title
        // without any real turns). See the comment on this function for the
        // motivating case.
        guard lastActivityAt != nil else {
            return nil
        }

        let fallbackProjectPath = fileURL.deletingLastPathComponent().lastPathComponent
        let sessionMetadata = projectMetadataIndex.metadata(
            forFilePath: fileURL.path,
            sessionID: sessionID
        )
        // The deep scan (whole-file, see TranscriptCustomTitleScanner)
        // outranks the window-parsed custom-title: since CLI 2.1.222
        // the AUTO title is written as custom-title records re-affirmed
        // every turn, so the last record in the tail window is usually
        // the stale auto title, not the user's rename — only the
        // scanner's whole-file first-occurrence ordering resolves user
        // intent. (This window's text is head + tail, not contiguous,
        // so no ordering rule is sound here.) The window accumulator
        // survives as the fallback for callers with no scan result,
        // and either custom-title form still beats ai-title.
        let resolvedSummary =
            normalized(deepScannedCustomTitle)
            ?? normalized(customTitle)
            ?? normalized(aiTitle)
            ?? normalized(sessionMetadata?.summary)
            ?? summarizedPrompt(firstPrompt)
            ?? untitledName(projectPath: projectPath)

        return SessionSummary(
            id: sessionID,
            summary: resolvedSummary,
            firstPrompt: firstPrompt,
            modifiedAt: modifiedAt,
            lastActivityAt: lastActivityAt,
            projectPath: projectPath ?? fallbackProjectPath,
            transcriptURL: fileURL
        )
    }

    // True if any line parses into a user/assistant message the
    // transcript view would render. The storage layer uses this to
    // decide whether its summarize tail window reached real content —
    // a single multi-MB tool-result line can fill any fixed window
    // with bytes that render nothing. Short-circuits on the first hit,
    // and reuses makeTranscriptMessage so "visible" has exactly one
    // definition.
    static func containsVisibleMessage(_ rawTranscript: String) -> Bool {
        let decoder = JSONDecoder()
        let dateParsers = ISO8601DateParsers()
        for lineSlice in jsonLines(in: rawTranscript) {
            guard let data = String(lineSlice).data(using: .utf8),
                  let entry = try? decoder.decode(TranscriptLine.self, from: data) else {
                continue
            }
            if makeTranscriptMessage(from: entry, using: dateParsers) != nil {
                return true
            }
        }
        return false
    }

    // How much of `data` (complete lines) can be parsed for good. Text that
    // precedes a tool call is written just before the call's own record, and
    // parseTranscript needs both to tell whether the text leads into a
    // question. When a read lands between them, the text is left for the next.
    static func settledByteCount(of data: Data) -> Int {
        let decoder = JSONDecoder()
        var end = data.endIndex
        while end > data.startIndex {
            let lineEnd = data[..<end].last == 0x0A ? data.index(before: end) : end
            let lineStart = data[..<lineEnd].lastIndex(of: 0x0A).map(data.index(after:)) ?? data.startIndex
            guard let entry = try? decoder.decode(TranscriptLine.self, from: Data(data[lineStart..<lineEnd])),
                  entry.type == "assistant",
                  let envelope = entry.message,
                  envelope.stopReason == "tool_use",
                  !envelope.content.callsTool else {
                break
            }
            end = lineStart
        }
        return data.distance(from: data.startIndex, to: end)
    }

    // Splits on "\n" alone. Character.isNewline also matches U+2028, U+2029
    // and U+0085, which JSON allows unescaped inside strings, so using it cut
    // such a record in two and dropped the message.
    private static func jsonLines(in rawTranscript: String) -> [Substring] {
        rawTranscript.split(separator: "\n")
    }

    // Filler written when a turn needs a reply but there is nothing to say,
    // by Claude Code under a synthetic model or by the model itself. It is
    // neither shown nor spoken. Other synthetic messages (API errors, usage
    // limits) tell the user why a session stopped and stay visible.
    private static let filler = "No response requested."

    // Text written on the way to a tool call is usually narration ("now I'll
    // check this file"), but sometimes it is a full answer that the agent
    // follows with more work. Nothing in the transcript tells them apart, so
    // length decides. In a labelled sample of real messages, most at or above
    // this many characters (about 75 words) mattered to the user and few were
    // narration; shorter ones that mattered were nearly always repeated in the
    // turn's last message.
    static let fullAnswerLength = 450

    // A typed slash command as the user wrote it: "/review main". These rarely
    // carry an origin label but have a shape of their own: a name, a message that
    // repeats it, and optional arguments, each in a tag.
    private static func slashCommand(in content: String) -> String? {
        guard content.hasPrefix("<command-name>") || content.hasPrefix("<command-message>"),
              let name = value(ofTag: "command-name", in: content) else {
            return nil
        }
        let arguments = value(ofTag: "command-args", in: content)
        return ([name] + [arguments].compactMap(\.self)).joined(separator: " ")
    }

    private static func value(ofTag tag: String, in content: String) -> String? {
        guard let start = content.range(of: "<\(tag)>"),
              let end = content.range(of: "</\(tag)>", range: start.upperBound..<content.endIndex) else {
            return nil
        }
        return String(content[start.upperBound..<end.lowerBound]).trimmedNonEmpty
    }

    private static func makeTranscriptMessage(
        from entry: TranscriptLine,
        using dateParsers: ISO8601DateParsers
    ) -> TranscriptMessage? {
        guard let timestampValue = entry.timestamp,
              let timestamp = dateParsers.date(from: timestampValue),
              let uuid = entry.uuid else {
            return nil
        }

        guard entry.isMeta != true else {
            return nil
        }

        if let prompt = entry.attachment?.userPrompt {
            guard let text = prompt.plainUserText?.trimmedNonEmpty else { return nil }
            return TranscriptMessage(
                // The same prompt is sometimes recorded again further on.
                id: entry.attachment?.sourceID ?? uuid,
                role: .user,
                text: text,
                timestamp: timestamp,
                sessionID: entry.sessionID ?? ""
            )
        }

        guard let envelope = entry.message else {
            return nil
        }

        switch (entry.type, envelope.role) {
        case ("user", "user"):
            guard let content = envelope.content.plainUserText?.trimmedNonEmpty,
                  let text = slashCommand(in: content) ?? (entry.origin?.isUser == true ? content : nil) else {
                return nil
            }

            return TranscriptMessage(
                id: uuid,
                role: .user,
                text: text,
                timestamp: timestamp,
                sessionID: entry.sessionID ?? ""
            )

        case ("assistant", "assistant"):
            let question = envelope.content.questionText
            let joinedText = (envelope.content.assistantTextSegments + [question].compactMap(\.self))
                .map(\.trimmed)
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")

            let progressUpdate = entry.progressUpdate
            guard let text = progressUpdate ?? joinedText.trimmedNonEmpty, text != filler else {
                return nil
            }

            return TranscriptMessage(
                id: uuid,
                role: .assistant,
                text: text,
                timestamp: timestamp,
                sessionID: entry.sessionID ?? "",
                isIntermediate: progressUpdate != nil
                    || envelope.stopReason == "tool_use"
                    && question == nil
                    && text.count < fullAnswerLength
            )

        default:
            return nil
        }
    }

    // The marker Claude Code appends when the user escapes a turn —
    // either to edit-and-resend (no assistant output yet) or to stop a
    // response in flight. Matched as a prefix so the "...for tool use"
    // variant is covered too. Both content shapes are checked because
    // the marker has appeared as a plain string and as a single text
    // item across CLI versions.
    static let interruptionMarkerPrefix = "[Request interrupted by user"

    private static func isInterruptionMarker(_ entry: TranscriptLine) -> Bool {
        guard entry.type == "user",
              entry.message?.role == "user",
              let text = entry.message?.content.plainText else {
            return false
        }
        return text.hasPrefix(interruptionMarkerPrefix)
    }

    private static func normalized(_ value: String?) -> String? {
        let trimmedValue = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmedValue.isEmpty ? nil : trimmedValue
    }

    private static func summarizedPrompt(_ prompt: String?) -> String? {
        guard let prompt = normalized(prompt?.replacingOccurrences(of: "\n", with: " ")) else { return nil }
        let maxLength = 88
        return prompt.count > maxLength ? String(prompt.prefix(maxLength - 1)) + "…" : prompt
    }

    private static func untitledName(projectPath: String?) -> String {
        guard let projectPath else { return "Untitled session" }
        return "Session in \(URL(fileURLWithPath: projectPath).lastPathComponent)"
    }

    private static func logDroppedLineCount(_ droppedLineCount: Int, operation: String) {
        guard droppedLineCount > 0 else {
            return
        }

        logger.debug("Dropped \(droppedLineCount, privacy: .public) JSONL lines while \(operation, privacy: .public) transcript content")
    }
}

struct ProjectMetadataIndex {
    private(set) var byFilePath: [String: SessionMetadata] = [:]
    private(set) var bySessionID: [String: SessionMetadata] = [:]

    mutating func merge(_ metadata: SessionMetadata, forFilePath filePath: String?, sessionID: String?) {
        guard metadata.summary != nil else {
            return
        }

        if let filePath {
            Self.merge(metadata, into: &byFilePath, key: filePath)
        }

        if let sessionID {
            Self.merge(metadata, into: &bySessionID, key: sessionID)
        }
    }

    func metadata(forFilePath filePath: String, sessionID: String) -> SessionMetadata? {
        byFilePath[filePath] ?? bySessionID[sessionID]
    }

    private static func merge(
        _ metadata: SessionMetadata,
        into storage: inout [String: SessionMetadata],
        key: String
    ) {
        if let existing = storage[key],
           existing.source == .sessionCache,
           metadata.source == .sessionsIndex {
            return
        }

        storage[key] = metadata
    }
}

struct SessionMetadata {
    enum Source {
        case sessionsIndex
        case sessionCache
    }

    let summary: String?
    let source: Source
}

private struct TranscriptLine: Decodable {
    let type: String?
    let uuid: String?
    let timestamp: String?
    let sessionID: String?
    let cwd: String?
    let aiTitle: String?
    let customTitle: String?
    let isMeta: Bool?
    let origin: TranscriptOrigin?
    let thinkingDisplay: String?
    let attachment: TranscriptAttachment?
    let message: TranscriptEnvelope?

    // A sentence or two for the user about work in progress, which Claude Code
    // saves as a thinking block instead of text. The label on the record is
    // what sets it apart: thinking without it, or labelled `summarized` or
    // `omitted`, is the model's own reasoning and is never shown.
    var progressUpdate: String? {
        guard thinkingDisplay == "updates" else { return nil }
        return message?.content.thinkingOnlyText
    }

    enum CodingKeys: String, CodingKey {
        case type
        case uuid
        case timestamp
        case sessionID = "sessionId"
        case cwd
        case aiTitle
        case customTitle
        case isMeta
        case origin
        case thinkingDisplay
        case attachment
        case message
    }
}

// Who a prompt came from. Claude Code hands background-task notices, messages
// from other sessions and the like to Claude as user records, so the role
// alone doesn't mean the user wrote it. What they type is labelled `human`;
// anything else, or no label, is automatic. (Typed slash commands are the one
// unlabelled exception. Checked on 12,409 records: labels are complete from
// July 2026 on.)
private struct TranscriptOrigin: Decodable {
    let kind: String?

    var isUser: Bool { kind == "human" }

    enum CodingKeys: String, CodingKey {
        case kind
    }

    // Never throws: an unexpected shape must not drop the whole record.
    init(from decoder: Decoder) {
        kind = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
    }
}

// Something delivered to Claude in the middle of a turn. Of the many kinds,
// only prompts the user typed while Claude was working matter here; they are
// stored this way instead of as user records.
private struct TranscriptAttachment: Decodable {
    // Set only when Claude Code labels the prompt as the user's own. Task
    // notifications and messages from other agents arrive the same way, under
    // other labels or none.
    let userPrompt: TranscriptContent?
    let sourceID: String?

    enum CodingKeys: String, CodingKey {
        case type
        case origin
        case prompt
        case sourceID = "source_uuid"
    }

    // Never throws: attachments come in dozens of shapes, and failing on one
    // would drop the whole record.
    init(from decoder: Decoder) {
        let container = try? decoder.container(keyedBy: CodingKeys.self)
        let isUserPrompt = (try? container?.decode(String.self, forKey: .type)) == "queued_command"
            && (try? container?.decode(TranscriptOrigin.self, forKey: .origin))?.isUser == true
        userPrompt = isUserPrompt ? try? container?.decode(TranscriptContent.self, forKey: .prompt) : nil
        sourceID = isUserPrompt ? try? container?.decode(String.self, forKey: .sourceID) : nil
    }
}

private struct TranscriptEnvelope: Decodable {
    // The API message's ID, shared by the records its content blocks are
    // split into.
    let id: String?
    let role: String?
    let content: TranscriptContent
    // Anthropic API stop reason; `tool_use` means the model stopped to call
    // a tool and will carry on. Other values (`end_turn`, `stop_sequence`,
    // `max_tokens`, nil) all mean the turn is over.
    let stopReason: String?

    enum CodingKeys: String, CodingKey {
        case id
        case role
        case content
        case stopReason = "stop_reason"
    }
}

private enum TranscriptContent: Decodable {
    case string(String)
    case items([TranscriptContentItem])
    case unsupported

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
            return
        }

        if let itemValue = try? container.decode([TranscriptContentItem].self) {
            self = .items(itemValue)
            return
        }

        self = .unsupported
    }

    var plainText: String? {
        switch self {
        case let .string(value):
            return value
        case let .items(items):
            let text = items
                .compactMap(\.text)
                .joined(separator: "\n\n")
                .trimmed
            return text.isEmpty ? nil : text
        case .unsupported:
            return nil
        }
    }

    // What the user typed. Claude Code puts `<system-reminder>` blocks in the
    // same record, ahead of the prompt or as content blocks of their own;
    // those are dropped. Tags further into the text stay, since the user may
    // have pasted them.
    var plainUserText: String? {
        switch self {
        case let .string(value):
            return Self.droppingLeadingReminders(value)
        case let .items(items):
            // Image-bearing user prompts arrive as a content array
            // (text block(s) + image block(s)) instead of a bare
            // string. Join the text blocks so the message still renders.
            // A tool_result envelope is also array content but carries
            // no text block, so it correctly yields nil and stays hidden
            // (as do image-only blocks).
            let text = items
                .filter { $0.type == "text" }
                .compactMap(\.text)
                .map(Self.droppingLeadingReminders)
                .filter { !$0.isEmpty }
                .joined(separator: "\n\n")
                .trimmed
            return text.isEmpty ? nil : text
        case .unsupported:
            return nil
        }
    }

    private static func droppingLeadingReminders(_ text: String) -> String {
        var rest = text[...]
        while let start = rest.firstIndex(where: { !$0.isWhitespace }),
              rest[start...].hasPrefix("<system-reminder>"),
              let end = rest.range(of: "</system-reminder>") {
            rest = rest[end.upperBound...]
        }
        return rest.startIndex == text.startIndex ? text : String(rest).trimmed
    }

    var assistantTextSegments: [String] {
        switch self {
        case let .items(items):
            return items.compactMap { item in
                guard item.type == "text" else {
                    return nil
                }

                return item.text
            }
        case .string, .unsupported:
            return []
        }
    }

    // Nil when the record holds anything besides thinking.
    var thinkingOnlyText: String? {
        guard case let .items(items) = self, items.allSatisfy({ $0.type == "thinking" }) else { return nil }
        return items.compactMap(\.thinking).joined(separator: "\n\n").trimmedNonEmpty
    }

    var callsTool: Bool {
        guard case let .items(items) = self else { return false }
        return items.contains { $0.type == "tool_use" }
    }

    // What an AskUserQuestion call puts to the user, as readable text.
    var questionText: String? {
        guard case let .items(items) = self else { return nil }
        let questions = items.compactMap(\.questionInput).flatMap(\.questions)
        return questions
            .map { question in
                let options = (question.options ?? []).enumerated().map { index, option in
                    let description = option.description?.trimmedNonEmpty.map { ": \($0)" } ?? ""
                    return "\(index + 1). \(option.label)\(description)"
                }
                return ([question.question] + options).joined(separator: "\n")
            }
            .joined(separator: "\n\n")
            .trimmedNonEmpty
    }
}

private struct TranscriptContentItem: Decodable {
    let type: String?
    let text: String?
    let thinking: String?
    let questionInput: QuestionInput?

    enum CodingKeys: String, CodingKey {
        case type
        case text
        case thinking
        case name
        case input
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decodeIfPresent(String.self, forKey: .type)
        text = try container.decodeIfPresent(String.self, forKey: .text)
        thinking = try? container.decodeIfPresent(String.self, forKey: .thinking)
        // Other tools' inputs have shapes of their own, and a malformed call
        // must not take the rest of the message with it.
        let isQuestion = type == "tool_use"
            && (try? container.decode(String.self, forKey: .name)) == "AskUserQuestion"
        questionInput = isQuestion ? try? container.decode(QuestionInput.self, forKey: .input) : nil
    }

    struct QuestionInput: Decodable {
        let questions: [Question]
    }

    struct Question: Decodable {
        let question: String
        let options: [Option]?
    }

    struct Option: Decodable {
        let label: String
        let description: String?
    }
}
