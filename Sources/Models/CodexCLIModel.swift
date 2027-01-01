import Foundation

// Which OpenAI model the Codex speech rewriter calls.
//
// Compared on 2027-01-01 with each other and with Claude over 15 messages, with
// two judges who didn't know which model wrote what. Times are for a message of
// 300 to 900 characters in Fast mode, costs per 100 messages at API prices. The
// table with the rest is in docs/rewriter-optimization.md.
//
//   GPT-6 Luna     3.8 s   $0.05   faithful 9.0, good to listen to 8.0
//   GPT-6.1 Terra  3.0 s   $0.41   faithful 9.3, good to listen to 8.2
//   GPT-6.2 Sol    4.5 s   $0.46   faithful 9.4, good to listen to 8.7
//
// Sol isn't offered: slower than Terra for about the same result. Its Ultrafast
// mode is as fast as Terra, but needs a ChatGPT plan at $200 or more.
//
// A model the user's plan can't run fails every rewrite, so entries leave
// this list when Codex stops serving them. `retiredRawValues` moves a saved
// preference for one of those to the default.
enum CodexCLIModel: String, CaseIterable, Identifiable {
    case gpt6Luna = "gpt-6-luna"
    case gpt61Terra = "gpt-6.1-terra"

    // Luna rather than Terra: it uses about a ninth of the plan, which is what
    // most people have to watch.
    static let defaultValue: Self = .gpt6Luna
    static let retiredRawValues: Set<String> = [
        "gpt-5.3-codex-spark",
        "gpt-5.5",
        "gpt-5.6-luna",
        "gpt-5.6-terra",
    ]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gpt6Luna: return "GPT-6 Luna"
        case .gpt61Terra: return "GPT-6.1 Terra"
        }
    }

    var detailText: String {
        switch self {
        case .gpt6Luna:
            return "Recommended. Dependable, and uses very little of your plan."
        case .gpt61Terra:
            return "A little faster and more careful than Luna, but uses about nine times as much of your plan."
        }
    }

    var recommendedEffort: CodexCLIEffort { .low }

    // Value passed to `codex exec --model`.
    var cliArgument: String { rawValue }
}
