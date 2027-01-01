import Foundation
import OSLog
import Synchronization

// Speech text optimizer that shells out to the `claude` CLI. Which model and
// effort to use, and the measurements behind that, are in ClaudeCLIModel.
//
// The invocation recipe is copied from the user's TTS plugin
// (~/.config/nix-config/configs/claude/plugins/tts/skills/say/scripts/speak.sh),
// which took the naive `claude --print` from 44s down to a few by avoiding per-project CLAUDE.md, MCP, hook, and plugin
// discovery:
//
//   cd "${TMPDIR:-/tmp}" && \
//     TTS_SUBPROCESS=1 CLAUDECODE='' CLAUDE_CODE_MAX_RETRIES=1 \
//     command claude --print \
//       --model sonnet \
//       --no-session-persistence \
//       --safe-mode \
//       --setting-sources "" \
//       --tools "" \
//       --disable-slash-commands \
//       --strict-mcp-config \
//       --output-format stream-json --verbose \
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
//   accepts only an API key.
// - `--setting-sources ""`: see ClaudeSignInSettings
// - `--tools ""`: no built-in tools (saves init time)
// - `--disable-slash-commands`: no skills scan
// - `--strict-mcp-config` (without any `--mcp-config`): no MCP servers
// - `--output-format stream-json`: says outright whether it worked, and marks
//   where the answer ends. The CLI takes another third of a second to exit,
//   which nobody has to wait for. Plain `json` changes shape when the user has
//   Claude Code's verbose setting on; this format requires it, so it doesn't.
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

    // System prompt is shared with CodexCLISpeechProcessor and lives
    // in `SpeechRewriterInstructions` (Sources/Models/) — see that
    // file for the load-bearing rules and their rationale. We
    // deliver it to the Claude CLI via `--system-prompt`.
    private let instructions: String
    private let model: String
    // nil omits the flag, which the CLI treats as `max`: very slow.
    private let effort: String?
    private let timeLimit: TimeInterval?
    private let settingsURL: URL
    private let searchPath: CommandSearchPath
    private let binaryLocator: (@Sendable () -> URL?)?

    init(
        instructions: String = SpeechRewriterInstructions.prompt(),
        model: String = ClaudeCLIModel.defaultValue.cliArgument,
        effort: String? = ClaudeCLIModel.defaultValue.recommendedEffort.cliArgument,
        // nil = as long as the message's length calls for. Tests pass a short one.
        timeLimit: TimeInterval? = nil,
        settingsURL: URL = ClaudeSignInSettings.userFile,
        searchPath: CommandSearchPath = .shared,
        // Tests hand over a stand-in directly.
        binaryLocator: (@Sendable () -> URL?)? = nil
    ) {
        self.instructions = instructions
        self.model = model
        self.effort = effort
        self.timeLimit = timeLimit
        self.settingsURL = settingsURL
        self.searchPath = searchPath
        self.binaryLocator = binaryLocator
        if binaryLocator == nil { searchPath.prepare() }
    }

    private func locateBinary() async -> URL? {
        guard let binaryLocator else { return await searchPath.locate("claude") }
        return binaryLocator()
    }

    func process(text: String) async -> String {
        await rewrite(text: text).text
    }

    func rewrite(text: String) async -> SpeechRewrite {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return SpeechRewrite(text: text) }

        let start = ContinuousClock.now
        guard let binaryURL = await locateBinary() else {
            return finish(
                .failure(.init(category: .notFound, reason: "The claude command wasn’t found.")),
                source: text,
                startedAt: start
            )
        }

        return finish(await runSubprocess(binaryURL: binaryURL, input: text), source: text, startedAt: start)
    }

    private func finish(
        _ result: Result<String, RewriterCLI.Failure>,
        source: String,
        startedAt: ContinuousClock.Instant
    ) -> SpeechRewrite {
        RewriterCLI.log(
            result,
            characterCount: source.count,
            startedAt: startedAt,
            settings: "\(model), \(effort ?? "default") effort",
            to: Self.logger
        )
        switch result {
        case let .success(rewrite): return SpeechRewrite(text: rewrite)
        case let .failure(failure): return SpeechRewrite(text: source, failure: failure.reason)
        }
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
    private func runSubprocess(binaryURL: URL, input: String) async -> Result<String, RewriterCLI.Failure> {
        let processBox = RewriterCLI.ProcessBox()
        let environment = searchPath.childEnvironment()
        let timeLimit = timeLimit ?? RewriterCLI.timeLimit(characterCount: input.count, effort: effort)

        return await withTaskCancellationHandler {
            await ChildProcess.onWaitingThread {
                [model, instructions, effort, settingsURL] in
                Self.runSubprocessBody(
                    processBox: processBox,
                    binaryURL: binaryURL,
                    environment: environment,
                    signIn: ClaudeSignInSettings(contentsOf: settingsURL),
                    input: input,
                    model: model,
                    instructions: instructions,
                    effort: effort,
                    timeLimit: timeLimit
                )
            }
        } onCancel: {
            processBox.terminate()
        }
    }

    // Body of the subprocess run, factored out so the closure above
    // can stay short and the cancellation wiring above stays
    // readable. All state (pipes, buffers, timeout) is local to this
    // call — only the process reference is shared via the box.
    private static func runSubprocessBody(
        processBox: RewriterCLI.ProcessBox,
        binaryURL: URL,
        environment: [String: String],
        signIn: ClaudeSignInSettings,
        input: String,
        model: String,
        instructions: String,
        effort: String?,
        timeLimit: TimeInterval
    ) -> Result<String, RewriterCLI.Failure> {
        func failed(
            _ category: RewriterCLI.Failure.Category,
            _ reason: String,
            exitStatus: Int32? = nil
        ) -> Result<String, RewriterCLI.Failure> {
            .failure(.init(category: category, exitStatus: exitStatus, reason: reason))
        }

        let process = processBox.process
        process.executableURL = binaryURL
        var arguments: [String] = [
            "--print",
            "--model", model,
            "--no-session-persistence",
            "--safe-mode",
            "--setting-sources", "",
            "--tools", "",
            "--disable-slash-commands",
            "--strict-mcp-config",
            "--output-format", "stream-json", "--verbose",
            "--system-prompt", instructions,
        ]
        if let effort {
            arguments.append(contentsOf: ["--effort", effort])
        }
        if let settings = signIn.json {
            arguments.append(contentsOf: ["--settings", settings])
        }
        process.arguments = arguments
        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())

        // As when it reads them itself, they win over what the shell has set.
        var env = environment.merging(signIn.environment) { $1 }
        env["TTS_SUBPROCESS"] = "1"
        env["CLAUDECODE"] = ""  // explicit empty, not unset — CLI checks presence + value
        // By default it retries for minutes when the service is down or there is
        // no network. One retry gets past a blip and still fails in a second.
        env["CLAUDE_CODE_MAX_RETRIES"] = "1"
        process.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice

        let standardOutput = ResultReader(stdoutPipe)

        // Pre-launch cancellation check. If the outer Task was cancelled
        // while the worker was being scheduled, bail before spawning
        // the subprocess. Without this the cancellation handler's
        // terminate() is a no-op (nothing running yet) and claude
        // launches anyway.
        if processBox.isCancelled {
            standardOutput.stop()
            return .failure(.cancelled)
        }

        do {
            try ChildProcess.launch(process, onExit: standardOutput.childExited)
        } catch {
            standardOutput.stop()
            return failed(.launch, "Claude couldn’t be started.")
        }

        // Post-launch re-check — the cancellation handler may have
        // observed isRunning=false between the flag write and the
        // process.run() above. Catch that race here by terminating.
        if processBox.isCancelled {
            ChildProcess.terminateThenKill(process)
            standardOutput.stop()
            return .failure(.cancelled)
        }

        // Write the input to stdin and close so the CLI gets EOF.
        do {
            try RewriterCLI.send(input, to: stdinPipe, of: process, timeLimit: timeLimit)
        } catch {
            standardOutput.stop()
            ChildProcess.terminateThenKill(process)
            return processBox.isCancelled
                ? .failure(.cancelled)
                : failed(.input, "Claude exited before reading the message.")
        }

        let waited = standardOutput.waitForEnd(timeout: .now() + timeLimit)
        standardOutput.stop()
        if processBox.isCancelled { return .failure(.cancelled) }
        if waited == .timedOut {
            ChildProcess.terminateThenKill(process)
            return failed(.timeLimit, "Claude took too long.")
        }
        if let answer = standardOutput.answer {
            // It exits on its own from here. This is for when it doesn't.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                ChildProcess.terminateThenKill(process)
            }
            if answer.isError == true {
                // "Not logged in · Please run /login", a usage limit, a refusal.
                return failed(.service, reason(answer.result) ?? "Claude couldn’t do it.")
            }
            return answer.result?.trimmedNonEmpty.map { .success($0) } ?? failed(.output, "Claude returned nothing.")
        }

        // Its output has ended. Should it stay all the same, it has to go.
        if !standardOutput.waitForExit(timeout: .now() + 1) { ChildProcess.terminateThenKill(process) }
        process.waitUntilExit()
        return failed(
            .exit,
            reason(standardOutput.plainText) ?? "Claude exited with an error (status \(process.terminationStatus)).",
            exitStatus: process.terminationStatus
        )
    }

    private static func reason(_ explanation: String?) -> String? {
        explanation
            .flatMap { RewriterCLI.shortReason($0.replacingOccurrences(of: "API Error: ", with: "")) }
            .map { "Claude says “\($0)”" }
    }

    // The last record of `--output-format stream-json`. Others come before it.
    private struct Answer: Decodable {
        let type: String
        let isError: Bool?
        let result: String?

        enum CodingKeys: String, CodingKey {
            case type
            case isError = "is_error"
            case result
        }
    }

    // Reads until the answer is complete or the CLI is gone.
    private final class ResultReader: Sendable {
        private struct Received {
            var line = Data()
            var plainText = ""
            var answer: Answer?

            mutating func add(_ chunk: Data) {
                for byte in chunk {
                    if byte == UInt8(ascii: "\n") { finishLine() } else { line.append(byte) }
                }
            }

            mutating func finishLine() {
                defer { line = Data() }
                if let record = try? JSONDecoder().decode(Answer.self, from: line) {
                    if record.type == "result" { answer = record }
                } else if line.first != UInt8(ascii: "{") {
                    plainText += String(decoding: line, as: UTF8.self) + "\n"
                }
            }
        }

        private let handle: FileHandle
        private let received = Mutex(Received())
        private let ended = DispatchSemaphore(value: 0)
        private let exited = DispatchSemaphore(value: 0)

        init(_ pipe: Pipe) {
            handle = pipe.fileHandleForReading
            handle.readabilityHandler = { [weak self] handle in
                let chunk = handle.availableData
                guard let self else {
                    handle.readabilityHandler = nil
                    return
                }
                if chunk.isEmpty { handle.readabilityHandler = nil }
                let hasAnswer = received.withLock { received in
                    if chunk.isEmpty { received.finishLine() } else { received.add(chunk) }
                    return received.answer != nil
                }
                if hasAnswer || chunk.isEmpty { ended.signal() }
            }
        }

        var answer: Answer? { received.withLock { $0.answer } }
        // What it said before it got as far as JSON.
        var plainText: String { received.withLock { $0.plainText } }

        // Its last bytes can still be in flight, and a grandchild that inherited
        // the pipe can hold it open long after.
        func childExited() {
            exited.signal()
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.5) { self.ended.signal() }
        }

        func waitForEnd(timeout: DispatchTime) -> DispatchTimeoutResult { ended.wait(timeout: timeout) }
        func waitForExit(timeout: DispatchTime) -> Bool { exited.wait(timeout: timeout) == .success }
        func stop() { handle.readabilityHandler = nil }
    }
}
