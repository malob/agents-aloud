import Foundation
import OSLog
import Synchronization
import Darwin

// Speech text optimizer that shells out to `codex` CLI (OpenAI Codex).
// Built as a structural mirror of ClaudeCLISpeechProcessor so the two
// can be A/B'd in the eval harness and (if it earns its keep) shipped
// side-by-side as alternative speech-text optimizers.
//
// Architecture / why each piece:
//
// - `cd $TMPDIR` (via Process.currentDirectoryURL): keeps any
//   project-scoped `.codex/config.toml` from leaking into the call.
// - `--cd "$TMPDIR"`: redundant belt + suspenders that tells Codex
//   itself to treat that path as the workspace root.
// - `--ephemeral`: equivalent of Claude's `--no-session-persistence`.
//   No session JSONL on disk.
// - `--ignore-user-config`: skip $CODEX_HOME/config.toml so the user's
//   per-machine setup (model, reasoning_effort, MCPs, plugins, etc.)
//   can't drift our rewrite behavior.
// - `--ignore-rules`: skip user/project execpolicy `.rules` files. We
//   aren't executing anything anyway.
// - `disabledFeatures` and `--no-subagents`: the text being rewritten can
//   quote anything, including instructions, and Codex arrives with tools that
//   run commands, read files, and act on the accounts connected to the user's
//   ChatGPT. None of them has a use here, so none of them is available.
// - `--sandbox read-only`: a second barrier behind that. On its own it isn't
//   enough: it still lets commands read every file, and doesn't cover connected
//   accounts at all. Pairs with `approval_policy = "never"` (set via -c) for
//   fully unattended runs.
// - `--skip-git-repo-check`: `$TMPDIR` isn't a git repo; without this
//   Codex refuses to start.
// - `--color never`: no ANSI escapes in any captured output.
// - `--json`: parse the JSONL lifecycle and return the completed agent
//   message after successful `turn.completed`, before process teardown.
// - `--output-last-message <tempfile>`: retain a final-output fallback
//   for a successful process exit without a usable JSON terminal event,
//   and the original output-file path for benchmark comparison.
//
// - `--effort`: the model-supported reasoning rung. The app exposes low
//   through xhigh; exact upper bounds vary by model.
// - `--verbosity`: low | medium | high. Surface area control on the
//   response text. Set to `low` keeps the rewrite tight.
// - `--reasoning-summary none`: no reasoning in the output stream.
// - `--web-search disabled`: rewriter doesn't need to research.
// - `--service-tier fast`: opts into priority processing.
//
// Config overrides via `-c`, which Codex deprecates in favor of flags but
// still needs for the two keys that have none (codex-cli 0.180.0). Leaving
// them out isn't free: the defaults add ~1,100 tokens of approval and
// personality instructions to every rewrite.
// - `approval_policy = "never"`: never wait for an approval nobody can give.
// - `personality = "none"`: no conversational warmth in the rewrite
//   voice — speech text shouldn't have model-personality leakage.
//
// Input delivery: prompt arg carries the rewrite rules (treated as
// the user message); the message-to-rewrite is piped via stdin and
// Codex appends it as a `<stdin>` block under the rules.
final class CodexCLISpeechProcessor: SpeechTextProcessor {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "CodexCLISpeechProcessor")

    enum InstructionDelivery: Sendable {
        case promptArgument
        case modelInstructionsFile
    }

    enum ExecutionMode: Sendable {
        // Retained as the apples-to-apples benchmark and compatibility
        // path. It cannot return until the `codex` child has exited.
        case outputFileAfterExit
        // Shipping path: parse the documented JSONL lifecycle and
        // return on a successful terminal turn while a reaper owns the
        // final few hundred milliseconds of child-process teardown.
        case jsonEvents
        // Eval-only path: parse the same semantic terminal event but
        // keep waiting for child exit. This records both candidate
        // user-visible completion and teardown from the same inference,
        // without overlapping a reaper with the next hosted fixture.
        case jsonEventsAndProcessExit
    }

    struct Metrics: Sendable {
        enum CompletionSource: String, Sendable {
            case outputFileAfterExit
            case jsonTerminalEvent
            case outputFileFallback
        }

        let completionSource: CompletionSource
        let launchToFirstEventMilliseconds: Double?
        let launchToAgentMessageCompletedMilliseconds: Double?
        let launchToTurnCompletedMilliseconds: Double?
        let launchToProcessExitMilliseconds: Double?
        let launchToReturnMilliseconds: Double
        let callToFirstEventMilliseconds: Double?
        let callToAgentMessageCompletedMilliseconds: Double?
        let callToTurnCompletedMilliseconds: Double?
        let callToProcessExitMilliseconds: Double?
        let callToReturnMilliseconds: Double
        let tokenUsage: CodexExecJSONStream.TokenUsage?
        let malformedJSONLineCount: Int
    }

    struct EvaluationResult: Sendable {
        let text: String
        let wasRewritten: Bool
        let metrics: Metrics?
        var failure: String?
    }

    // Same pipe-drain rationale as Claude's processor: macOS pipe
    // buffers are ~64KB; without a concurrent drain a child can block
    // on write and never exit. readabilityHandler fires on a private
    // DispatchQueue so the buffer must be Sendable + thread-safe.
    private final class StreamBuffer: Sendable {
        private let data = Mutex(Data())

        func append(_ newData: Data) {
            guard !newData.isEmpty else { return }
            data.withLock { $0.append(newData) }
        }

        func snapshot() -> Data {
            data.withLock { $0 }
        }
    }

    // Same cancellation-flag rationale as ClaudeCLISpeechProcessor.
    // See that file's ProcessBox doc-comment for why both pre-launch
    // and post-launch checks are needed.
    private final class ProcessBox: @unchecked Sendable {
        let process = Process()
        private let cancelledFlag = Mutex(false)

        var isCancelled: Bool {
            cancelledFlag.withLock { $0 }
        }

        func terminate() {
            cancelledFlag.withLock { $0 = true }
            ChildProcess.terminateThenKill(process)
        }
    }

    private final class ProcessResources: @unchecked Sendable {
        let process: Process
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        let stdoutBuffer: StreamBuffer
        let stderrBuffer: StreamBuffer
        let jsonStream: CodexExecJSONStream?
        let outputFileURL: URL
        let modelInstructionsFileURL: URL?
        private let stdoutReadLock = NSLock()
        private let stderrReadLock = NSLock()
        private let readersFinished = Mutex(false)

        init(
            process: Process,
            stdoutPipe: Pipe,
            stderrPipe: Pipe,
            stdoutBuffer: StreamBuffer,
            stderrBuffer: StreamBuffer,
            jsonStream: CodexExecJSONStream?,
            outputFileURL: URL,
            modelInstructionsFileURL: URL?
        ) {
            self.process = process
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
            self.stdoutBuffer = stdoutBuffer
            self.stderrBuffer = stderrBuffer
            self.jsonStream = jsonStream
            self.outputFileURL = outputFileURL
            self.modelInstructionsFileURL = modelInstructionsFileURL
        }

        func attachReaders() {
            stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                stdoutReadLock.lock()
                defer { stdoutReadLock.unlock() }
                guard !readersFinished.withLock({ $0 }) else { return }
                let data = handle.availableData
                stdoutBuffer.append(data)
                jsonStream?.append(data)
            }
            stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
                guard let self else { return }
                stderrReadLock.lock()
                defer { stderrReadLock.unlock() }
                guard !readersFinished.withLock({ $0 }) else { return }
                stderrBuffer.append(handle.availableData)
            }
        }

        func finishReadingAfterExit() {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            readersFinished.withLock { $0 = true }
            stdoutReadLock.lock()
            let residualOut = Self.drainNonblocking(stdoutPipe.fileHandleForReading)
            stdoutBuffer.append(residualOut)
            jsonStream?.append(residualOut)
            try? stdoutPipe.fileHandleForReading.close()
            stdoutReadLock.unlock()
            stderrReadLock.lock()
            let residualErr = Self.drainNonblocking(stderrPipe.fileHandleForReading)
            stderrBuffer.append(residualErr)
            try? stderrPipe.fileHandleForReading.close()
            stderrReadLock.unlock()
            jsonStream?.finish()
        }

        func detachReadersAndCleanup() {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            cleanupTemporaryFiles()
        }

        func cleanupTemporaryFiles() {
            try? FileManager.default.removeItem(at: outputFileURL)
            if let modelInstructionsFileURL {
                try? FileManager.default.removeItem(at: modelInstructionsFileURL)
            }
        }

        func reapInBackground() {
            let resources = self
            let watchdog = DispatchWorkItem {
                if resources.process.isRunning {
                    CodexCLISpeechProcessor.logger.error(
                        "codex CLI did not exit after terminal JSON event; terminating"
                    )
                    ChildProcess.terminateThenKill(resources.process)
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + 5,
                execute: watchdog
            )
            Task.detached(priority: .utility) {
                resources.process.waitUntilExit()
                watchdog.cancel()
                resources.finishReadingAfterExit()
                if resources.process.terminationStatus != 0 {
                    let stderr = String(
                        data: resources.stderrBuffer.snapshot(),
                        encoding: .utf8
                    ) ?? ""
                    CodexCLISpeechProcessor.logger.error(
                        "codex CLI exited \(resources.process.terminationStatus, privacy: .public) after terminal event: \(stderr, privacy: .public)"
                    )
                }
                resources.cleanupTemporaryFiles()
            }
        }

        private static func drainNonblocking(_ handle: FileHandle) -> Data {
            let descriptor = handle.fileDescriptor
            guard descriptor >= 0 else { return Data() }
            let originalFlags = Darwin.fcntl(descriptor, F_GETFL)
            guard originalFlags >= 0 else { return Data() }
            _ = Darwin.fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK)
            defer { _ = Darwin.fcntl(descriptor, F_SETFL, originalFlags) }

            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let byteCount = buffer.withUnsafeMutableBytes { bytes in
                    Darwin.read(descriptor, bytes.baseAddress, bytes.count)
                }
                if byteCount > 0 {
                    result.append(contentsOf: buffer.prefix(byteCount))
                    continue
                }
                if byteCount < 0 && errno == EINTR { continue }
                break
            }
            return result
        }
    }

    private struct SubprocessResult: Sendable {
        let output: String?
        let metrics: Metrics?
        // Only read when there is no output.
        var failure = "Codex didn't return a rewrite."
    }

    // `shell_tool` alone leaves `view_image`, which reads files too. Codex
    // routes its remaining tools through the code-mode host, so turning that
    // off also stops any a later version adds there. An unknown name makes
    // Codex refuse to start: if a release drops one, every rewrite fails
    // visibly and the name goes.
    private static let disabledFeatures = [
        "shell_tool",
        "view_image",
        "code_mode_host",
        "multi_agent",
        "apps",
        "plugins",
        "hooks",
    ]

    // Mirror of Claude's cap. Oversize messages still risk model-side
    // latency cliffs and token-limit edge cases; lift it only with eval
    // evidence for longer inputs.
    private static let maxInputChars = 8000

    // The shared rubric lives in `SpeechRewriterInstructions`. The
    // shipping path still delivers it as the prompt argument; an eval
    // seam also exercises Codex's documented model_instructions_file,
    // which replaces the generic coding-agent base prompt and makes
    // the source message the entire stdin user request.
    private let instructions: String
    private let model: String
    private let effort: String          // model_reasoning_effort
    private let verbosity: String       // model_verbosity
    private let useFastTier: Bool       // service_tier = "fast" override
    private let instructionDelivery: InstructionDelivery
    private let executionMode: ExecutionMode
    private let timeLimit: TimeInterval?
    // Computed on first use and cached. nil if codex isn't on PATH.
    private let binaryURLProvider: @Sendable () -> URL?

    init(
        instructions: String = SpeechRewriterInstructions.defaultText,
        // Defaults mirror the enums, which record the eval behind each choice.
        model: String = CodexCLIModel.defaultValue.cliArgument,
        effort: String = CodexCLIEffort.defaultValue.cliArgument,
        verbosity: String = CodexCLIVerbosity.defaultValue.cliArgument,
        // Default: off. Fast cut the Luna fixture median by ~21%, but
        // consumes 2.5x ChatGPT-plan credits; Settings exposes that
        // tradeoff as an explicit opt-in.
        useFastTier: Bool = false,
        // Eval seam for the documented model_instructions_file path.
        // Production stays on the established prompt shape until the
        // strict fixture proves the replacement is fidelity-equivalent.
        instructionDelivery: InstructionDelivery = .promptArgument,
        executionMode: ExecutionMode = .jsonEvents,
        // nil = as long as the message's length calls for. Tests pass a short one.
        timeLimit: TimeInterval? = nil,
        binaryLocator: @escaping @Sendable () -> URL? = { CodexCLISpeechProcessor.findCodexBinary() }
    ) {
        self.instructions = instructions
        self.model = model
        self.effort = effort
        self.verbosity = verbosity
        self.useFastTier = useFastTier
        self.instructionDelivery = instructionDelivery
        self.executionMode = executionMode
        self.timeLimit = timeLimit
        self.binaryURLProvider = binaryLocator
    }

    func process(text: String) async -> String {
        await processForEvaluation(text: text).text
    }

    func rewrite(text: String) async -> SpeechRewrite {
        let result = await processForEvaluation(text: text)
        return SpeechRewrite(text: result.text, failure: result.failure)
    }

    // Internal measurement surface used by the hosted eval harness.
    // Production callers continue through SpeechTextProcessor's String-
    // only contract.
    func processForEvaluation(text: String) async -> EvaluationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return EvaluationResult(text: text, wasRewritten: false, metrics: nil)
        }
        guard text.count <= Self.maxInputChars else {
            Self.logger.debug("Skipping CLI rewrite: input too long (\(text.count, privacy: .public) chars)")
            return EvaluationResult(text: text, wasRewritten: false, metrics: nil)
        }

        guard let binaryURL = binaryURLProvider() else {
            Self.logger.debug("codex CLI not found on PATH; passthrough")
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failure: "The codex command wasn't found."
            )
        }

        let callStartUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        let start = CFAbsoluteTimeGetCurrent()
        let result = await runSubprocess(
            binaryURL: binaryURL,
            input: text,
            callStartUptimeNanoseconds: callStartUptimeNanoseconds
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        Self.logger.info(
            "codex CLI rewrite: \(text.count, privacy: .public) chars in \(elapsedMs, format: .fixed(precision: 0), privacy: .public)ms model=\(self.model, privacy: .public) effort=\(self.effort, privacy: .public) verbosity=\(self.verbosity, privacy: .public) fast=\(self.useFastTier, privacy: .public) (\(result.output == nil ? "passthrough" : "rewritten", privacy: .public))"
        )
        return EvaluationResult(
            text: result.output ?? text,
            wasRewritten: result.output != nil,
            metrics: result.metrics,
            failure: result.output == nil ? result.failure : nil
        )
    }

    // MARK: - Subprocess

    private func runSubprocess(
        binaryURL: URL,
        input: String,
        callStartUptimeNanoseconds: UInt64
    ) async -> SubprocessResult {
        let processBox = ProcessBox()
        let timeLimit = timeLimit ?? RewriterCLI.timeLimit(characterCount: input.count, effort: effort)
        let outputFileURL = Self.makeOutputFileURL()
        let modelInstructionsFileURL: URL?

        switch instructionDelivery {
        case .promptArgument:
            modelInstructionsFileURL = nil
        case .modelInstructionsFile:
            let fileURL = Self.makeInstructionsFileURL()
            do {
                try instructions.write(to: fileURL, atomically: true, encoding: .utf8)
                modelInstructionsFileURL = fileURL
            } catch {
                Self.logger.error(
                    "Failed to write Codex model instructions: \(error.localizedDescription, privacy: .public)"
                )
                try? FileManager.default.removeItem(at: outputFileURL)
                return SubprocessResult(output: nil, metrics: nil)
            }
        }

        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                [
                    model,
                    effort,
                    verbosity,
                    useFastTier,
                    instructions,
                    instructionDelivery,
                    executionMode,
                ] in
                await Self.runSubprocessBody(
                    processBox: processBox,
                    binaryURL: binaryURL,
                    input: input,
                    model: model,
                    effort: effort,
                    verbosity: verbosity,
                    useFastTier: useFastTier,
                    instructions: instructions,
                    instructionDelivery: instructionDelivery,
                    executionMode: executionMode,
                    timeLimit: timeLimit,
                    modelInstructionsFileURL: modelInstructionsFileURL,
                    outputFileURL: outputFileURL,
                    callStartUptimeNanoseconds: callStartUptimeNanoseconds
                )
            }.value
        } onCancel: {
            processBox.terminate()
        }
    }

    private static func runSubprocessBody(
        processBox: ProcessBox,
        binaryURL: URL,
        input: String,
        model: String,
        effort: String,
        verbosity: String,
        useFastTier: Bool,
        instructions: String,
        instructionDelivery: InstructionDelivery,
        executionMode: ExecutionMode,
        timeLimit: TimeInterval,
        modelInstructionsFileURL: URL?,
        outputFileURL: URL,
        callStartUptimeNanoseconds: UInt64
    ) async -> SubprocessResult {
        let process = processBox.process
        process.executableURL = binaryURL

        // Build args. Order matches the doc-comment grouping above so
        // diffing the build is straightforward.
        var arguments: [String] = [
            "exec",
            "--model", model,
            "--color", "never",
            "--cd", NSTemporaryDirectory(),
            "--skip-git-repo-check",
            "--ephemeral",
            "--ignore-user-config",
            "--ignore-rules",
            "--sandbox", "read-only",
            "--output-last-message", outputFileURL.path,
            "--effort", effort,
            "--verbosity", verbosity,
            "--reasoning-summary", "none",
            "--web-search", "disabled",
            // -c overrides for behavior not exposed via dedicated flags.
            "-c", "approval_policy=\"never\"",
            "-c", "personality=\"none\"",
            "--no-subagents",
        ]
        arguments += disabledFeatures.flatMap { ["--disable", $0] }
        if executionMode != .outputFileAfterExit {
            arguments.insert("--json", at: 1)
        }
        if useFastTier {
            arguments.append(contentsOf: ["--service-tier", "fast"])
        }
        switch instructionDelivery {
        case .promptArgument:
            // Final positional arg: the rewrite instructions. Codex treats
            // this as a user message; the input-to-rewrite arrives via
            // stdin and lands inside a `<stdin>` block beneath.
            arguments.append(instructions)
        case .modelInstructionsFile:
            guard let modelInstructionsFileURL else {
                Self.logger.error("Codex model-instructions delivery selected without a file")
                try? FileManager.default.removeItem(at: outputFileURL)
                return SubprocessResult(output: nil, metrics: nil)
            }
            arguments.append(contentsOf: [
                "-c",
                "model_instructions_file=\(String(reflecting: modelInstructionsFileURL.path))",
            ])
            // With the speech rubric promoted to model instructions,
            // stdin is the entire user request rather than an appended
            // `<stdin>` block beneath a user-level rubric.
            arguments.append("-")
        }
        process.arguments = arguments

        process.currentDirectoryURL = URL(fileURLWithPath: NSTemporaryDirectory())

        // Inherit env unchanged. Unlike Claude we don't have a
        // TTS_SUBPROCESS marker convention to set.
        process.environment = ProcessInfo.processInfo.environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let stdoutBuffer = StreamBuffer()
        let stderrBuffer = StreamBuffer()
        let jsonStream: CodexExecJSONStream? = switch executionMode {
        case .outputFileAfterExit: nil
        case .jsonEvents, .jsonEventsAndProcessExit: CodexExecJSONStream()
        }
        let resources = ProcessResources(
            process: process,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe,
            stdoutBuffer: stdoutBuffer,
            stderrBuffer: stderrBuffer,
            jsonStream: jsonStream,
            outputFileURL: outputFileURL,
            modelInstructionsFileURL: modelInstructionsFileURL
        )
        resources.attachReaders()
        if let jsonStream {
            // Install before launch. A configuration error can make Codex exit
            // before stdin is written; setting this later would leave the JSON
            // waiter asleep until its full timeout when no terminal event exists.
            process.terminationHandler = { _ in
                jsonStream.signalProcessExit()
            }
        }

        if processBox.isCancelled {
            resources.detachReadersAndCleanup()
            return SubprocessResult(output: nil, metrics: nil)
        }

        let launchUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        do {
            try process.run()
        } catch {
            resources.detachReadersAndCleanup()
            Self.logger.error("Failed to launch codex CLI: \(error.localizedDescription, privacy: .public)")
            return SubprocessResult(output: nil, metrics: nil)
        }

        if processBox.isCancelled {
            processBox.terminate()
            process.waitUntilExit()
            resources.finishReadingAfterExit()
            resources.cleanupTemporaryFiles()
            return SubprocessResult(output: nil, metrics: nil)
        }

        // Pipe input via stdin → Codex appends as `<stdin>` block.
        ChildProcess.throwInsteadOfSigPipe(stdinPipe.fileHandleForWriting)
        do {
            try stdinPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8))
            try stdinPipe.fileHandleForWriting.close()
        } catch {
            Self.logger.error("Failed to write to codex stdin: \(error.localizedDescription, privacy: .public)")
            processBox.terminate()
            process.waitUntilExit()
            resources.finishReadingAfterExit()
            resources.cleanupTemporaryFiles()
            return SubprocessResult(output: nil, metrics: nil)
        }

        switch executionMode {
        case .outputFileAfterExit:
            return Self.finishOutputFileRun(
                processBox: processBox,
                resources: resources,
                timeLimit: timeLimit,
                launchUptimeNanoseconds: launchUptimeNanoseconds,
                callStartUptimeNanoseconds: callStartUptimeNanoseconds
            )
        case .jsonEvents, .jsonEventsAndProcessExit:
            guard let jsonStream else {
                processBox.terminate()
                process.waitUntilExit()
                resources.finishReadingAfterExit()
                resources.cleanupTemporaryFiles()
                return SubprocessResult(output: nil, metrics: nil)
            }
            return Self.finishJSONRun(
                processBox: processBox,
                resources: resources,
                jsonStream: jsonStream,
                timeLimit: timeLimit,
                launchUptimeNanoseconds: launchUptimeNanoseconds,
                callStartUptimeNanoseconds: callStartUptimeNanoseconds,
                allowsEarlyReturn: executionMode == .jsonEvents
            )
        }
    }

    private static func finishOutputFileRun(
        processBox: ProcessBox,
        resources: ProcessResources,
        timeLimit: TimeInterval,
        launchUptimeNanoseconds: UInt64,
        callStartUptimeNanoseconds: UInt64
    ) -> SubprocessResult {
        let process = resources.process
        let timeout = DispatchWorkItem {
            if process.isRunning {
                Self.logger.error("codex CLI exceeded its \(timeLimit)s limit; terminating")
                processBox.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + timeLimit,
            execute: timeout
        )
        process.waitUntilExit()
        timeout.cancel()
        let exitUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        resources.finishReadingAfterExit()
        defer { resources.cleanupTemporaryFiles() }

        guard !processBox.isCancelled,
              process.terminationStatus == 0,
              let output = readOutputFile(resources.outputFileURL) else {
            logProcessFailure(resources)
            return SubprocessResult(output: nil, metrics: nil)
        }

        let returnUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        return SubprocessResult(
            output: output,
            metrics: Metrics(
                completionSource: .outputFileAfterExit,
                launchToFirstEventMilliseconds: nil,
                launchToAgentMessageCompletedMilliseconds: nil,
                launchToTurnCompletedMilliseconds: nil,
                launchToProcessExitMilliseconds: milliseconds(
                    from: launchUptimeNanoseconds,
                    to: exitUptimeNanoseconds
                ),
                launchToReturnMilliseconds: milliseconds(
                    from: launchUptimeNanoseconds,
                    to: returnUptimeNanoseconds
                ),
                callToFirstEventMilliseconds: nil,
                callToAgentMessageCompletedMilliseconds: nil,
                callToTurnCompletedMilliseconds: nil,
                callToProcessExitMilliseconds: optionalMilliseconds(
                    from: callStartUptimeNanoseconds,
                    to: exitUptimeNanoseconds
                ),
                callToReturnMilliseconds: milliseconds(
                    from: callStartUptimeNanoseconds,
                    to: returnUptimeNanoseconds
                ),
                tokenUsage: nil,
                malformedJSONLineCount: 0
            )
        )
    }

    private static func finishJSONRun(
        processBox: ProcessBox,
        resources: ProcessResources,
        jsonStream: CodexExecJSONStream,
        timeLimit: TimeInterval,
        launchUptimeNanoseconds: UInt64,
        callStartUptimeNanoseconds: UInt64,
        allowsEarlyReturn: Bool
    ) -> SubprocessResult {
        let waitResult = jsonStream.wait(timeout: .now() + timeLimit)
        if waitResult == .timedOut {
            Self.logger.error("codex CLI exceeded its \(timeLimit)s limit; terminating")
            processBox.terminate()
        }

        var snapshot = jsonStream.snapshot()
        if !processBox.isCancelled, case let .connectionLost(message) = snapshot.terminal {
            // Left running, it would reconnect eventually and finish a rewrite
            // of a message that has already been spoken.
            ChildProcess.terminateThenKill(resources.process)
            resources.reapInBackground()
            return SubprocessResult(
                output: nil,
                metrics: nil,
                failure: connectionFailureReason(message)
            )
        }
        if !processBox.isCancelled,
           waitResult != .timedOut,
           let terminal = snapshot.terminal,
           resources.process.isRunning,
           allowsEarlyReturn {
            let returnUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
            let metrics = makeJSONMetrics(
                snapshot: snapshot,
                launchUptimeNanoseconds: launchUptimeNanoseconds,
                callStartUptimeNanoseconds: callStartUptimeNanoseconds,
                processExitUptimeNanoseconds: nil,
                returnUptimeNanoseconds: returnUptimeNanoseconds,
                completionSource: .jsonTerminalEvent
            )
            resources.reapInBackground()
            switch terminal {
            case let .completed(message, _):
                return SubprocessResult(output: message, metrics: metrics)
            case let .failed(message):
                if let message {
                    Self.logger.error("codex JSON turn failed: \(message, privacy: .public)")
                }
                return SubprocessResult(
                    output: nil,
                    metrics: metrics,
                    failure: failureReason(fromTurnError: message)
                )
            case let .connectionLost(message):
                return SubprocessResult(
                    output: nil,
                    metrics: metrics,
                    failure: connectionFailureReason(message)
                )
            }
        }

        if resources.process.isRunning {
            if !allowsEarlyReturn,
               waitResult != .timedOut,
               !processBox.isCancelled,
               snapshot.terminal != nil {
                let watchdog = DispatchWorkItem {
                    if resources.process.isRunning {
                        Self.logger.error(
                            "codex CLI did not exit after terminal JSON event; terminating"
                        )
                        ChildProcess.terminateThenKill(resources.process)
                    }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + 5,
                    execute: watchdog
                )
                resources.process.waitUntilExit()
                watchdog.cancel()
            } else {
                ChildProcess.terminateThenKill(resources.process)
            }
        }
        if resources.process.isRunning {
            resources.process.waitUntilExit()
        }
        resources.process.terminationHandler = nil
        let exitUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        resources.finishReadingAfterExit()
        defer { resources.cleanupTemporaryFiles() }
        snapshot = jsonStream.snapshot()

        let returnUptimeNanoseconds = DispatchTime.now().uptimeNanoseconds
        if !processBox.isCancelled,
           waitResult != .timedOut,
           resources.process.terminationStatus == 0,
           case let .completed(message, _) = snapshot.terminal {
            return SubprocessResult(
                output: message,
                metrics: makeJSONMetrics(
                    snapshot: snapshot,
                    launchUptimeNanoseconds: launchUptimeNanoseconds,
                    callStartUptimeNanoseconds: callStartUptimeNanoseconds,
                    processExitUptimeNanoseconds: exitUptimeNanoseconds,
                    returnUptimeNanoseconds: returnUptimeNanoseconds,
                    completionSource: .jsonTerminalEvent
                )
            )
        }

        if case let .failed(message) = snapshot.terminal {
            if let message {
                Self.logger.error("codex JSON turn failed: \(message, privacy: .public)")
            }
            return SubprocessResult(
                output: nil,
                metrics: makeJSONMetrics(
                    snapshot: snapshot,
                    launchUptimeNanoseconds: launchUptimeNanoseconds,
                    callStartUptimeNanoseconds: callStartUptimeNanoseconds,
                    processExitUptimeNanoseconds: exitUptimeNanoseconds,
                    returnUptimeNanoseconds: returnUptimeNanoseconds,
                    completionSource: .jsonTerminalEvent
                ),
                failure: failureReason(fromTurnError: message)
            )
        }

        if !processBox.isCancelled,
           waitResult != .timedOut,
           resources.process.terminationStatus == 0,
           let output = readOutputFile(resources.outputFileURL) {
            return SubprocessResult(
                output: output,
                metrics: makeJSONMetrics(
                    snapshot: snapshot,
                    launchUptimeNanoseconds: launchUptimeNanoseconds,
                    callStartUptimeNanoseconds: callStartUptimeNanoseconds,
                    processExitUptimeNanoseconds: exitUptimeNanoseconds,
                    returnUptimeNanoseconds: returnUptimeNanoseconds,
                    completionSource: .outputFileFallback
                )
            )
        }

        logProcessFailure(resources)
        return SubprocessResult(
            output: nil,
            metrics: nil,
            failure: waitResult == .timedOut
                ? "Codex took too long."
                : "Codex exited without finishing (status \(resources.process.terminationStatus))."
        )
    }

    private static func makeJSONMetrics(
        snapshot: CodexExecJSONStream.Snapshot,
        launchUptimeNanoseconds: UInt64,
        callStartUptimeNanoseconds: UInt64,
        processExitUptimeNanoseconds: UInt64?,
        returnUptimeNanoseconds: UInt64,
        completionSource: Metrics.CompletionSource
    ) -> Metrics {
        let usage: CodexExecJSONStream.TokenUsage? = switch snapshot.terminal {
        case let .completed(_, usage): usage
        case .failed, .connectionLost, nil: nil
        }
        return Metrics(
            completionSource: completionSource,
            launchToFirstEventMilliseconds: optionalMilliseconds(
                from: launchUptimeNanoseconds,
                to: snapshot.firstEventUptimeNanoseconds
            ),
            launchToAgentMessageCompletedMilliseconds: optionalMilliseconds(
                from: launchUptimeNanoseconds,
                to: snapshot.agentMessageCompletedUptimeNanoseconds
            ),
            launchToTurnCompletedMilliseconds: optionalMilliseconds(
                from: launchUptimeNanoseconds,
                to: snapshot.turnCompletedUptimeNanoseconds
            ),
            launchToProcessExitMilliseconds: optionalMilliseconds(
                from: launchUptimeNanoseconds,
                to: processExitUptimeNanoseconds
            ),
            launchToReturnMilliseconds: milliseconds(
                from: launchUptimeNanoseconds,
                to: returnUptimeNanoseconds
            ),
            callToFirstEventMilliseconds: optionalMilliseconds(
                from: callStartUptimeNanoseconds,
                to: snapshot.firstEventUptimeNanoseconds
            ),
            callToAgentMessageCompletedMilliseconds: optionalMilliseconds(
                from: callStartUptimeNanoseconds,
                to: snapshot.agentMessageCompletedUptimeNanoseconds
            ),
            callToTurnCompletedMilliseconds: optionalMilliseconds(
                from: callStartUptimeNanoseconds,
                to: snapshot.turnCompletedUptimeNanoseconds
            ),
            callToProcessExitMilliseconds: optionalMilliseconds(
                from: callStartUptimeNanoseconds,
                to: processExitUptimeNanoseconds
            ),
            callToReturnMilliseconds: milliseconds(
                from: callStartUptimeNanoseconds,
                to: returnUptimeNanoseconds
            ),
            tokenUsage: usage,
            malformedJSONLineCount: snapshot.malformedLineCount
        )
    }

    private static func optionalMilliseconds(from start: UInt64, to end: UInt64?) -> Double? {
        guard let end, end >= start else { return nil }
        return Double(end - start) / 1_000_000
    }

    private static func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        Double(end - start) / 1_000_000
    }

    // `turn.failed` carries either plain text or the API's JSON error body.
    static func failureReason(fromTurnError message: String?) -> String {
        guard let message = message?.trimmedNonEmpty else { return "Codex reported an error." }
        let body = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any]
        let detail = (body?["error"] as? [String: Any])?["message"] as? String
        return RewriterCLI.shortReason(detail ?? message) ?? "Codex reported an error."
    }

    // "Reconnecting... 2/5 (unexpected status 503 Service Unavailable: …, url: …)"
    static func connectionFailureReason(_ message: String?) -> String {
        if message?.contains("waiting for network") == true { return "Codex can’t reach the network." }
        guard let message, let start = message.firstIndex(of: "("), let end = message.lastIndex(of: ")"),
              start < end else { return "Codex lost its connection." }
        let detail = message[message.index(after: start)..<end].components(separatedBy: ", url: ")[0]
        return RewriterCLI.shortReason("Codex lost its connection: \(detail)") ?? "Codex lost its connection."
    }

    private static func readOutputFile(_ url: URL) -> String? {
        guard let outputData = try? Data(contentsOf: url),
              let output = String(data: outputData, encoding: .utf8) else { return nil }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func logProcessFailure(_ resources: ProcessResources) {
        guard resources.process.terminationStatus != 0 else { return }
        let stderr = String(data: resources.stderrBuffer.snapshot(), encoding: .utf8) ?? ""
        let stdout = String(data: resources.stdoutBuffer.snapshot(), encoding: .utf8) ?? ""
        Self.logger.error(
            "codex CLI exited \(resources.process.terminationStatus, privacy: .public): stderr=\(stderr, privacy: .public) stdout=\(stdout, privacy: .public)"
        )
    }

    // MARK: - Tempfile + binary discovery

    private static func makeOutputFileURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("codex-tts-output-\(UUID().uuidString).txt", isDirectory: false)
    }

    private static func makeInstructionsFileURL() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("codex-tts-instructions-\(UUID().uuidString).txt", isDirectory: false)
    }

    // Mirrors ClaudeCLISpeechProcessor.findClaudeBinary's PATH +
    // common-install-locations search. GUI-launched apps don't get
    // the user's shell PATH, so we have to look in the obvious places
    // explicitly.
    static func findCodexBinary() -> URL? {
        let env = ProcessInfo.processInfo.environment
        let fileManager = FileManager.default
        let home = fileManager.homeDirectoryForCurrentUser.path

        var searchDirs: [String] = []
        if let pathVar = env["PATH"] {
            searchDirs.append(contentsOf: pathVar.split(separator: ":").map(String.init))
        }
        searchDirs.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.nix-profile/bin",
            "/etc/profiles/per-user/\(fileManager.displayName(atPath: home))/bin",
            "/run/current-system/sw/bin",
            "/usr/bin", "/bin",
        ])

        var seen = Set<String>()
        for dir in searchDirs where seen.insert(dir).inserted {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent("codex")
            if fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static var isAvailable: Bool {
        findCodexBinary() != nil
    }
}
