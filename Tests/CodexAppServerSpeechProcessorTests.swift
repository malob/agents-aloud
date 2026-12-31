import Foundation
import Testing
@testable import AgentsAloud

struct CodexAppServerSpeechProcessorTests {
    @Test
    func reusesOneServerAcrossFreshIsolatedThreads() async throws {
        let fake = try makeFakeAppServer(behavior: .success)
        defer { fake.cleanup() }

        let processor = CodexAppServerSpeechProcessor(
            binaryLocator: { fake.scriptURL },
            authenticationLocator: { fake.authenticationURL }
        )

        let firstInput = "A [link](https://example.com) and a table."
        let first = await processor.processForEvaluation(text: firstInput)
        let secondInput = "A second message with `code`."
        let second = await processor.processForEvaluation(text: secondInput)
        await processor.shutdown()

        #expect(first.text == "First App Server rewrite.")
        #expect(first.wasRewritten)
        #expect(first.metrics?.serverWasCold == true)
        #expect(first.metrics?.serverInitializationMilliseconds != nil)
        #expect(first.metrics?.tokenUsage == .init(
            inputTokens: 151,
            cachedInputTokens: 120,
            cacheWriteInputTokens: 0,
            outputTokens: 11,
            reasoningOutputTokens: 3,
            totalTokens: 162
        ))
        #expect(first.metrics?.serverCanBeReused == true)
        #expect(first.metrics?.unexpectedNotificationMethods.isEmpty == true)

        #expect(second.text == "Second App Server rewrite.")
        #expect(second.wasRewritten)
        #expect(second.metrics?.serverWasCold == false)
        #expect(second.metrics?.serverInitializationMilliseconds == nil)

        let starts = try String(contentsOf: fake.startsURL, encoding: .utf8)
            .split(separator: "\n")
        #expect(starts.count == 1)

        let requests = try requestObjects(at: fake.requestsURL)
        let threadStarts = requests.filter { $0["method"] as? String == "thread/start" }
        let turnStarts = requests.filter { $0["method"] as? String == "turn/start" }
        #expect(threadStarts.count == 2)
        #expect(turnStarts.count == 2)

        let firstThreadParams = try #require(threadStarts.first?["params"] as? [String: Any])
        #expect(firstThreadParams["baseInstructions"] as? String == SpeechRewriterInstructions.defaultText)
        #expect(firstThreadParams["developerInstructions"] as? String == "")
        #expect(firstThreadParams["ephemeral"] as? Bool == true)
        #expect(firstThreadParams["approvalPolicy"] as? String == "never")
        #expect(firstThreadParams["sandbox"] as? String == "read-only")

        let firstTurnParams = try #require(turnStarts.first?["params"] as? [String: Any])
        let firstTurnInput = try #require(firstTurnParams["input"] as? [[String: Any]])
        let firstTurnText = try #require(firstTurnInput.first?["text"] as? String)
        #expect(firstTurnText == firstInput)
        #expect(!firstTurnText.contains("translate that reply"))

        let secondTurnParams = try #require(turnStarts.last?["params"] as? [String: Any])
        let secondTurnInput = try #require(secondTurnParams["input"] as? [[String: Any]])
        #expect(secondTurnInput.first?["text"] as? String == secondInput)

        let arguments = try String(contentsOf: fake.argumentsURL, encoding: .utf8)
        #expect(arguments.contains("app-server\n--stdio\n--strict-config\n"))
        #expect(arguments.contains("--disable\napps\n"))
        #expect(arguments.contains("--disable\nplugins\n"))
        #expect(arguments.contains("--disable\nremote_plugin\n"))
        #expect(arguments.contains("--disable\nview_image\n"))
        #expect(arguments.contains("-c\ninclude_environment_context=false\n"))
        #expect(arguments.contains("-c\nskills.bundled.enabled=false\n"))
        #expect(arguments.contains("-c\ntools.experimental_request_user_input.enabled=false\n"))
        #expect(arguments.contains("-c\ntools.update_plan.enabled=false\n"))
        #expect(arguments.contains("-c\nmodel_catalog_json=\""))
        #expect(try String(contentsOf: fake.authKindURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines) == "symlink")
    }

    @Test
    func toolAttemptFailsClosedAndTerminatesServer() async throws {
        let fake = try makeFakeAppServer(behavior: .toolAttempt)
        defer { fake.cleanup() }

        let input = "Keep the original if anything unsafe happens."
        let processor = CodexAppServerSpeechProcessor(
            binaryLocator: { fake.scriptURL },
            authenticationLocator: { fake.authenticationURL }
        )

        let result = await processor.processForEvaluation(text: input)
        await processor.shutdown()

        #expect(result.text == input)
        #expect(!result.wasRewritten)
        #expect(result.failureDescription?.contains("commandExecution") == true)
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.exitedURL.path)
        }
    }

    @Test
    func cancellationTerminatesPersistentServerAndReturnsPassthrough() async throws {
        let fake = try makeFakeAppServer(behavior: .hang)
        defer { fake.cleanup() }

        let input = "Cancel this rewrite."
        let processor = CodexAppServerSpeechProcessor(
            binaryLocator: { fake.scriptURL },
            authenticationLocator: { fake.authenticationURL }
        )
        let task = Task {
            await processor.processForEvaluation(text: input)
        }

        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.turnStartedURL.path)
        }
        task.cancel()
        let result = await task.value
        await processor.shutdown()

        #expect(result.text == input)
        #expect(!result.wasRewritten)
        #expect(result.failureDescription?.localizedCaseInsensitiveContains("cancel") == true)
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.exitedURL.path)
        }
    }

    @Test
    func turnCompletionSelectsFinalAnswerRatherThanCommentary() async throws {
        let fake = try makeFakeAppServer(behavior: .commentaryThenFinal)
        defer { fake.cleanup() }

        let processor = CodexAppServerSpeechProcessor(
            binaryLocator: { fake.scriptURL },
            authenticationLocator: { fake.authenticationURL }
        )
        let result = await processor.processForEvaluation(text: "Rewrite this.")
        await processor.shutdown()

        #expect(result.wasRewritten)
        #expect(result.text == "First App Server rewrite.")
        #expect(!result.text.contains("interim commentary"))
    }

    @Test
    func cancellationDuringInitializationTerminatesColdServer() async throws {
        let fake = try makeFakeAppServer(behavior: .startupHang)
        defer { fake.cleanup() }

        let input = "Cancel during startup."
        let processor = CodexAppServerSpeechProcessor(
            binaryLocator: { fake.scriptURL },
            authenticationLocator: { fake.authenticationURL }
        )
        let task = Task {
            await processor.processForEvaluation(text: input)
        }
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.startsURL.path)
        }
        task.cancel()
        let result = await task.value
        await processor.shutdown()

        #expect(result.text == input)
        #expect(!result.wasRewritten)
        #expect(result.failureDescription?.localizedCaseInsensitiveContains("cancel") == true)
        try await waitUntil(timeout: .seconds(3)) {
            FileManager.default.fileExists(atPath: fake.exitedURL.path)
        }
    }

    private enum FakeBehavior: String {
        case success
        case toolAttempt
        case hang
        case commentaryThenFinal
        case startupHang
    }

    private struct FakeAppServer {
        let temporaryDirectory: URL
        let scriptURL: URL
        let authenticationURL: URL
        let argumentsURL: URL
        let requestsURL: URL
        let startsURL: URL
        let authKindURL: URL
        let turnStartedURL: URL
        let exitedURL: URL

        func cleanup() {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    private func makeFakeAppServer(behavior: FakeBehavior) throws -> FakeAppServer {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("CodexAppServerSpeechProcessorTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let scriptURL = directory.appendingPathComponent("fake-codex", isDirectory: false)
        let authenticationURL = directory.appendingPathComponent("auth.json", isDirectory: false)
        let argumentsURL = directory.appendingPathComponent("arguments.txt", isDirectory: false)
        let requestsURL = directory.appendingPathComponent("requests.jsonl", isDirectory: false)
        let startsURL = directory.appendingPathComponent("starts.txt", isDirectory: false)
        let authKindURL = directory.appendingPathComponent("auth-kind.txt", isDirectory: false)
        let turnStartedURL = directory.appendingPathComponent("turn-started", isDirectory: false)
        let exitedURL = directory.appendingPathComponent("exited", isDirectory: false)

        try "{}".write(to: authenticationURL, atomically: true, encoding: .utf8)

        let script = """
        #!/bin/sh
        arguments_file='\(argumentsURL.path)'
        requests_file='\(requestsURL.path)'
        starts_file='\(startsURL.path)'
        auth_kind_file='\(authKindURL.path)'
        turn_started_file='\(turnStartedURL.path)'
        exited_file='\(exitedURL.path)'
        behavior='\(behavior.rawValue)'
        thread_count=0
        model_catalog_path=''

        if [ "$1" = 'debug' ] && [ "$2" = 'models' ] && [ "$3" = '--bundled' ]; then
            /usr/bin/printf '%s\n' '{"models":[{"slug":"\(CodexCLIModel.defaultValue.rawValue)","base_instructions":"coding instructions","model_messages":{},"tool_mode":"code_mode_only","apply_patch_tool_type":"freeform"}]}'
            exit 0
        fi

        # Hang loops below use short sleeps: sh runs this trap only between
        # foreground commands, and the processor SIGKILLs after one second.
        trap '/usr/bin/touch "$exited_file"; exit 0' TERM INT EXIT
        /usr/bin/printf 'started\n' >> "$starts_file"
        for argument in "$@"; do
            /usr/bin/printf '%s\n' "$argument" >> "$arguments_file"
            case "$argument" in
                model_catalog_json=*)
                    model_catalog_path=$(/usr/bin/printf '%s' "$argument" | /usr/bin/sed -e 's/^model_catalog_json="//' -e 's/"$//')
                    ;;
            esac
        done
        if [ -L "$CODEX_HOME/auth.json" ]; then
            /usr/bin/printf 'symlink\n' > "$auth_kind_file"
        else
            /usr/bin/printf 'not-symlink\n' > "$auth_kind_file"
        fi
        current_directory=$(/bin/pwd)

        while IFS= read -r line; do
            /usr/bin/printf '%s\n' "$line" >> "$requests_file"
            request_id=$(/usr/bin/printf '%s' "$line" | /usr/bin/sed -nE 's/.*"id":([0-9]+).*/\\1/p')
            case "$line" in
                *'"method":"initialize"'*)
                    if [ "$behavior" = 'startupHang' ]; then
                        while :; do /bin/sleep 0.05; done
                    fi
                    /usr/bin/printf '{"id":%s,"result":{"userAgent":"Codex Desktop/0.149.1","codexHome":"%s","platformFamily":"unix","platformOs":"macos"}}\n' "$request_id" "$CODEX_HOME"
                    ;;
                *'"method":"initialized"'*)
                    ;;
                *'"method":"config/read"'*)
                    /usr/bin/printf '{"id":%s,"result":{"config":{"openai_base_url":null,"chatgpt_base_url":"https://chatgpt.com/backend-api/","model_providers":{},"mcp_servers":{},"model_catalog_json":"%s"},"layers":[{"name":{"type":"sessionFlags"},"version":"1","config":{"model_catalog_json":"%s"}},{"name":{"type":"user","file":"%s/config.toml"},"version":"1","config":{}},{"name":{"type":"system","file":"/etc/codex/config.toml"},"version":"1","config":{}}],"origins":{}}}\n' "$request_id" "$model_catalog_path" "$model_catalog_path" "$CODEX_HOME"
                    ;;
                *'"method":"configRequirements/read"'*)
                    /usr/bin/printf '{"id":%s,"result":{"requirements":null}}\n' "$request_id"
                    ;;
                *'"method":"skills/list"'*)
                    /usr/bin/printf '{"id":%s,"result":{"data":[{"cwd":"%s","skills":[],"errors":[]}]}}\n' "$request_id" "$current_directory"
                    ;;
                *'"method":"hooks/list"'*)
                    /usr/bin/printf '{"id":%s,"result":{"data":[{"cwd":"%s","hooks":[],"warnings":[],"errors":[]}]}}\n' "$request_id" "$current_directory"
                    ;;
                *'"method":"mcpServerStatus/list"'*)
                    /usr/bin/printf '{"id":%s,"result":{"data":[],"nextCursor":null}}\n' "$request_id"
                    ;;
                *'"method":"account/read"'*)
                    /usr/bin/printf '{"id":%s,"result":{"account":{"type":"chatgpt","email":null,"planType":"plus"},"requiresOpenaiAuth":true}}\n' "$request_id"
                    ;;
                *'"method":"thread/start"'*)
                    thread_count=$((thread_count + 1))
                    /usr/bin/printf '{"method":"thread/started","params":{"thread":{"id":"thread-%s"}}}\n' "$thread_count"
                    /usr/bin/printf '{"id":%s,"result":{"thread":{"id":"thread-%s","sessionId":"session-%s","forkedFromId":null,"parentThreadId":null,"preview":"","modelProvider":"openai","createdAt":0,"updatedAt":0,"status":{"type":"idle"},"ephemeral":true,"path":null,"cwd":"%s","projectId":null,"cliVersion":"0.149.1","source":"appServer","turns":[]},"model":"\(CodexCLIModel.defaultValue.rawValue)","modelProvider":"openai","serviceTier":"default","cwd":"%s","instructionSources":[],"approvalPolicy":"never","approvalsReviewer":"user","sandbox":{"type":"readOnly","networkAccess":false},"reasoningEffort":"low"}}\n' "$request_id" "$thread_count" "$thread_count" "$current_directory" "$current_directory"
                    ;;
                *'"method":"turn/start"'*)
                    /usr/bin/printf '{"id":%s,"result":{"turn":{"id":"turn-%s","status":"inProgress","items":[],"itemsView":"full","error":null,"startedAt":null,"completedAt":null,"durationMs":null}}}\n' "$request_id" "$thread_count"
                    /usr/bin/touch "$turn_started_file"
                    if [ "$behavior" = 'hang' ]; then
                        while :; do /bin/sleep 0.05; done
                    fi
                    /usr/bin/printf '{"method":"turn/started","params":{"threadId":"thread-%s","turn":{"id":"turn-%s","status":"inProgress"}}}\n' "$thread_count" "$thread_count"
                    if [ "$behavior" = 'toolAttempt' ]; then
                        /usr/bin/printf '{"method":"item/started","params":{"threadId":"thread-%s","turnId":"turn-%s","item":{"type":"commandExecution","id":"tool-1"}}}\n' "$thread_count" "$thread_count"
                        while :; do /bin/sleep 0.05; done
                    fi
                    if [ "$thread_count" -eq 1 ]; then
                        message='First App Server rewrite.'
                    else
                        message='Second App Server rewrite.'
                    fi
                    /usr/bin/printf '{"method":"item/started","params":{"threadId":"thread-%s","turnId":"turn-%s","item":{"type":"userMessage","id":"user-1"}}}\n' "$thread_count" "$thread_count"
                    /usr/bin/printf '{"method":"item/agentMessage/delta","params":{"threadId":"thread-%s","turnId":"turn-%s","itemId":"agent-1","delta":"First"}}\n' "$thread_count" "$thread_count"
                    /usr/bin/printf '{"method":"thread/tokenUsage/updated","params":{"threadId":"thread-%s","turnId":"turn-%s","tokenUsage":{"total":{"inputTokens":151,"cachedInputTokens":120,"cacheWriteInputTokens":0,"outputTokens":11,"reasoningOutputTokens":3,"totalTokens":162},"last":{"inputTokens":101,"cachedInputTokens":80,"cacheWriteInputTokens":0,"outputTokens":9,"reasoningOutputTokens":2,"totalTokens":110},"modelContextWindow":1000}}}\n' "$thread_count" "$thread_count"
                    if [ "$behavior" = 'commentaryThenFinal' ]; then
                        /usr/bin/printf '{"method":"item/completed","params":{"threadId":"thread-%s","turnId":"turn-%s","completedAtMs":1,"item":{"type":"agentMessage","id":"commentary-1","text":"Do not return this interim commentary.","phase":"commentary","memoryCitation":null,"delivery":null}}}\n' "$thread_count" "$thread_count"
                    fi
                    /usr/bin/printf '{"method":"item/completed","params":{"threadId":"thread-%s","turnId":"turn-%s","completedAtMs":1,"item":{"type":"agentMessage","id":"agent-1","text":"%s","phase":"final_answer","memoryCitation":null,"delivery":null}}}\n' "$thread_count" "$thread_count" "$message"
                    /usr/bin/printf '{"method":"turn/completed","params":{"threadId":"thread-%s","turn":{"id":"turn-%s","status":"completed","items":[{"type":"agentMessage","id":"agent-1","text":"%s","phase":"final_answer","memoryCitation":null,"delivery":null}],"itemsView":"full","error":null,"startedAt":0,"completedAt":1,"durationMs":1}}}\n' "$thread_count" "$thread_count" "$message"
                    ;;
                *'"method":"thread/unsubscribe"'*)
                    /usr/bin/printf '{"id":%s,"result":{"status":"unsubscribed"}}\n' "$request_id"
                    ;;
            esac
        done
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )

        return FakeAppServer(
            temporaryDirectory: directory,
            scriptURL: scriptURL,
            authenticationURL: authenticationURL,
            argumentsURL: argumentsURL,
            requestsURL: requestsURL,
            startsURL: startsURL,
            authKindURL: authKindURL,
            turnStartedURL: turnStartedURL,
            exitedURL: exitedURL
        )
    }

    private func requestObjects(at url: URL) throws -> [[String: Any]] {
        try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { line in
                let json = try JSONSerialization.jsonObject(with: Data(line.utf8))
                return try #require(json as? [String: Any])
            }
    }

    private func waitUntil(
        timeout: Duration,
        condition: @escaping @Sendable () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                throw TimeoutError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct TimeoutError: Error {}
}
