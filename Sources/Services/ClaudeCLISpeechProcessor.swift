import Foundation
import OSLog
import Synchronization

// Speech text optimizer that shells out to `claude` CLI (Claude Code)
// with Sonnet at --effort medium. Handles code blocks, markdown
// tables, URLs, file paths, bullet and numbered lists, and headings
// correctly.
//
// Sonnet was chosen over Haiku after benchmarking: on our
// representative 1.3KB structure-heavy input Sonnet averaged ~9.6s
// with 0.2s run-to-run variance versus Haiku's ~18s with 12s variance
// (Haiku 4.5 has much noisier inference provisioning than Sonnet).
//
// --effort medium was chosen via a follow-up eval sweep across all
// five levels at fixed model=Sonnet. Low and medium were both ~6.5-
// 6.8s with output quality indistinguishable from higher levels;
// max landed at ~31.8s and matched the no-flag default (so the CLI
// ships at max effectively). We picked medium over low for the
// extra headroom on longer / more structured messages our eval
// didn't probe. The user can override the level in Settings — see
// `ClaudeCLIEffort` for the rationale + per-level commentary, and
// `eval-output/cli-eval-effort-*.md` for the raw numbers.
//
// Cost per rewrite is ~$0.01 worst case, absorbed by the user's
// OAuth'd Claude Code subscription.
//
// The invocation recipe is copied from the user's TTS plugin
// (~/.config/nix-config/configs/claude/plugins/tts/skills/say/scripts/speak.sh),
// which took the naive `claude --print` from 44s down to the numbers
// above by avoiding per-project CLAUDE.md, MCP, hook, and plugin
// discovery:
//
//   cd "${TMPDIR:-/tmp}" && \
//     TTS_SUBPROCESS=1 CLAUDECODE='' CLAUDE_CODE_MAX_RETRIES=1 \
//     command claude --print \
//       --model sonnet \
//       --no-session-persistence \
//       --safe-mode \
//       --tools "" \
//       --disable-slash-commands \
//       --strict-mcp-config \
//       --system-prompt '<instructions>'
//
// Why each piece:
// - `cd TMPDIR`: project CLAUDE.md + .claude/ scanning happens from cwd
// - `CLAUDECODE=''`: unsets "already inside Claude Code" guard
// - `CLAUDE_CODE_MAX_RETRIES=1`: see where it is set
// - `TTS_SUBPROCESS=1`: short-circuits user's own TTS stop-hook so it
//   doesn't recurse if they have one installed
// - `--no-session-persistence`: nothing is written under
//   ~/.claude/projects. (Older CLIs still left a title-only JSONL per
//   call, which ClaudeTranscriptParser filters out of the sidebar.)
// - `--safe-mode`: skips the user's CLAUDE.md, hooks and plugins.
//   Without it every rewrite carried their global instructions as if they
//   applied to the text, and ran their hooks. It more than halves the
//   fixed input (1,682 to 707 tokens on one setup, CLI 2.1.358) and is the
//   leanest mode that still signs in with a Claude subscription: `--bare`
//   accepts only an API key. `--setting-sources ""` is as lean but would
//   also skip settings that configure sign-in.
// - `--tools ""`: no built-in tools (saves init time)
// - `--disable-slash-commands`: no skills scan
// - `--strict-mcp-config` (without any `--mcp-config`): no MCP servers
//
// What we deliberately DON'T pass, and why:
// - `--session-id <UUID>` with a fixed UUID: tested, fails. Claude
//   rejects duplicate in-use session IDs ("Session ID … is already
//   in use") on the second and subsequent calls, silently breaking
//   rewrites. Reusing the same UUID to collapse to a single session
//   file doesn't work empirically — Claude's session-management
//   layer enforces uniqueness even under --no-session-persistence.
//
// Caveats:
// - Requires the user to have `claude` CLI installed and authenticated
//   via OAuth. If not, every call falls back to passthrough.
final class ClaudeCLISpeechProcessor: SpeechTextProcessor {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "ClaudeCLISpeechProcessor")

    // Holds a Process instance accessible from both the detached worker
    // Task (which blocks on waitUntilExit) and the cancellation handler
    // (which terminates the subprocess when the outer Task is
    // cancelled). Process instance methods are thread-safe per Apple's
    // docs; @unchecked Sendable is correct here.
    //
    // Also holds a Mutex-backed cancelled flag. Without it there's a
    // race window: if cancellation lands AFTER the worker task is
    // created but BEFORE it calls process.run(), then terminate() is
    // a no-op (process isn't running yet) and the launcher then
    // happily starts `claude`. The flag closes this by letting the
    // launcher bail out pre-launch if cancelled, and SIGTERMing
    // post-launch if cancellation raced past the pre-check.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
        private let cancelledFlag = Mutex(false)

        var isCancelled: Bool {
            cancelledFlag.withLock { $0 }
        }

        func terminate() {
            cancelledFlag.withLock { $0 = true }
            // The flag write above happens-before any read inside the
            // worker task via the Mutex memory barrier. A concurrent
            // launcher that has already entered process.run() gets
            // SIGTERM'd here; one that hasn't yet started will see the
            // flag on its pre-launch check and skip.
            ChildProcess.terminateThenKill(process)
        }
    }

    // Keep rewrites bounded. Very long messages risk the CLI hanging
    // on a model response that exceeds reasonable latency; passthrough
    // is a better UX than making the user wait past the timeout on an
    // outlier. Cap was 4000 when the CLI was effectively running at
    // --effort max; at medium, 8000 chars fit well within a minute
    // (see RewriterCLI.timeLimit).
    private static let maxInputChars = 8000

    // System prompt is shared with CodexCLISpeechProcessor and lives
    // in `SpeechRewriterInstructions` (Sources/Models/) — see that
    // file for the load-bearing rules and their rationale. We
    // deliver it to the Claude CLI via `--system-prompt`.
    private let instructions: String
    private let model: String
    // Effort level passed to `claude --effort <level>`. nil omits
    // the flag (which the CLI treats as `max` per our eval — slow).
    // Default is `medium` per the eval sweep: ~5x faster than the
    // no-flag CLI default with no measurable quality loss for our
    // markdown→speech task.
    private let effort: String?
    private let timeLimit: TimeInterval?
    // Computed on first use and cached. nil if claude isn't on PATH.
    private let binaryURLProvider: @Sendable () -> URL?

    init(
        instructions: String = SpeechRewriterInstructions.defaultText,
        model: String = "sonnet",
        effort: String? = "medium",
        // nil = as long as the message's length calls for. Tests pass a short one.
        timeLimit: TimeInterval? = nil,
        binaryLocator: @escaping @Sendable () -> URL? = { ClaudeCLISpeechProcessor.findClaudeBinary() }
    ) {
        self.instructions = instructions
        self.model = model
        self.effort = effort
        self.timeLimit = timeLimit
        self.binaryURLProvider = binaryLocator
    }

    func process(text: String) async -> String {
        await rewrite(text: text).text
    }

    func rewrite(text: String) async -> SpeechRewrite {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SpeechRewrite(text: text) }
        guard text.count <= Self.maxInputChars else {
            Self.logger.debug("Skipping CLI rewrite: input too long (\(text.count, privacy: .public) chars)")
            return SpeechRewrite(text: text)
        }

        guard let binaryURL = binaryURLProvider() else {
            Self.logger.debug("claude CLI not found on PATH; passthrough")
            return SpeechRewrite(text: text, failure: "The claude command wasn't found.")
        }

        let start = CFAbsoluteTimeGetCurrent()
        let result = await runSubprocess(binaryURL: binaryURL, input: text)
        let failure: String? = if case let .failure(error) = result { error.reason } else { nil }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        Self.logger.info(
            "claude CLI rewrite: \(text.count, privacy: .public) chars in \(elapsedMs, format: .fixed(precision: 0), privacy: .public)ms effort=\(self.effort ?? "default", privacy: .public) (\(failure != nil ? "passthrough" : "rewritten", privacy: .public))"
        )
        return SpeechRewrite(text: (try? result.get()) ?? text, failure: failure)
    }

    // MARK: - Subprocess

    // Runs the CLI with the plugin-pattern environment + flags. Returns
    // a reason on any failure (nonzero exit, empty stdout, timeout, IO
    // error, task cancellation), which callers treat as passthrough.
    //
    // Cancellation: wraps the work in withTaskCancellationHandler so
    // that if the outer Task is cancelled (user hit Stop, switched
    // session, etc.) the subprocess is terminated synchronously from
    // the cancellation handler. Without this the `claude` subprocess
    // runs to completion or its time limit regardless of user intent.
    private func runSubprocess(binaryURL: URL, input: String) async -> Result<String, SpeechRewriteError> {
        let processBox = ProcessBox()
        let timeLimit = timeLimit ?? RewriterCLI.timeLimit(characterCount: input.count, effort: effort)

        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                [model, instructions, effort] in
                await Self.runSubprocessBody(
                    processBox: processBox,
                    binaryURL: binaryURL,
                    input: input,
                    model: model,
                    instructions: instructions,
                    effort: effort,
                    timeLimit: timeLimit
                )
            }.value
        } onCancel: {
            processBox.terminate()
        }
    }

    // Body of the subprocess run, factored out so the Task.detached
    // closure can stay short and the cancellation wiring above stays
    // readable. All state (pipes, buffers, timeout) is local to this
    // call — only the process reference is shared via the box.
    private static func runSubprocessBody(
        processBox: ProcessBox,
        binaryURL: URL,
        input: String,
        model: String,
        instructions: String,
        effort: String?,
        timeLimit: TimeInterval
    ) async -> Result<String, SpeechRewriteError> {
        func failed(_ reason: String) -> Result<String, SpeechRewriteError> {
            .failure(SpeechRewriteError(reason: reason))
        }

        let process = processBox.process
        process.executableURL = binaryURL
        var arguments: [String] = [
            "--print",
            "--model", model,
            "--no-session-persistence",
            "--safe-mode",
            "--tools", "",
            "--disable-slash-commands",
            "--strict-mcp-config",
            "--system-prompt", instructions,
        ]
        if let effort {
            arguments.append(contentsOf: ["--effort", effort])
        }
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())

        var env = ProcessInfo.processInfo.environment
        env["TTS_SUBPROCESS"] = "1"
        env["CLAUDECODE"] = ""  // explicit empty, not unset — CLI checks presence + value
        // By default it retries for minutes when the service is down or there is
        // no network. One retry gets past a blip and still fails in a second.
        env["CLAUDE_CODE_MAX_RETRIES"] = "1"
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let standardOutput = ChildOutputCollector(stdoutPipe)
        let standardError = ChildOutputCollector(stderrPipe)
        func detachReaders() {
            standardOutput.stop()
            standardError.stop()
        }

        // Pre-launch cancellation check. If the outer Task was cancelled
        // while the worker was being scheduled, bail before spawning
        // the subprocess. Without this the cancellation handler's
        // terminate() is a no-op (nothing running yet) and claude
        // launches anyway.
        if processBox.isCancelled {
            detachReaders()
            return failed("Cancelled.")
        }

        do {
            try process.run()
        } catch {
            detachReaders()
            Self.logger.error("Failed to launch claude CLI: \(error.localizedDescription, privacy: .public)")
            return failed("Claude couldn't be started.")
        }

        // Post-launch re-check — the cancellation handler may have
        // observed isRunning=false between the flag write and the
        // process.run() above. Catch that race here by terminating.
        if processBox.isCancelled {
            ChildProcess.terminateThenKill(process)
            detachReaders()
            return failed("Cancelled.")
        }

        // Write the input to stdin and close so the CLI gets EOF.
        ChildProcess.throwInsteadOfSigPipe(stdinPipe.fileHandleForWriting)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try stdinPipe.fileHandleForWriting.close()
        } catch {
            detachReaders()
            Self.logger.error("Failed to write to claude stdin: \(error.localizedDescription, privacy: .public)")
            ChildProcess.terminateThenKill(process)
            return failed("Claude exited before reading the message.")
        }

        // Enforce timeout: kill the process if it hasn't exited.
        let didTimeOut = Mutex(false)
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(timeLimit))
            if process.isRunning {
                Self.logger.error("claude CLI exceeded its \(timeLimit)s limit; terminating")
                didTimeOut.withLock { $0 = true }
                ChildProcess.terminateThenKill(process)
            }
        }
        defer { timeoutTask.cancel() }

        process.waitUntilExit()

        let output = standardOutput.finish()
        let errorOutput = standardError.finish()

        guard process.terminationStatus == 0 else {
            let stderrString = String(data: errorOutput, encoding: .utf8) ?? ""
            Self.logger.error(
                "claude CLI exited \(process.terminationStatus, privacy: .public): \(stderrString, privacy: .public)"
            )
            if didTimeOut.withLock({ $0 }) { return failed("Claude took too long.") }
            // `--print` explains a failure on stdout, where the rewrite would be:
            // "Not logged in · Please run /login", a usage limit, a refusal.
            let explanation = String(decoding: output, as: UTF8.self)
                .replacingOccurrences(of: "API Error: ", with: "")
            return failed(
                RewriterCLI.shortReason(explanation).map { "Claude says “\($0)”" }
                    ?? "Claude exited with an error (status \(process.terminationStatus))."
            )
        }

        guard let text = String(data: output, encoding: .utf8) else {
            Self.logger.error("claude CLI stdout not valid UTF-8")
            return failed("Claude returned unreadable output.")
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? failed("Claude returned nothing.") : .success(trimmed)
    }

    // MARK: - Binary discovery

    // Search PATH, but ALSO search a hard-coded list of common install
    // locations (Homebrew on Apple silicon + Intel, user-local prefix,
    // global npm). The inherited PATH in a Finder/LaunchServices-spawned
    // app is typically `/usr/bin:/bin:/usr/sbin:/sbin` — none of which
    // catch the way most users install claude. Without this fallback,
    // the CLI option appears unavailable to GUI-launched builds even
    // when the binary is present.
    //
    // Swift's Process needs an absolute executableURL — we can't pass
    // bare "claude" and have Process resolve it like a shell would.
    static func findClaudeBinary() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path

        var searchDirs: [String] = []
        if let pathVar = env["PATH"] {
            searchDirs.append(contentsOf: pathVar.split(separator: ":").map(String.init))
        }
        // Common install locations appended after PATH so an
        // explicitly-configured PATH still wins.
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",        // Homebrew on Apple silicon
            "/usr/local/bin",           // Homebrew on Intel + MacPorts
            "\(home)/.local/bin",       // pipx / user-local installs
            "\(home)/.nix-profile/bin", // nix-darwin
            "/etc/profiles/per-user/\(fileManager.displayName(atPath: home))/bin", // nix-darwin profile
            "/run/current-system/sw/bin", // nix-darwin system
            "/usr/bin", "/bin",
        ])

        // Dedupe preserving order.
        var seen = Set<String>()
        for dir in searchDirs where seen.insert(dir).inserted {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("claude")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    // Whether the CLI is currently findable on PATH. Used by Settings
    // to gate the option availability.
    static var isAvailable: Bool {
        findClaudeBinary() != nil
    }
}
