import Foundation
import Testing
@testable import AgentsAloud

struct CodexCLISpeechProcessorTests {
    @Test
    func defaultInvocationUsesEvaluatedConfigurationAndReturnsRewrite() async throws {
        let fakeCLI = try makeFakeCLI()
        defer { fakeCLI.cleanup() }

        let processor = CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL })
        let input = "A table, a [link](https://example.com), and `code`."

        let output = await processor.process(text: input)

        #expect(output == "Speech-friendly rewrite.")
        #expect(try String(contentsOf: fakeCLI.stdinURL, encoding: .utf8) == input)

        let arguments = try String(contentsOf: fakeCLI.argumentsURL, encoding: .utf8)
        #expect(arguments.contains("--json\n"))
        #expect(arguments.contains("--model\n\(CodexCLIModel.defaultValue.cliArgument)\n"))
        #expect(
            arguments.contains(
                "--effort\n\(CodexCLIEffort.defaultValue.cliArgument)\n"
            )
        )
        #expect(
            arguments.contains(
                "--verbosity\n\(CodexCLIVerbosity.defaultValue.cliArgument)\n"
            )
        )
        #expect(!arguments.contains("--service-tier"))
        #expect(!arguments.contains("model_instructions_file="))

        // A message can quote anything, including instructions, so nothing the
        // model can call may run a command, read a file, or reach the user's
        // connected accounts.
        for feature in ["shell_tool", "view_image", "code_mode_host", "multi_agent", "apps", "plugins", "hooks"] {
            #expect(arguments.contains("--disable\n\(feature)\n"), "\(feature) is still on")
        }
        #expect(arguments.contains("--no-subagents\n"))
        #expect(arguments.contains("--sandbox\nread-only\n"))
    }

    @Test
    func jsonTerminalEventReturnsBeforeProcessExitAndUsesAgentMessage() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .jsonEarlySuccess)
        defer { fakeCLI.cleanup() }

        let processor = CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL })
        let result = await processor.processForEvaluation(text: "Rewrite me.")

        #expect(result.text == "JSON rewrite.")
        #expect(result.metrics?.completionSource == .jsonTerminalEvent)
        #expect(result.metrics?.tokenUsage?.inputTokens == 120)
        #expect(FileManager.default.fileExists(atPath: fakeCLI.startedURL.path))
        #expect(!FileManager.default.fileExists(atPath: fakeCLI.exitedURL.path))

        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fakeCLI.exitedURL.path)
        }
    }

    @Test
    func jsonEvaluationModeRecordsTerminalAndExitFromOneInvocation() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .jsonEarlySuccess)
        defer { fakeCLI.cleanup() }

        let processor = CodexCLISpeechProcessor(
            executionMode: .jsonEventsAndProcessExit,
            binaryLocator: { fakeCLI.scriptURL }
        )
        let result = await processor.processForEvaluation(text: "Rewrite me.")

        #expect(result.text == "JSON rewrite.")
        #expect(result.metrics?.completionSource == .jsonTerminalEvent)
        #expect(FileManager.default.fileExists(atPath: fakeCLI.exitedURL.path))
        let turnCompleted = try #require(result.metrics?.callToTurnCompletedMilliseconds)
        let processExited = try #require(result.metrics?.callToProcessExitMilliseconds)
        #expect(turnCompleted < processExited)
        #expect(processExited - turnCompleted > 700)
        #expect(result.metrics?.callToReturnMilliseconds ?? 0 >= processExited)
    }

    @Test
    func anUnreadableStreamSpeaksTheSourceText() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .malformedJSON)
        defer { fakeCLI.cleanup() }

        let rewrite = await CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL })
            .rewrite(text: "Rewrite me.")

        // The unreadable line may have been the actual answer, so the message
        // next to it can't be trusted.
        #expect(rewrite == SpeechRewrite(text: "Rewrite me.", failure: "Codex’s reply couldn’t be read."))
    }

    @Test
    func rewritesAreNeverWrittenToDisk() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .jsonEarlySuccess)
        defer { fakeCLI.cleanup() }

        _ = await CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL }).process(text: "Rewrite me.")

        let arguments = try String(contentsOf: fakeCLI.argumentsURL, encoding: .utf8)
        #expect(!arguments.contains("--output-last-message"))
    }

    @Test
    func cancellationStopsTheCLI() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .stalled)
        defer { fakeCLI.cleanup() }

        let rewrite = Task {
            await CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL }).process(text: "Source.")
        }
        try await waitUntil { fakeCLI.isRunning }
        rewrite.cancel()
        #expect(await rewrite.value == "Source.")
        #expect(!fakeCLI.isRunning)
    }

    @Test
    func failedTurnDoesNotReturnEarlierAgentItem() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .jsonTurnFailed)
        defer { fakeCLI.cleanup() }

        let input = "Keep this source."
        let processor = CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL })
        let result = await processor.processForEvaluation(text: input)

        #expect(result.text == input)
        #expect(!result.wasRewritten)
        #expect(result.metrics?.completionSource == .jsonTerminalEvent)
        #expect(!FileManager.default.fileExists(atPath: fakeCLI.exitedURL.path))

        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fakeCLI.exitedURL.path)
        }
    }

    @Test
    func fastInvocationOptsIntoFastServiceTier() async throws {
        let fakeCLI = try makeFakeCLI()
        defer { fakeCLI.cleanup() }

        let processor = CodexCLISpeechProcessor(
            useFastTier: true,
            binaryLocator: { fakeCLI.scriptURL }
        )

        let output = await processor.process(text: "Rewrite me.")

        #expect(output == "Speech-friendly rewrite.")
        let arguments = try String(contentsOf: fakeCLI.argumentsURL, encoding: .utf8)
        #expect(arguments.contains("--service-tier\nfast\n"))
    }

    @Test
    func modelInstructionsFilePromotesRubricAndUsesStdinAsUserPrompt() async throws {
        let fakeCLI = try makeFakeCLI()
        defer { fakeCLI.cleanup() }

        let processor = CodexCLISpeechProcessor(
            instructionDelivery: .modelInstructionsFile,
            binaryLocator: { fakeCLI.scriptURL }
        )
        let input = "Rewrite only this source message."

        let output = await processor.process(text: input)

        #expect(output == "Speech-friendly rewrite.")
        #expect(try String(contentsOf: fakeCLI.stdinURL, encoding: .utf8) == input)
        #expect(
            try String(contentsOf: fakeCLI.instructionsCaptureURL, encoding: .utf8)
                == SpeechRewriterInstructions.defaultText
        )

        let arguments = try String(contentsOf: fakeCLI.argumentsURL, encoding: .utf8)
        #expect(arguments.contains("-c\nmodel_instructions_file=\""))
        #expect(arguments.hasSuffix("-\n"))

        let instructionsPath = try String(
            contentsOf: fakeCLI.instructionsPathURL,
            encoding: .utf8
        )
        try await waitUntil { !FileManager.default.fileExists(atPath: instructionsPath) }
    }

    @Test
    func noNetworkFailsAtOnceAndStopsTheCLI() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .waitingForNetwork)
        defer { fakeCLI.cleanup() }

        let start = ContinuousClock.now
        let rewrite = await CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL }).rewrite(text: "Source.")

        #expect(rewrite == SpeechRewrite(text: "Source.", failure: "Codex can’t reach the network."))
        #expect(ContinuousClock.now - start < .seconds(3))
        // Left alone it would reconnect later and finish a rewrite nobody wants.
        try await waitUntil(timeout: .seconds(4)) { !fakeCLI.isRunning }
    }

    // The last event and the exit can arrive in either order.
    @Test
    func aLostConnectionIsReportedEvenIfTheCLIExits() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .connectionLostThenExit)
        defer { fakeCLI.cleanup() }

        for _ in 1...10 {
            let rewrite = await CodexCLISpeechProcessor(binaryLocator: { fakeCLI.scriptURL }).rewrite(text: "Source.")
            #expect(rewrite.failure == "Codex lost its connection: unexpected status 503")
        }
    }

    @Test
    func aStalledRewriteIsGivenUpAtTheTimeLimit() async throws {
        let fakeCLI = try makeFakeCLI(behavior: .stalled)
        defer { fakeCLI.cleanup() }

        let start = ContinuousClock.now
        let rewrite = await CodexCLISpeechProcessor(timeLimit: 0.3, binaryLocator: { fakeCLI.scriptURL })
            .rewrite(text: "Source.")

        #expect(rewrite == SpeechRewrite(text: "Source.", failure: "Codex took too long."))
        #expect(ContinuousClock.now - start < .seconds(3))
        #expect(!fakeCLI.isRunning)
    }

    private struct FakeCLI {
        let temporaryDirectory: URL
        let scriptURL: URL
        let argumentsURL: URL
        let stdinURL: URL
        let instructionsCaptureURL: URL
        let instructionsPathURL: URL
        let startedURL: URL
        let exitedURL: URL
        let processIDURL: URL

        var isRunning: Bool {
            guard let text = try? String(contentsOf: processIDURL, encoding: .utf8),
                  let processID = pid_t(text) else { return false }
            return kill(processID, 0) == 0
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    private enum FakeBehavior {
        case success
        case jsonEarlySuccess
        case malformedJSON
        case jsonTurnFailed
        case waitingForNetwork
        case connectionLostThenExit
        case stalled
    }

    private func makeFakeCLI(behavior: FakeBehavior = .success) throws -> FakeCLI {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("CodexCLISpeechProcessorTests-\(UUID().uuidString)", isDirectory: true)
        let scriptURL = temporaryDirectory.appendingPathComponent("fake-codex.sh")
        let argumentsURL = temporaryDirectory.appendingPathComponent("arguments.txt")
        let stdinURL = temporaryDirectory.appendingPathComponent("stdin.txt")
        let instructionsCaptureURL = temporaryDirectory.appendingPathComponent("instructions.txt")
        let instructionsPathURL = temporaryDirectory.appendingPathComponent("instructions-path.txt")
        let startedURL = temporaryDirectory.appendingPathComponent("started")
        let exitedURL = temporaryDirectory.appendingPathComponent("exited")
        let processIDURL = temporaryDirectory.appendingPathComponent("pid")

        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)

        let behaviorScript: String = switch behavior {
        case .success:
            """
            /usr/bin/printf '%s\\n' '{"type":"item.completed","item":{"type":"agent_message","text":"Speech-friendly rewrite."}}'
            /usr/bin/printf '%s\\n' '{"type":"turn.completed"}'
            """
        case .jsonEarlySuccess:
            """
            /usr/bin/touch '\(startedURL.path)'
            /usr/bin/printf '%s\\n' '{"type":"thread.started","thread_id":"thread-1"}'
            /usr/bin/printf '%s\\n' '{"type":"turn.started"}'
            /usr/bin/printf '%s\\n' '{"type":"item.completed","item":{"id":"item-1","type":"agent_message","text":"JSON rewrite."}}'
            /usr/bin/printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":80,"output_tokens":14,"reasoning_output_tokens":3}}'
            /bin/sleep 1
            /usr/bin/touch '\(exitedURL.path)'
            """
        case .malformedJSON:
            """
            /usr/bin/printf '%s\\n' 'not-json'
            /usr/bin/printf '%s\\n' '{"type":"item.completed","item":{"id":"item-1","type":"agent_message","text":"Untrusted JSON rewrite."}}'
            /usr/bin/printf '%s\\n' '{"type":"turn.completed","usage":{"input_tokens":120,"cached_input_tokens":80,"output_tokens":14,"reasoning_output_tokens":3}}'
            /usr/bin/touch '\(exitedURL.path)'
            """
        case .jsonTurnFailed:
            """
            /usr/bin/touch '\(startedURL.path)'
            /usr/bin/printf '%s\\n' '{"type":"item.completed","item":{"id":"item-1","type":"agent_message","text":"Do not return me."}}'
            /usr/bin/printf '%s\\n' '{"type":"turn.failed","error":{"message":"fixture failure"}}'
            /bin/sleep 1
            /usr/bin/touch '\(exitedURL.path)'
            """
        case .waitingForNetwork:
            """
            /usr/bin/printf '%s\\n' '{"type":"turn.started"}'
            /usr/bin/printf '%s\\n' '{"type":"error","message":"Reconnecting... waiting for network (Connection failed)"}'
            exec /bin/sleep 30
            """
        case .connectionLostThenExit:
            // No newline at the end, so it's parsed only once the CLI is gone.
            """
            /usr/bin/printf '%s' '{"type":"error","message":"Reconnecting... 1/5 (unexpected status 503)"}'
            exit 1
            """
        case .stalled:
            """
            /usr/bin/printf '%s\\n' '{"type":"turn.started"}'
            exec /bin/sleep 30
            """
        }

        let script = """
        #!/bin/sh
        arguments_file='\(argumentsURL.path)'
        stdin_file='\(stdinURL.path)'
        instructions_capture_file='\(instructionsCaptureURL.path)'
        instructions_path_file='\(instructionsPathURL.path)'
        model_instructions_file=''
        /usr/bin/printf '%s' "$$" > '\(processIDURL.path)'

        for argument in "$@"; do
            /usr/bin/printf '%s\n' "$argument" >> "$arguments_file"
            case "$argument" in
                model_instructions_file=*)
                    model_instructions_file=$(/usr/bin/printf '%s' "$argument" | /usr/bin/sed -e 's/^model_instructions_file="//' -e 's/"$//')
                    ;;
            esac
        done

        /bin/cat > "$stdin_file"
        if [ -n "$model_instructions_file" ]; then
            /usr/bin/printf '%s' "$model_instructions_file" > "$instructions_path_file"
            /bin/cp "$model_instructions_file" "$instructions_capture_file"
        fi
        \(behaviorScript)
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )

        return FakeCLI(
            temporaryDirectory: temporaryDirectory,
            scriptURL: scriptURL,
            argumentsURL: argumentsURL,
            stdinURL: stdinURL,
            instructionsCaptureURL: instructionsCaptureURL,
            instructionsPathURL: instructionsPathURL,
            startedURL: startedURL,
            exitedURL: exitedURL,
            processIDURL: processIDURL
        )
    }

    @Test
    func failureReasonsReadAsSentences() {
        let body = #"{"type":"error","status":400,"error":{"message":"The model is not supported."}}"#
        #expect(CodexCLISpeechProcessor.failureReason(fromTurnError: body) == "The model is not supported.")
        #expect(CodexCLISpeechProcessor.failureReason(fromTurnError: "Usage limit reached") == "Usage limit reached")
        #expect(CodexCLISpeechProcessor.failureReason(fromTurnError: nil) == "Codex reported an error.")

        let overloaded = "Reconnecting... 1/5 (unexpected status 503 Service Unavailable: busy, url: https://example.com)"
        #expect(
            CodexCLISpeechProcessor.connectionFailureReason(overloaded)
                == "Codex lost its connection: unexpected status 503 Service Unavailable: busy"
        )
        #expect(CodexCLISpeechProcessor.connectionFailureReason(nil) == "Codex lost its connection.")
    }

    @Test
    func onlyRealFailuresCarryAReason() async {
        let missing = CodexCLISpeechProcessor(binaryLocator: { nil })
        #expect(await missing.rewrite(text: "text").failure != nil)
        // Left alone on purpose, so nothing to report.
        #expect(await missing.rewrite(text: "  ").failure == nil)
        #expect(await missing.rewrite(text: String(repeating: "x", count: 9_000)).failure == nil)

        let exitsWithError = CodexCLISpeechProcessor(binaryLocator: { URL(fileURLWithPath: "/usr/bin/false") })
        let rewrite = await exitsWithError.rewrite(text: "text")
        #expect(rewrite.text == "text")
        #expect(rewrite.failure != nil)
    }
}
