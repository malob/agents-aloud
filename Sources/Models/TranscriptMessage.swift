import Foundation

struct TranscriptMessage: Identifiable, Hashable {
    enum Role: String, Hashable {
        case user
        case assistant
    }

    enum Content: Hashable {
        case plainText(String)
        case markdown(String)

        static func detect(from text: String) -> Self {
            if text.contains("`") ||
                text.contains("](") ||
                text.contains("![") ||
                text.contains("**") ||
                text.contains("__") ||
                text.contains("~~") {
                return .markdown(text)
            }

            for line in text.split(whereSeparator: \.isNewline) {
                let trimmedLine = line.trimmingCharacters(in: .whitespaces)
                if trimmedLine.isEmpty {
                    continue
                }

                if trimmedLine.hasPrefix("#") ||
                    trimmedLine.hasPrefix(">") ||
                    trimmedLine.hasPrefix("- ") ||
                    trimmedLine.hasPrefix("* ") ||
                    trimmedLine.hasPrefix("+ ") ||
                    trimmedLine == "---" ||
                    trimmedLine == "***" ||
                    trimmedLine.contains("| ---") ||
                    trimmedLine.contains(" | ") ||
                    orderedListPrefix(in: trimmedLine) {
                    return .markdown(text)
                }
            }

            return .plainText(text)
        }

        var text: String {
            switch self {
            case let .plainText(text), let .markdown(text):
                return text
            }
        }

        private static func orderedListPrefix(in line: String) -> Bool {
            var digits = 0

            for character in line {
                if character.isNumber {
                    digits += 1
                    continue
                }

                return digits > 0 && character == "." && line.dropFirst(digits + 1).first == " "
            }

            return false
        }
    }

    let id: String
    let role: Role
    let content: Content
    let timestamp: Date
    let sessionID: String
    // True for assistant messages that narrate work in progress rather than
    // tell the user something: each parser decides, from what its source
    // records (see ClaudeTranscriptParser and CodexTranscriptParser). The
    // storage layer optionally drops them before applying the display cap.
    // Always false for user messages.
    let isIntermediate: Bool

    init(
        id: String,
        role: Role,
        text: String,
        timestamp: Date,
        sessionID: String,
        isIntermediate: Bool = false
    ) {
        self.id = id
        self.role = role
        self.content = Content.detect(from: text)
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.isIntermediate = isIntermediate
    }

    func markedForUser() -> TranscriptMessage {
        TranscriptMessage(id: id, role: role, text: text, timestamp: timestamp, sessionID: sessionID)
    }

    var text: String {
        content.text
    }

    var isAssistant: Bool {
        role == .assistant
    }
}
