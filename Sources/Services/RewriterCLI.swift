import Foundation

// What the two command-line rewriters share.
enum RewriterCLI {
    // How long to wait before speaking the source text instead. A failed
    // rewrite costs the listener some polish; waiting costs them silence, for
    // every message in the queue.
    //
    // It grows with the message because the model writes the whole thing out
    // again. Measured with the default models on 2026-12-31: GPT-6 Luna took at
    // most 4 s for a short message, 10 s for 2,000 characters, 19 s for 4,000
    // and 32 s for 7,900; Claude Sonnet needed half that for the long ones. The
    // limit leaves 1.7 to 3 times as much.
    static func timeLimit(characterCount: Int, effort: String?) -> TimeInterval {
        switch effort {
        case "low", "medium":
            return min(60, 10 + 6 * Double(characterCount) / 1000)
        default:
            // Slower on purpose, and not measured: someone chose it in Settings.
            return 60
        }
    }
}
