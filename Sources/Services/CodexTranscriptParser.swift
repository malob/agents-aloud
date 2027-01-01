import Foundation
import OSLog

// Parses Codex CLI rollout JSONL files (`~/.codex/sessions/YYYY/MM/DD/
// rollout-<TIMESTAMP>-<UUID>.jsonl`) into TranscriptMessage / summary
// values the rest of the app already understands.
//
// Per-line schema (from the canonical Rust source in
// codex-rs/protocol/src/protocol.rs at `RolloutLine` / `RolloutItem`):
//
//   { "timestamp": "...", "type": "...", "payload": {...} }
//
// Five `type` values exist (snake_case): `session_meta`, `response_item`,
// `compacted`, `turn_context`, `event_msg`. We care about four:
//
// - `session_meta` (always the first line) — header for the conversation.
//   Fields we use: `id`, `timestamp`, `cwd`, `agent_nickname` /
//   `agent_role` (presence ⇒ this is a sub-agent run; we hide those
//   from the sidebar), `originator`, `source`.
// - `response_item` with `payload.type == "message"` — actual
//   conversation turns. We surface roles `user` and `assistant` and
//   drop `developer` (system-prompt-style instructions).
// - `compacted` — Codex auto-summarizes long histories, replacing
//   them with a synthesized assistant summary. We render as a
//   single assistant message so the user sees what was retained.
// - `event_msg` with an `item_completed` AgentMessage whose `delivery` is
//   set — something Codex sent the user mid-turn, through its
//   `send_message_to_user_async` or `request_user_input_async` tool. This
//   event is the only readable record of it. Ordinary messages also get an
//   `item_completed`, without a `delivery`; those are skipped as duplicates.
//
// Boilerplate filtered at the message level (Codex-injected wrappers
// the user didn't actually write):
//   - User messages whose ONLY content is an `<environment_context>`,
//     `<turn_aborted>`, or `<permissions instructions>` block.
//
// Assistant messages with a non-final `phase` (`commentary`) are kept but
// marked intermediate. The phase is exact: in 369 of 369 finished turns
// checked, `final_answer` was the last message before `task_complete`.
@MainActor
final class CodexTranscriptParser {
    private let logger = Logger(subsystem: "me.malob.agentsaloud", category: "CodexTranscriptParser")

    // What we extract from a session file's metadata + first user
    // message, without doing the full transcript parse. Used by the
    // storage service to populate the sidebar without reading every
    // message.
    struct Summary {
        let sessionID: String
        let cwd: String
        let firstUserPrompt: String?
        let derivedTitle: String
        let isSubagent: Bool
        // True when at least one user/assistant message was decoded
        // — used by storage callers to drop "rollouts that died
        // before any real turn." Cheaper than carrying a raw count
        // for callers that don't need it.
        let hasContent: Bool
    }

    // MARK: - Public API

    nonisolated func parseTranscript(from url: URL) throws -> [TranscriptMessage] {
        let data = try Data(contentsOf: url)
        return Self.parseTranscript(data: data, sessionID: Self.sessionID(from: url))
    }

    nonisolated func summarize(transcriptAt url: URL) throws -> Summary? {
        let data = try Data(contentsOf: url)
        return Self.summarize(data: data, sessionID: Self.sessionID(from: url))
    }

    // MARK: - Implementation

    nonisolated static func parseTranscript(data: Data, sessionID: String) -> [TranscriptMessage] {
        var messages: [TranscriptMessage] = []
        var occurrences: [String: Int] = [:]
        let dateParsers = ISO8601DateParsers()
        forEachLine(in: data) { line in
            guard let dict = decodeJSON(line) else { return }
            if let extracted = extractMessage(
                from: dict,
                sessionID: sessionID,
                occurrences: &occurrences,
                dateParsers: dateParsers
            ) {
                messages.append(extracted)
            }
        }
        return messages
    }

    nonisolated static func summarize(data: Data, sessionID: String) -> Summary? {
        var cwd: String?
        var isSubagent = false
        var firstUserPrompt: String?
        var hasContent = false
        let dateParsers = ISO8601DateParsers()

        forEachLine(in: data) { line in
            guard let dict = decodeJSON(line) else { return }
            guard let type = dict["type"] as? String else { return }
            let payload = dict["payload"] as? [String: Any]

            switch type {
            case "session_meta":
                if let p = payload {
                    cwd = p["cwd"] as? String
                    if (p["agent_nickname"] as? String) != nil ||
                       (p["agent_role"] as? String) != nil {
                        isSubagent = true
                    }
                    // `source` can be an object with a `subagent` key, or
                    // the string "exec" for a `codex exec` run. Those, and runs
                    // started by Claude Code's Codex plugin, aren't
                    // user-driven, so they stay out of the sidebar.
                    if let source = p["source"] as? [String: Any],
                       source["subagent"] != nil {
                        isSubagent = true
                    }
                    if p["source"] as? String == "exec" || p["originator"] as? String == "Claude Code" {
                        isSubagent = true
                    }
                }
            case "response_item":
                var occurrences: [String: Int] = [:]  // summarize never uses the IDs
                if let extracted = extractMessage(
                    from: dict,
                    sessionID: sessionID,
                    occurrences: &occurrences,
                    dateParsers: dateParsers
                ) {
                    hasContent = true
                    if firstUserPrompt == nil, extracted.role == .user {
                        firstUserPrompt = extracted.text
                    }
                }
            case "compacted":
                if let p = payload, let message = p["message"] as? String, !message.isEmpty {
                    hasContent = true
                }
            default:
                break
            }
        }

        guard let cwd else { return nil }
        return Summary(
            sessionID: sessionID,
            cwd: cwd,
            firstUserPrompt: firstUserPrompt,
            derivedTitle: deriveTitle(firstUserPrompt: firstUserPrompt, cwd: cwd),
            isSubagent: isSubagent,
            hasContent: hasContent
        )
    }

    // MARK: - Per-line extraction

    // Returns a TranscriptMessage if the line is a user/assistant
    // text turn worth showing, nil otherwise.
    private nonisolated static func extractMessage(
        from dict: [String: Any],
        sessionID: String,
        occurrences: inout [String: Int],
        dateParsers: ISO8601DateParsers
    ) -> TranscriptMessage? {
        guard let type = dict["type"] as? String else { return nil }
        let timestamp = (dict["timestamp"] as? String).flatMap(dateParsers.date(from:)) ?? Date()

        switch type {
        case "response_item":
            return extractResponseItem(
                payload: dict["payload"] as? [String: Any],
                timestamp: timestamp,
                sessionID: sessionID,
                occurrences: &occurrences
            )
        case "event_msg":
            return extractMessageToUser(
                payload: dict["payload"] as? [String: Any],
                timestamp: timestamp,
                sessionID: sessionID,
                occurrences: &occurrences
            )
        case "compacted":
            return extractCompacted(
                payload: dict["payload"] as? [String: Any],
                timestamp: timestamp,
                sessionID: sessionID,
                occurrences: &occurrences
            )
        default:
            return nil
        }
    }

    // Identity derives from CONTENT (kind + role + timestamp + text),
    // not from position in the parsed window. The storage layer
    // re-parses a sliding ~256 KB tail of the rollout, so a positional
    // index renumbers every existing message whenever file growth moves
    // the window start — and Live Speak's "is this message new?"
    // known-set, the queue's dedup, and per-row UI state all key off
    // these IDs. Positional IDs made old messages look new (re-spoken
    // by Live Speak) and reset row state on every append.
    //
    // Hasher is process-seeded, so IDs are stable within a run but not
    // across launches — fine: every consumer is in-memory state.
    // Identical (kind, role, timestamp, text) duplicates are
    // disambiguated by an occurrence counter scoped to one parse; that
    // counter is positional among exact duplicates, which is the
    // remaining (vanishingly rare: identical text in the same
    // millisecond) identity instability.
    private nonisolated static func stableMessageID(
        sessionID: String,
        kind: String,
        role: TranscriptMessage.Role,
        timestamp: Date,
        text: String,
        occurrences: inout [String: Int]
    ) -> String {
        var hasher = Hasher()
        hasher.combine(kind)
        hasher.combine(role)
        hasher.combine(timestamp)
        hasher.combine(text)
        let key = "\(Int(timestamp.timeIntervalSince1970 * 1000))-\(hasher.finalize())"
        let occurrence = occurrences[key, default: 0]
        occurrences[key] = occurrence + 1
        return occurrence == 0 ? "\(sessionID)-\(key)" : "\(sessionID)-\(key)-\(occurrence)"
    }

    private nonisolated static func extractResponseItem(
        payload: [String: Any]?,
        timestamp: Date,
        sessionID: String,
        occurrences: inout [String: Int]
    ) -> TranscriptMessage? {
        guard let payload, payload["type"] as? String == "message",
              let role = payload["role"] as? String else { return nil }

        // Skip `developer` (system-prompt-style instructions Codex
        // injects pre-conversation).
        let mappedRole: TranscriptMessage.Role
        switch role {
        case "user": mappedRole = .user
        case "assistant": mappedRole = .assistant
        default: return nil
        }

        // Mark assistant messages with non-final phases as intermediate
        // (tool-use / reasoning chatter, not the user-facing reply).
        // We no longer skip them at parse time — the storage layer
        // decides whether to filter them out based on the user's
        // "show only final messages" preference.
        let isIntermediate: Bool
        if mappedRole == .assistant,
           let phase = payload["phase"] as? String,
           phase != "final_answer" {
            isIntermediate = true
        } else {
            isIntermediate = false
        }

        let text = collectText(from: payload["content"])
        guard !text.isEmpty else { return nil }
        // Skip user messages that are wholly Codex-injected boilerplate.
        if mappedRole == .user, isBoilerplate(text) { return nil }

        return TranscriptMessage(
            id: stableMessageID(
                sessionID: sessionID,
                kind: "message",
                role: mappedRole,
                timestamp: timestamp,
                text: text,
                occurrences: &occurrences
            ),
            role: mappedRole,
            text: text,
            timestamp: timestamp,
            sessionID: sessionID,
            isIntermediate: isIntermediate
        )
    }

    // A question's own text already contains what it asks, so the item's
    // separate `questions` list adds nothing.
    private nonisolated static func extractMessageToUser(
        payload: [String: Any]?,
        timestamp: Date,
        sessionID: String,
        occurrences: inout [String: Int]
    ) -> TranscriptMessage? {
        guard let payload, payload["type"] as? String == "item_completed",
              let item = payload["item"] as? [String: Any],
              item["type"] as? String == "AgentMessage",
              item["delivery"] is String,
              let content = item["content"] as? [[String: Any]] else { return nil }

        let text = content
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        return TranscriptMessage(
            id: stableMessageID(
                sessionID: sessionID,
                kind: "toUser",
                role: .assistant,
                timestamp: timestamp,
                text: text,
                occurrences: &occurrences
            ),
            role: .assistant,
            text: text,
            timestamp: timestamp,
            sessionID: sessionID
        )
    }

    private nonisolated static func extractCompacted(
        payload: [String: Any]?,
        timestamp: Date,
        sessionID: String,
        occurrences: inout [String: Int]
    ) -> TranscriptMessage? {
        guard let payload, let message = payload["message"] as? String,
              !message.isEmpty else { return nil }
        return TranscriptMessage(
            id: stableMessageID(
                sessionID: sessionID,
                kind: "compacted",
                role: .assistant,
                timestamp: timestamp,
                text: message,
                occurrences: &occurrences
            ),
            role: .assistant,
            text: message,
            timestamp: timestamp,
            sessionID: sessionID
        )
    }

    // Pull the user-visible text out of a content array. Each item is
    // a dict with a `type` ("input_text" / "output_text" / others) and
    // a `text` field. We concatenate text-bearing items in order.
    private nonisolated static func collectText(from contentValue: Any?) -> String {
        guard let content = contentValue as? [[String: Any]] else {
            // Some older lines have content as a plain String.
            if let plain = contentValue as? String {
                return plain.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return ""
        }
        let texts: [String] = content.compactMap { item in
            guard let type = item["type"] as? String,
                  type == "input_text" || type == "output_text" else { return nil }
            return item["text"] as? String
        }
        return texts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // Heuristic: a user message is boilerplate if its trimmed content
    // is a single XML-style block matching one of the known wrappers
    // Codex injects. Anything that combines a wrapper with real prose
    // still surfaces (the user's prose is what matters).
    private nonisolated static func isBoilerplate(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrappers = [
            "<environment_context>",
            "<turn_aborted>",
            "<permissions instructions>",
        ]
        for w in wrappers {
            if trimmed.hasPrefix(w) {
                // Treat as boilerplate iff the WHOLE message is just
                // that wrapper (no extra user prose appended). We
                // check by finding the closing tag and seeing if any
                // non-whitespace remains after it.
                let closeTag = w.replacingOccurrences(of: "<", with: "</")
                if let closeRange = trimmed.range(of: closeTag) {
                    let tail = trimmed[closeRange.upperBound...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    return tail.isEmpty
                }
                return true  // open without close = malformed; hide
            }
        }
        return false
    }

    // MARK: - Helpers

    nonisolated static func sessionID(from url: URL) -> String {
        // Filename pattern: rollout-<ISO_TIMESTAMP>-<UUID>.jsonl
        let stem = url.deletingPathExtension().lastPathComponent
        // The UUID is the last hyphen-separated 5-section block; look
        // for the suffix that matches "<8>-<4>-<4>-<4>-<12>".
        let parts = stem.split(separator: "-")
        if parts.count >= 5 {
            let last5 = parts.suffix(5).joined(separator: "-")
            return last5
        }
        return stem
    }

    private nonisolated static func decodeJSON(_ line: String) -> [String: Any]? {
        guard let data = line.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    // Minimal-allocation line iterator over UTF-8 JSONL data.
    private nonisolated static func forEachLine(
        in data: Data,
        body: (String) -> Void
    ) {
        guard let text = String(data: data, encoding: .utf8) else { return }
        // "\n" alone: Character.isNewline also matches separators such as
        // U+2028 that JSON allows inside strings.
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty { body(trimmed) }
        }
    }

    private nonisolated static func deriveTitle(firstUserPrompt: String?, cwd: String) -> String {
        if let prompt = firstUserPrompt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prompt.isEmpty {
            // Take the first non-empty line, capped at ~80 chars.
            let firstLine = prompt
                .split(whereSeparator: \.isNewline)
                .first
                .map(String.init) ?? prompt
            return firstLine.count > 80 ? String(firstLine.prefix(80)) + "…" : firstLine
        }
        // Fallback: project name from cwd.
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? "Untitled session" : "Session in \(name)"
    }
}
