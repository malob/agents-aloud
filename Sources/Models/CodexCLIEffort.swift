import Foundation

// Effort level passed to `codex exec -c model_reasoning_effort=<level>`
// for the Codex CLI speech rewriter. Models can expose additional
// upper rungs; this picker keeps the common low-through-xhigh subset.
// The strict 2026-08 eval selected low for the Luna default. Luna held
// every fixture requirement across three consecutive runs at this rung.
enum CodexCLIEffort: String, CaseIterable, Identifiable {
    case low
    case medium
    case high
    case xhigh

    static let defaultValue: Self = .low

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "X-High"
        }
    }

    var detailText: String {
        switch self {
        case .low:
            return "Recommended default. Luna passed every strict speech fixture at this setting."
        case .medium:
            return "More reasoning than the evaluated default, with additional latency."
        case .high:
            return "Higher reasoning effort for unusually structure-heavy input. Expect more latency."
        case .xhigh:
            return "Highest shared tier exposed by this app. Use only if lower settings miss detail."
        }
    }

    // Value passed to `codex exec -c model_reasoning_effort`.
    var cliArgument: String { rawValue }
}
