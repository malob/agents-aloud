import Foundation

// Which OpenAI Codex model the CLI-backed speech rewriter calls.
//
// The 2026-08 strict speech eval covered tables, labeled and bare URLs,
// paths, code semantics, long identifiers, lists, strong negation, and
// verbatim passages. With the hardened shared prompt, Terra at medium
// effort / low verbosity and Luna at low / low both held across three
// consecutive runs and tied on latency (~13s here). Luna is the default:
// this app targets users with a paid Codex plan, and Luna matched Terra's
// fidelity and latency at a materially lower credit rate. GPT-5.5 stays
// as the established control, and Terra remains available as a fallback
// choice for accounts where Luna is unavailable.
//
// Spark is deliberately absent. Its separate usage cap caused every
// rewrite to fail and silently pass raw markdown through to TTS, which
// is exactly the failure this model picker must avoid.
enum CodexCLIModel: String, CaseIterable, Identifiable {
    case gpt56Luna = "gpt-5.6-luna"
    case gpt56Terra = "gpt-5.6-terra"
    case gpt55 = "gpt-5.5"

    static let defaultValue: Self = .gpt56Luna
    static let retiredSparkRawValue = "gpt-5.3-codex-spark"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .gpt56Luna: return "GPT-5.6 Luna"
        case .gpt56Terra: return "GPT-5.6 Terra"
        case .gpt55: return "GPT-5.5"
        }
    }

    var detailText: String {
        switch self {
        case .gpt56Luna:
            return "Recommended for paid Codex plans. Matched Terra's fidelity and latency in our strict speech eval at a lower credit rate."
        case .gpt56Terra:
            return "Strong fidelity and comparable latency. Use if Luna is unavailable on your Codex plan."
        case .gpt55:
            return "Established, reliable baseline. Slightly slower than the GPT-5.6 models in our current eval."
        }
    }

    // Value passed to `codex exec --model`.
    var cliArgument: String { rawValue }
}
