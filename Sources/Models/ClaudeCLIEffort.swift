import Foundation

// Effort level passed to `claude --effort <level>` for the CLI-backed speech
// rewriter. Omitting the flag behaves like `max`. Which one to use depends on
// the model: see ClaudeCLIModel.recommendedEffort.
enum ClaudeCLIEffort: String, CaseIterable, Identifiable {
    case low
    case medium
    case high
    case xhigh
    case max

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        case .xhigh: return "X-High"
        case .max: return "Max"
        }
    }

    var detailText: String {
        switch self {
        case .low:
            return "Recommended. As good as the higher levels for this, and the fastest."
        case .medium:
            return "About the same as Low."
        case .high:
            return "Thinks first, which takes several times as long and gained nothing in our tests."
        case .xhigh:
            return "Slower still. Diminishing returns."
        case .max:
            return "Slowest. Maximum reasoning effort."
        }
    }

    // Value passed to `claude --effort`.
    var cliArgument: String { rawValue }
}
