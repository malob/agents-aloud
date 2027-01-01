import Foundation

// Which Claude model the CLI-backed speech rewriter calls.
//
// Compared on 2027-01-01 with the OpenAI models over 15 messages, with two
// judges who didn't know which model wrote what. Times are for a message of 300
// to 900 characters, costs per 100 messages at API prices. The table with the
// rest is in docs/rewriter-optimization.md.
//
//   Haiku 5.5    1.5 s   $0.03   faithful 9.3, good to listen to 8.1
//   Sonnet 5.6   1.9 s   $0.44   faithful 9.6, good to listen to 8.7
//   Opus 5.6     2.8 s   $0.84   not judged
//
// Haiku is that fast only with simple messages. With technical ones it thinks
// for about five seconds first, which neither a lower effort nor
// CLAUDE_CODE_DISABLE_THINKING prevents. Sonnet and Opus don't (CLI 2.1.358).
enum ClaudeCLIModel: String, CaseIterable, Identifiable {
    case haiku
    case sonnet
    case opus

    static let defaultValue: Self = .sonnet

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .haiku: return "Haiku"
        case .sonnet: return "Sonnet"
        case .opus: return "Opus"
        }
    }

    var detailText: String {
        switch self {
        case .haiku:
            return "Uses by far the least of your plan. Fastest for short messages, but slow and less careful with technical ones. Now and then it drops part of a message, which is then spoken as written."
        case .sonnet:
            return "Recommended. The most faithful and natural of all the models we compared, and about twice as fast as the OpenAI ones."
        case .opus:
            return "Slower than Sonnet and uses about twice as much of your plan, for no difference we could find."
        }
    }

    // Medium came out the same as low for all three, or slower.
    var recommendedEffort: ClaudeCLIEffort { .low }

    // Argument value passed to `claude --model`.
    var cliArgument: String { rawValue }
}
