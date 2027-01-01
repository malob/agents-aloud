import Foundation
import OSLog

// Makes a whole message speakable, whatever its length, using a rewriter for
// the wording if there is one.
//
// - **Long messages go in parts, several at once.** A model writes the message
//   out again, so its time grows with the length: 14,000 characters took Claude
//   Sonnet 28 s in one piece and 11 s in six (2027-01-01).
// - **Every part is checked.** Models occasionally drop a section or run on
//   into text that isn't in the message, and the listener can't tell. A part
//   whose length doesn't add up is not used. That isn't reported as a failure:
//   the rewriter works, and there is nothing for the user to do.
// - **What can't be rewritten is tidied instead**, so a failure costs polish and
//   nothing else.
struct MessageRewriter: SpeechTextProcessor {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "MessageRewriter")
    private static let partsAtOnce = 4

    // nil: only tidy.
    let rewriter: (any SpeechTextProcessor)?

    func process(text: String) async -> String {
        await rewrite(text: text).text
    }

    func rewrite(text: String) async -> SpeechRewrite {
        guard let rewriter, text.trimmedNonEmpty != nil else {
            return SpeechRewrite(text: Self.tidied(text))
        }
        let parts = Self.parts(of: text)
        var rewrites = [SpeechRewrite?](repeating: nil, count: parts.count)
        await withTaskGroup(of: (Int, SpeechRewrite).self) { group in
            var waiting = parts.enumerated().makeIterator()
            func startNext() {
                guard let (index, part) = waiting.next() else { return }
                group.addTask { (index, await Self.rewrite(part, with: rewriter)) }
            }
            for _ in 0..<Self.partsAtOnce { startNext() }
            for await (index, rewrite) in group {
                rewrites[index] = rewrite
                startNext()
            }
        }
        let finished = rewrites.compactMap(\.self)
        return SpeechRewrite(
            text: finished.map(\.text).joined(separator: "\n\n"),
            failure: finished.lazy.compactMap(\.failure).first
        )
    }

    private static func rewrite(_ part: String, with rewriter: any SpeechTextProcessor) async -> SpeechRewrite {
        let rewrite = await rewriter.rewrite(text: SpeechRewriterInstructions.markedOff(part))
        if let failure = rewrite.failure {
            return SpeechRewrite(text: tidied(part), failure: failure)
        }
        let spoken = SpokenText.tidied(rewrite.text)
        guard isPlausible(spoken, for: part) else {
            logger.error("Rewrite not used: \(part.count, privacy: .public) characters became \(spoken.count, privacy: .public)")
            return SpeechRewrite(text: tidied(part))
        }
        return SpeechRewrite(text: spoken)
    }

    // A message that is all symbols has nothing left to say, which would look
    // like a voice that failed.
    private static func tidied(_ text: String) -> String {
        SpokenText.fromMarkdown(text).trimmedNonEmpty ?? text
    }

    // Over 791 good rewrites by nine models, the length stayed between 0.64 and
    // 1.67 times the original. A dropped section came to 0.27.
    static func isPlausible(_ rewrite: String, for source: String) -> Bool {
        // Links and symbols come out of both, or a message that is mostly an
        // address would look like it had lost something.
        let expected = SpokenText.tidied(source).count
        let leftSomethingOut = expected > 200 && rewrite.count < expected / 2
        let addedSomething = rewrite.count > expected * 2 + 200
        return !leftSomethingOut && !addedSomething
    }

    // MARK: - Parts

    private static let partLength = 2_500

    // Cuts between paragraphs, never inside a list, table, quote or code, and
    // keeps a heading with what follows it. One block longer than a part stays
    // whole.
    static func parts(of text: String) -> [String] {
        guard text.count > partLength else { return [text] }
        // Even parts finish together; the last one being tiny gains nothing.
        let target = text.count / (text.count / partLength + 1) + partLength / 10

        var parts: [String] = []
        for block in blocks(of: text) {
            if let last = parts.last,
               last.count + block.count <= target || continues(block) || endsWithHeading(last) {
                parts[parts.count - 1] = last + "\n\n" + block
            } else {
                parts.append(block)
            }
        }
        return parts
    }

    private static func blocks(of text: String) -> [String] {
        var blocks: [String] = []
        var lines: [Substring] = []
        var isInCode = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingPrefix(while: \.isWhitespace).hasPrefix("```") { isInCode.toggle() }
            if !isInCode, line.allSatisfy(\.isWhitespace) {
                if !lines.isEmpty { blocks.append(lines.joined(separator: "\n")) }
                lines = []
            } else {
                lines.append(line)
            }
        }
        if !lines.isEmpty { blocks.append(lines.joined(separator: "\n")) }
        return blocks
    }

    private static func continues(_ block: String) -> Bool {
        block.prefixMatch(of: #/(?:[-*+]|\d+[.)])\s|[>|]|\s{2,}\S/#) != nil
    }

    private static func endsWithHeading(_ part: String) -> Bool {
        part.split(separator: "\n").last?.prefixMatch(of: #/#{1,6}\s/#) != nil
    }
}
