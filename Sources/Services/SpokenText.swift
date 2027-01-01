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
        var numberedItems: Set<Int> = []
        for (intent, range) in parsed.runs[\.presentationIntent] {
            // Innermost first.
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
            if let index = kinds.firstIndex(where: \.isListItem), case let .listItem(ordinal) = kinds[index].kind,
               kinds.dropFirst(index + 1).first?.kind == .orderedList,
               numberedItems.insert(kinds[index].identity).inserted {
                lines.append("\(ordinal). \(endingWithStop(text))")
            } else {
                lines.append(endingWithStop(text))
            }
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
        text = spoken(text)
        text.replace(#/\*\*|`/#, with: "")
        text.replace(#/(^|[\s(“"])[*_](\S(?:[^*_\n]*\S)?)[*_](?=$|[\s.,;:!?)”"])/#.anchorsMatchLineEndings()) { "\($0.1)\($0.2)" }
        return text.trimmed
    }

    // MARK: - Words

    private static func spoken(_ text: String) -> String {
        var text = text
        // An address is plain ASCII, so other characters end it.
        text.replace(#/https?:\/\/(?:www\.)?([A-Za-z0-9.\-]+)(?::\d+)?(?:[\/?#][A-Za-z0-9\-._~:\/?#@!$&'*+,;=%]*)?/#) { match in
            let sentenceEnd = match.0.reversed().prefix { ".,;:!?'*".contains($0) }.reversed()
            return "a link to " + match.1.trimmingCharacters(in: CharacterSet(charactersIn: ".-")) + String(sentenceEnd)
        }
        text.replace(#/(^|[\s(“"`])((?:~|\.{1,2})?\/?(?:[\w.@\-]+\/)+[\w.@\-]*\w)\/?/#.anchorsMatchLineEndings()) {
            "\($0.1)\(fileName(String($0.2)))"
        }
        text.replace("()", with: "")
        text = withSymbolsAsWords(text)
        text.replace(#/\b[A-Za-z0-9]*(?:_+[A-Za-z0-9]+)+\b/#.wordBoundaryKind(.simple)) { match in
            // Short words in capitals stay that way: they can be API or URL.
            match.0.split(separator: "_").map { $0.count > 3 && $0.allSatisfy { !$0.isLowercase } ? $0.lowercased() : String($0) }
                .joined(separator: " ")
        }
        // Short ones are names people say as one word, like macOS and eBay.
        text.replace(#/\b[A-Za-z0-9]{6,}\b/#.wordBoundaryKind(.simple)) { splitAtCapitals(String($0.0)) }
        text.replace(#/(\S)[ \t]{2,}(?=\S)/#) { "\($0.1) " }
        return text
    }

    private static func withSymbolsAsWords(_ text: String) -> String {
        var text = text
        text.replace(#/<br ?\/?>/#, with: " ")
        text.replace(#/<\/?(?:details|summary|p|div|span|sub|sup|kbd|b|i|u|em|strong|img|a|hr|code|pre|ul|ol|li|table|thead|tbody|tr|td|th|h[1-6])(?: [^<>\n]*)?\/?>/#, with: "")
        text.replace(#/(\d)\*\*(\d)/#) { "\($0.1) to the power of \($0.2)" }
        text.replace(#/(\S)? *(?:->|=>|→) *(?=\S)/#) { "\($0.1 ?? "") to " }
        for (symbol, words) in [
            (#/(^|\S) *(?:<=|≤) *(?=\S)/#, "at most"), (#/(^|\S) *(?:>=|≥) *(?=\S)/#, "at least"),
            (#/(^|\S) *< *(?=[\d$€£.\-])/#, "less than"), (#/(^|\S) *> *(?=[\d$€£.\-])/#, "more than"),
            (#/(\S) < (?=\S)/#, "less than"), (#/(\S) > (?=\S)/#, "more than"),
            (#/(\S) == (?=\S)/#, "equals"), (#/(\S) != (?=\S)/#, "is not"),
        ] as [(Regex<(Substring, Substring)>, String)] {
            text.replace(symbol) { match in
                let isFirst = match.1.isEmpty || "(“\"".contains(match.1)
                return "\(match.1)\(isFirst ? "" : " ")\(words) "
            }
        }
        // Left in, these make `say` stop in the middle of a sentence.
        text.replace(#/[<>]/#, with: " ")
        return text
    }

    // Names a speech engine knows, and says worse in two pieces.
    private static let wholeNames: Set<String> = [
        "GitHub", "GitLab", "JavaScript", "TypeScript", "CoffeeScript", "PostgreSQL", "YouTube", "LinkedIn", "WhatsApp",
        "TikTok", "PayPal", "PowerPoint", "OneDrive", "MacBook", "iPhone", "iPhones", "iCloud", "iPadOS", "watchOS",
        "visionOS", "iMessage", "iTunes", "FaceTime", "AirPods", "HomePod", "WordPress", "DeepMind", "OpenAI", "ChatGPT",
    ]

    private static func splitAtCapitals(_ word: String) -> String {
        guard word.contains(#/[a-z0-9][A-Z]/#), !wholeNames.contains(word), !word.hasPrefix("Mc") else { return word }
        let split = word
            .replacing(#/([a-z0-9])([A-Z])/#) { "\($0.1) \($0.2)" }
            .replacing(#/([A-Z])([A-Z][a-z])/#) { "\($0.1) \($0.2)" }
        return word.first?.isLowercase == true ? split.lowercased() : split
    }

    private static let rootFolders: Set<String> = [
        "Users", "home", "tmp", "var", "etc", "usr", "opt", "private", "Library", "Applications", "System", "Volumes",
        "nix", "bin", "dev", "mnt", "root", "srv",
    ]

    // Where a file is means nothing by ear; its name does. Anything else with a
    // slash in it stays whole: 12/15, origin/main, application/json, /api/users.
    private static func fileName(_ path: String) -> String {
        let pieces = path.split(separator: "/")
        guard let last = pieces.last, pieces.count > 1 || path.hasPrefix("/") else { return path }
        let isFile = last.contains(#/\.[A-Za-z]\w{0,9}$/#)
        let isInKnownPlace = path.hasPrefix("~") || path.hasPrefix(".") || (path.hasPrefix("/") && rootFolders.contains(String(pieces[0])))
        return isFile || isInKnownPlace ? String(last) : path
    }

    // MARK: - Blocks

    private static func spokenCode(_ code: String, language: String) -> String {
        let language = language.lowercased()
        let lines = code.split(separator: "\n").filter { !$0.allSatisfy(\.isWhitespace) }
        if lines.count == 1, lines[0].count <= 80 { return endingWithStop(tidied(String(lines[0]))) }
        let isMarkdown = ["markdown", "md"].contains(language)
        let isText = ["", "text", "txt", "plain", "plaintext"].contains(language)
        // Drafts, commit messages and prompts are put in a block to be copied.
        if isMarkdown || (isText && looksLikeProse(code)) { return fromMarkdown(code) }
        let name = isText ? "Code" : "\(language.prefix(1).uppercased())\(language.dropFirst()) code"
        return "\(name), \(lines.count) lines."
    }

    private static func looksLikeProse(_ text: String) -> Bool {
        let odd = text.count { !$0.isLetter && !$0.isNumber && !$0.isWhitespace && !".,;:!?'’‘“”\"()-–—…".contains($0) }
        let words = text.split(whereSeparator: \.isWhitespace).count
        let lines = text.split(separator: "\n").count
        return odd * 50 <= text.count && words >= lines * 2
    }

    private static func inlineText(_ block: AttributedSubstring) -> String {
        String(block.characters)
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
            let columnCount: Int

            init?(_ kinds: [PresentationIntent.IntentType]) {
                var row: Int??
                var column: Int?
                var columnCount = 0
                for kind in kinds {
                    switch kind.kind {
                    case let .tableCell(columnIndex): column = columnIndex
                    case .tableHeaderRow: row = .some(nil)
                    case let .tableRow(rowIndex): row = rowIndex
                    case let .table(columns): columnCount = columns.count
                    default: break
                    }
                }
                guard let row, let column else { return nil }
                self.row = row
                self.column = column
                self.columnCount = columnCount
            }
        }

        private var headers: [Int: String] = [:]
        private var columnCount = 0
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
            columnCount = cell.columnCount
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
            let isPair = columnCount <= 2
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

    var isListItem: Bool {
        if case .listItem = kind { return true }
        return false
    }
}

private extension String {
    func applying(_ change: (String) -> String) -> String { change(self) }
}
