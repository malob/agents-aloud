import Foundation

// Which OpenAI Codex model the CLI-backed speech rewriter calls.
//
// Only the small, fast Luna tier is offered: rewriting is a mechanical job,
// and the strict speech eval (tables, URLs, paths, code semantics, long
// identifiers, negation, verbatim passages) found no fidelity gain from
// larger models.
//
// A model the user's plan can't run fails every rewrite, so entries leave
// this list when Codex stops serving them. `retiredRawValues` moves a saved
// preference for one of those to the default.
enum CodexCLIModel: String, CaseIterable, Identifiable {
    case gpt6Luna = "gpt-6-luna"
    case gpt56Luna = "gpt-5.6-luna"

    // 2026-12-31 comparison, 16 rewrites each: GPT-6 Luna completed all of
    // them at a 4.5 s median with nothing lost on reading. GPT-5.6 Luna was
    // just as faithful, but 3 hit the 60 s timeout and 3 more came close,
    // with and without Fast mode.
    static let defaultValue: Self = .gpt6Luna
    static let retiredRawValues: Set<String> = [
        "gpt-5.3-codex-spark",
        "gpt-5.5",
        "gpt-5.6-terra",
    ]

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gpt56Luna: return "GPT-5.6 Luna"
        case .gpt6Luna: return "GPT-6 Luna"
        }
    }

    var detailText: String {
        switch self {
        case .gpt56Luna:
            return "Previous default. Equally faithful, but rewrites often stalled when we last compared them."
        case .gpt6Luna:
            return "Recommended. Fast and dependable, and kept every detail in our speech test."
        }
    }

    // Value passed to `codex exec --model`.
    var cliArgument: String { rawValue }
}
