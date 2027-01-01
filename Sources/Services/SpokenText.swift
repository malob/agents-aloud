import Foundation

// Turns written text into something a speech engine can read, on the spot and
// without a model. It can't rephrase, only leave out what makes no sound or the
// wrong one: symbols, addresses, and names like `maxRetryCount` that an engine
// spells letter by letter.
enum SpokenText {
    // For a message as its author wrote it: everything there is when no
    // rewriter is on, or when one failed.
    static func fromMarkdown(_ markdown: String) -> String {
        guard let parsed = try? AttributedString(
            markdown: markdown,
            options: .init(interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)
        ) else { return tidied(markdown) }

        var lines: [String] = []
        var table = Table()
        var lastListItem: Int?
        for (intent, range) in parsed.runs[\.presentationIntent] {
            let kinds = intent?.components ?? []
            if let cell = Table.Cell(kinds) {
                lines += table.add(inlineText(parsed[range]), at: cell)
                continue
            }
            lines += table.finish()
            if kinds.contains(where: { $0.kind == .thematicBreak }) { continue }

            if let language = kinds.lazy.compactMap(\.codeLanguage).first {
                lines.append(spokenCode(String(parsed[range].characters), language: language))
                continue
            }
            guard let text = inlineText(parsed[range]).trimmedNonEmpty else { continue }
            let item = kinds.first { if case .listItem = $0.kind { true } else { false } }
            if let item, item.identity != lastListItem, case let .listItem(ordinal) = item.kind,
               kinds.contains(where: { $0.kind == .orderedList }) {
                lines.append("\(ordinal). \(endingWithStop(text))")
            } else {
                lines.append(endingWithStop(text))
            }
            lastListItem = item?.identity
        }
        lines += table.finish()
        return lines.joined(separator: "\n")
    }

    // For text that should be speakable already, such as a rewrite: catches
    // the odd marker or code name that was left in.
    static func tidied(_ text: String) -> String {
        var text = text
        text.replace(#/</?reply>/#, with: "")
        text.replace(#/!?\[([^\]\n]+)\]\([^)\s]+\)/#) { $0.1 }
        text.replace(#/^[ \t]*(?:(?:#{1,6}|>|[-*+])[ \t]+)+/#.anchorsMatchLineEndings(), with: "")
        text.replace(#/^[ \t]*(?:```.*|-{3,}|\*{3,})$/#.anchorsMatchLineEndings(), with: "")
        text.replace(#/\*\*|`/#, with: "")
        text.replace(#/(^|[\s(“"])[*_](\S(?:[^*_\n]*\S)?)[*_](?=$|[\s.,;:!?)”"])/#.anchorsMatchLineEndings()) { "\($0.1)\($0.2)" }
        return spoken(text).trimmed
    }

    // MARK: - Words

    private static func spoken(_ text: String) -> String {
        var text = text
        text.replace(#/https?:\/\/(?:www\.)?([^\/\s)>\]]+?)(?:[\/?#][^\s)>\]]*?)?(?=[.,;:!?]*(?:[\s)>\]]|$))/#) {
            "a link to \($0.1)"
        }
        // Where a file is means nothing by ear; its name does.
        text.replace(#/(^|[\s(“"])(?:~|\.{1,2})?\/(?:[\w.@\-]+\/)+([\w.@\-]*\w)\/?/#.anchorsMatchLineEndings()) { "\($0.1)\($0.2)" }
        text.replace("()", with: "")
        for (symbol, words) in [
            ("<=", "at most"), (">=", "at least"), ("->", "to"), ("=>", "to"), ("==", "equals"), ("!=", "is not"),
            ("<", "less than"), (">", "more than"),
        ] {
            text = text.replacingOccurrences(of: " \(symbol) ", with: " \(words) ")
        }
        // Left in, these make `say` stop in the middle of a sentence.
        text.replace(#/[<>]/#, with: " ")
        text.replace(#/\b[A-Za-z0-9]*(?:_+[A-Za-z0-9]+)+\b/#.wordBoundaryKind(.simple)) { match in
            // Short words in capitals stay that way: they can be API or URL.
            match.0.split(separator: "_").map { $0.count > 3 && $0.allSatisfy { !$0.isLowercase } ? $0.lowercased() : String($0) }
                .joined(separator: " ")
        }
        // Short ones are names people say as one word, like macOS and eBay.
        text.replace(#/\b[A-Za-z0-9]{6,}\b/#.wordBoundaryKind(.simple)) { splitAtCapitals(String($0.0)) }
        return text
    }

    // Names a speech engine knows, and says worse in two pieces.
    private static let wholeNames: Set<String> = [
        "GitHub", "GitLab", "JavaScript", "TypeScript", "CoffeeScript", "PostgreSQL", "YouTube", "LinkedIn", "WhatsApp",
        "TikTok", "PayPal", "PowerPoint", "OneDrive", "MacBook", "iPhone", "iPhones", "iCloud", "AirPods", "HomePod",
        "WordPress", "DeepMind", "OpenAI", "ChatGPT",
    ]

    private static func splitAtCapitals(_ word: String) -> String {
        guard word.contains(#/[a-z0-9][A-Z]/#), !wholeNames.contains(word), !word.hasPrefix("Mc") else { return word }
        let split = word
            .replacing(#/([a-z0-9])([A-Z])/#) { "\($0.1) \($0.2)" }
            .replacing(#/([A-Z])([A-Z][a-z])/#) { "\($0.1) \($0.2)" }
        return word.first?.isLowercase == true ? split.lowercased() : split
    }

    private static func lastPathComponent(_ code: String) -> String {
        code.wholeMatch(of: #/[~.]{0,2}\/?(?:[\w.@-]+\/)+([\w.@-]+)\/?/#).map { String($0.1) } ?? code
    }

    private static func spokenCode(_ code: String, language: String) -> String {
        let lines = code.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        if lines.count == 1, lines[0].count <= 80 { return endingWithStop(tidied(String(lines[0]))) }
        let name = language.isEmpty ? "Code" : "\(language.prefix(1).uppercased())\(language.dropFirst()) code"
        return "\(name), \(lines.count) lines."
    }

    private static func inlineText(_ block: AttributedSubstring) -> String {
        block.runs.map { run in
            let text = String(block[run.range].characters)
            guard run.inlinePresentationIntent?.contains(.code) == true else { return text }
            return lastPathComponent(text)
        }
        .joined()
        .split(whereSeparator: \.isNewline).joined(separator: " ")
        .applying(spoken)
    }

    // Headings and list items have no full stop, and run together without one.
    private static func endingWithStop(_ text: String) -> String {
        guard let last = text.last(where: { !"”\"’')".contains($0) }), last.isLetter || last.isNumber || last == "%" else {
            return text
        }
        return text + "."
    }

    // MARK: - Tables

    // Read row by row, each value with the name of its column.
    private struct Table {
        struct Cell {
            let row: Int?
            let column: Int

            init?(_ kinds: [PresentationIntent.IntentType]) {
                var row: Int??
                var column: Int?
                for kind in kinds {
                    switch kind.kind {
                    case let .tableCell(columnIndex): column = columnIndex
                    case .tableHeaderRow: row = .some(nil)
                    case let .tableRow(rowIndex): row = rowIndex
                    default: break
                    }
                }
                guard let row, let column else { return nil }
                self.row = row
                self.column = column
            }
        }

        private var headers: [Int: String] = [:]
        private var row: Int?
        private var values: [(column: Int, text: String)] = []

        mutating func add(_ text: String, at cell: Cell) -> [String] {
            guard let newRow = cell.row else {
                let previous = finish()
                headers[cell.column] = text
                return previous
            }
            let finished = newRow == row ? [] : finishRow()
            row = newRow
            values.append((cell.column, text))
            return finished
        }

        mutating func finish() -> [String] {
            guard !values.isEmpty else { return [] }
            defer { headers = [:] }
            return finishRow()
        }

        private mutating func finishRow() -> [String] {
            defer { values = []; row = nil }
            guard let first = values.first else { return [] }
            let rest = values.dropFirst().filter { !$0.text.isEmpty }
            // With two columns the name of the second is clear from the first.
            let isPair = headers.count <= 2
            let spoken = rest.map { value in
                isPair ? value.text : [headers[value.column], value.text].compactMap(\.self).joined(separator: " ")
            }
            return [SpokenText.endingWithStop(([first.text].filter { !$0.isEmpty } + spoken).joined(separator: isPair ? ": " : ", "))]
        }
    }
}

private extension PresentationIntent.IntentType {
    var codeLanguage: String? {
        if case let .codeBlock(languageHint) = kind { return languageHint ?? "" }
        return nil
    }
}

private extension String {
    func applying(_ change: (String) -> String) -> String { change(self) }
}
