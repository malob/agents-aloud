import Foundation

// Which backend (if any) rewrites assistant message text for speech
// before handing it to the TTS engine.
//
// `off` = only SpokenText, which drops symbols and addresses but can't
//          rephrase. Instant.
// `claudeCLI` = shell out to `claude --print`. Needs the `claude` CLI
//               installed and signed in.
// `codexCLI`  = shell out to `codex exec`; comparable quality. Needs the
//               `codex` CLI installed and signed in.
//
// Both add seconds per message, more for long ones. Timings are in
// docs/rewriter-optimization.md.
//
// Apple's on-device FoundationModels framework was previously offered
// as a `.foundationModel` option here, but the ~3B model couldn't
// handle structure-heavy output (code, tables, URLs) across multiple
// prompt variants — it kept echoing markdown verbatim. Removed rather
// than maintain a backend that never shipped useful output. If a
// future on-device model handles the task, we'll add a new case.
enum SpeechTextOptimization: String, CaseIterable, Identifiable {
    case off
    case claudeCLI = "claude_cli"
    case codexCLI = "codex_cli"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off:
            return "Off"
        case .claudeCLI:
            return "Claude via CLI"
        case .codexCLI:
            return "Codex via CLI"
        }
    }

    // The command it runs.
    var command: String? {
        switch self {
        case .off: return nil
        case .claudeCLI: return "claude"
        case .codexCLI: return "codex"
        }
    }

    var detailText: String {
        switch self {
        case .off:
            return "Starts right away. Symbols and web addresses are left out and code blocks are skipped, but the wording stays as written, so tables and technical messages can be hard to follow."
        case .claudeCLI:
            return "Turns code, tables, and links into prose that sounds natural. Needs the claude command, signed in. Anthropic receives messages from all your sessions, including what Codex wrote. Waiting messages are sent ahead of time, even during Hold."
        case .codexCLI:
            return "Turns code, tables, and links into prose that sounds natural. Needs the codex command, signed in. OpenAI receives messages from all your sessions, including what Claude Code wrote. Waiting messages are sent ahead of time, even during Hold."
        }
    }
}
