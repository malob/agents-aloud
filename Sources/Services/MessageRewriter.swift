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
    // Off for instructions of the user's own, which may ask for a summary.
    var checksLength = true

    func process(text: String) async -> String {
        await rewrite(text: text).text
    }

    func rewrite(text: String) async -> SpeechRewrite {
        guard let rewriter, text.trimmedNonEmpty != nil else {
            return SpeechRewrite(text: Self.tidied(text))
        }
        let parts = Self.parts(of: text)
        var rewrites = [SpeechRewrite?](repeating: nil, count: parts.count)
        var failures: [String] = []
        await withTaskGroup(of: (Int, SpeechRewrite).self) { group in
            var waiting = parts.enumerated().makeIterator()
            func startNext() {
                // One can be bad luck. Two mean the rest would fail as well, and
                // each could keep the listener waiting for its full time.
                guard failures.count < 2, let (index, part) = waiting.next() else { return }
                group.addTask { (index, await rewritePart(part, with: rewriter)) }
            }
            for _ in 0..<Self.partsAtOnce { startNext() }
            for await (index, rewrite) in group {
                rewrites[index] = rewrite
                if let failure = rewrite.failure { failures.append(failure) }
                startNext()
            }
        }
        return SpeechRewrite(
            text: zip(parts, rewrites).map { part, rewrite in rewrite?.text ?? Self.tidied(part) }.joined(separator: "\n\n"),
            failure: failures.first
        )
    }

    private func rewritePart(_ part: String, with rewriter: any SpeechTextProcessor) async -> SpeechRewrite {
        let rewrite = await rewriter.rewrite(text: SpeechRewriterInstructions.markedOff(part))
        if let failure = rewrite.failure {
            return SpeechRewrite(text: Self.tidied(part), failure: failure)
        }
        let spoken = SpokenText.tidied(rewrite.text)
        guard !checksLength || Self.isPlausible(spoken, for: part) else {
            Self.logger.error("Rewrite not used: \(part.count, privacy: .public) characters became \(spoken.count, privacy: .public)")
            return SpeechRewrite(text: Self.tidied(part))
        }
        return SpeechRewrite(text: spoken)
    }

    // A message that is all symbols has nothing left to say, which would look
    // like a voice that failed.
    private static func tidied(_ text: String) -> String {
        SpokenText.fromMarkdown(text).trimmedNonEmpty ?? text
    }

    // Over 534 good rewrites by nine models, letters and digits came to between
    // 0.99 and 2.25 times the original. One with a dropped section had 0.38.
    static func isPlausible(_ rewrite: String, for source: String) -> Bool {
        let spoken = wordLength(rewrite)
        // Code can be described in a few words, and rightly so.
        let prose = lines(of: source).filter { !$0.isInCode }.map(\.line).joined(separator: "\n")
        let leftSomethingOut = wordLength(prose) > 200 && spoken * 10 < wordLength(prose) * 7
        let addedSomething = spoken > wordLength(source) * 2 + 200
        return !leftSomethingOut && !addedSomething
    }

    // Letters and digits only. Table rules, padding, box drawings and addresses
    // take up space in the source and have nothing to do with what is said.
    private static func wordLength(_ text: String) -> Int {
        SpokenText.tidied(text).count { $0.isLetter || $0.isNumber }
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
        var block: [Substring] = []
        for (line, isInCode) in lines(of: text) {
            if !isInCode, line.allSatisfy(\.isWhitespace) {
                if !block.isEmpty { blocks.append(block.joined(separator: "\n")) }
                block = []
            } else {
                block.append(line)
            }
        }
        if !block.isEmpty { blocks.append(block.joined(separator: "\n")) }
        return blocks
    }

    // The fences count as code.
    private static func lines(of text: String) -> [(line: Substring, isInCode: Bool)] {
        var isInCode = false
        return text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            let content = line.trimmingPrefix(while: \.isWhitespace)
            // ```like this``` is code within a line.
            guard content.hasPrefix("```"), !content.dropFirst(3).contains("```") else { return (line, isInCode) }
            isInCode.toggle()
            return (line, true)
        }
    }

    private static func continues(_ block: String) -> Bool {
        block.prefixMatch(of: #/(?:[-*+]|\d+[.)])\s|[>|]|\s{2,}\S/#) != nil
    }

    private static func endsWithHeading(_ part: String) -> Bool {
        part.split(separator: "\n").last?.prefixMatch(of: #/#{1,6}\s/#) != nil
    }
}
