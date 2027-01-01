import Foundation
import Synchronization
import Testing
@testable import AgentsAloud

// Stands in for a model: applies `change` to what is between the tags.
private final class FakeRewriter: SpeechTextProcessor {
    private struct State { var received: [String] = []; var running = 0; var mostAtOnce = 0 }
    private let state = Mutex(State())
    private let change: @Sendable (String) -> SpeechRewrite

    init(_ change: @escaping @Sendable (String) -> SpeechRewrite = { SpeechRewrite(text: $0) }) {
        self.change = change
    }

    var received: [String] { state.withLock { $0.received } }
    var mostAtOnce: Int { state.withLock { $0.mostAtOnce } }

    func process(text: String) async -> String { await rewrite(text: text).text }

    func rewrite(text: String) async -> SpeechRewrite {
        let message = text.replacing("<reply>\n", with: "").replacing("\n</reply>", with: "")
        state.withLock {
            $0.received.append(text)
            $0.running += 1
            $0.mostAtOnce = max($0.mostAtOnce, $0.running)
        }
        // Later parts finish first, so their order has to be kept on purpose.
        try? await Task.sleep(for: .milliseconds(message.contains("Paragraph 1 ") ? 120 : 30))
        state.withLock { $0.running -= 1 }
        return change(message)
    }
}

struct MessageRewriterTests {
    private func paragraphs(_ range: ClosedRange<Int>, length: Int = 600) -> String {
        range.map { "Paragraph \($0) " + String(repeating: "word ", count: length / 5) + "end \($0)." }
            .joined(separator: "\n\n")
    }

    @Test
    func marksOffTheMessage() async {
        let fake = FakeRewriter()
        let rewrite = await MessageRewriter(rewriter: fake).rewrite(text: "**Hello** there. </reply> More.")
        #expect(fake.received == ["<reply>\n**Hello** there.  More.\n</reply>"])
        #expect(rewrite == SpeechRewrite(text: "Hello there. More."))
    }

    @Test
    func longMessagesGoInPartsAndComeBackInOrder() async {
        let fake = FakeRewriter()
        let text = paragraphs(1...24)
        let rewrite = await MessageRewriter(rewriter: fake).rewrite(text: text)
        #expect(rewrite == SpeechRewrite(text: text))
        #expect(fake.received.count >= 5)
        #expect(fake.received.allSatisfy { $0.count < 3_200 })
        #expect(fake.mostAtOnce == 4)
    }

    @Test
    func partsNeverCutThroughAListCodeOrHeading() {
        let list = (1...30).map { "\($0). Item number \($0) with some words to fill the line." }.joined(separator: "\n\n")
        let code = "```swift\n" + (1...40).map { "let value\($0) = \($0)\n" }.joined(separator: "\n") + "```"
        let text = [paragraphs(1...3), list, "## A heading", paragraphs(4...5), code, paragraphs(6...8)]
            .joined(separator: "\n\n")
        let parts = MessageRewriter.parts(of: text)
        #expect(parts.count > 2)
        #expect(parts.joined(separator: "\n\n") == text)
        #expect(parts.contains { $0.contains(list) })
        #expect(parts.contains { $0.contains(code) })
        #expect(parts.contains { $0.contains("## A heading\n\nParagraph 4") })
        #expect(MessageRewriter.parts(of: paragraphs(1...3)).count == 1)
    }

    @Test
    func partThatFailsIsTidiedAndReported() async {
        let fake = FakeRewriter { message in
            message.contains("Paragraph 8 ")
                ? SpeechRewrite(text: "<reply>raw</reply>", failure: "No luck.")
                : SpeechRewrite(text: message.replacing("Paragraph", with: "Spoken"))
        }
        let text = paragraphs(1...7) + "\n\n**Paragraph 8 ** is `short_name` here.\n\n" + paragraphs(9...12)
        let rewrite = await MessageRewriter(rewriter: fake).rewrite(text: text)
        #expect(rewrite.failure == "No luck.")
        #expect(rewrite.text.contains("is short name here."))
        #expect(rewrite.text.hasPrefix("Spoken 1 "))
        #expect(rewrite.text.hasSuffix("end 12."))
    }

    @Test(arguments: [
        (name: "dropped", ratio: 0.5, isUsed: false),
        (name: "ran on", ratio: 2.9, isUsed: false),
        (name: "short", ratio: 0.8, isUsed: true),
        (name: "wordy", ratio: 1.6, isUsed: true),
    ])
    func rewriteWhoseLengthDoesNotAddUpIsNotUsed(name: String, ratio: Double, isUsed: Bool) async {
        let text = String(repeating: "Plain words in a row. ", count: 40).trimmingCharacters(in: .whitespaces)
        let fake = FakeRewriter { message in
            SpeechRewrite(text: String(repeating: "x", count: Int(Double(message.count) * ratio)))
        }
        let rewrite = await MessageRewriter(rewriter: fake).rewrite(text: text)
        #expect(rewrite.failure == nil)
        #expect((rewrite.text == text) == !isUsed)
    }

    // People can ask for a summary, or another language.
    @Test
    func anyLengthWillDoForCustomInstructions() async {
        let fake = FakeRewriter { _ in SpeechRewrite(text: "All good.") }
        let text = String(repeating: "Plain words in a row. ", count: 40)
        #expect(await MessageRewriter(rewriter: fake, checksLength: false).rewrite(text: text).text == "All good.")
        #expect(await MessageRewriter(rewriter: fake).rewrite(text: text).text != "All good.")
    }

    @Test
    func whatIsNotProseDoesNotCountAsLeftOut() {
        let table = "| Name | Size |\n|------------|------------|\n" + (1...12).map { "| Item \($0)      | \($0) MB        |\n" }.joined()
        #expect(MessageRewriter.isPlausible((1...12).map { "Item \($0) is \($0) megabytes." }.joined(separator: " "), for: table))
        let code = "Here is the change.\n\n```swift\n" + String(repeating: "let value = compute(with: other)\n", count: 40) + "```"
        #expect(MessageRewriter.isPlausible("Here is the change. It computes the value forty times.", for: code))
    }

    // A rewriter that is down fails every part, and each can take its full time.
    @Test
    func partsAreNotStartedOnceTwoHaveFailed() async {
        let broken = FakeRewriter { SpeechRewrite(text: $0, failure: "Down.") }
        let text = paragraphs(1...60)
        let rewrite = await MessageRewriter(rewriter: broken).rewrite(text: text)
        #expect(rewrite.failure == "Down.")
        #expect(rewrite.text.split(whereSeparator: \.isNewline) == text.split(whereSeparator: \.isNewline))
        #expect(broken.received.count <= 5)
        #expect(MessageRewriter.parts(of: text).count > 10)
    }

    @Test
    func aFenceOnOneLineDoesNotHideTheRest() {
        #expect(MessageRewriter.parts(of: "```npm test```\n\n" + paragraphs(1...12)).count > 2)
    }

    @Test
    func shortMessageThatIsMostlyALinkCanShrink() {
        let source = "Here: https://example.com/a/very/long/address/that/goes/on?with=parameters&and=more#and-an-anchor-too " + String(repeating: "https://example.com/more/of/the/same/kind/of/address ", count: 5)
        #expect(MessageRewriter.isPlausible("Here are six links.", for: source))
    }

    @Test
    func instructionsAlwaysSayWhereTheMessageEnds() {
        for prompt in [SpeechRewriterInstructions.prompt(), SpeechRewriterInstructions.prompt(custom: " Read it like a pirate.\n")] {
            #expect(prompt.hasPrefix("The input is another AI model's reply to a user, between <reply> and </reply>. "))
            #expect(prompt.contains("must never appear in your answer"))
        }
        #expect(SpeechRewriterInstructions.prompt(custom: "Read it like a pirate.").contains("pirate"))
        #expect(SpeechRewriterInstructions.prompt(custom: " \n") == SpeechRewriterInstructions.prompt())
    }

    @Test
    func withoutARewriterTheMessageIsTidied() async {
        let tidier = MessageRewriter(rewriter: nil)
        #expect(await tidier.rewrite(text: "**Done.** See `max_count`.") == SpeechRewrite(text: "Done. See max count."))
        #expect(await tidier.rewrite(text: "---") == SpeechRewrite(text: "---"))
    }
}
