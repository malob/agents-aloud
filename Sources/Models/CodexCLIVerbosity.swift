import Foundation

// Verbosity level passed to `codex exec -c model_verbosity=<level>`
// for the Codex CLI speech rewriter. The CLI accepts: low, medium,
// high. Affects sentence structure / connective tissue more than
// total length — at low, prose comes out terse and clipped; at
// medium it adds light connectives and reads more naturally as
// listened audio; at high it gets meaningfully wordier without
// adding new information.
//
// Defaults to `low`: after the shared prompt made code semantics and
// ordered-list transitions explicit, it was complete and natural in
// three consecutive Luna runs without medium's extra phrasing.
enum CodexCLIVerbosity: String, CaseIterable, Identifiable {
    case low
    case medium
    case high

    static let defaultValue: Self = .low

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }

    var detailText: String {
        switch self {
        case .low:
            return "Recommended default. Complete, natural output with minimal connective tissue."
        case .medium:
            return "Smoother prose with light connectives and slightly longer output."
        case .high:
            return "Wordier prose. Adds connective tissue and softening phrases without new information."
        }
    }

    // Value passed to `codex exec -c model_verbosity`.
    var cliArgument: String { rawValue }
}
