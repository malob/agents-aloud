import Foundation
import Testing
@testable import AgentsAloud

struct ClaudeCLISpeechProcessorTests {

    @Test
    func passthroughWhenBinaryMissing() async throws {
        // Inject a locator that always returns nil (binary not on PATH).
        let processor = ClaudeCLISpeechProcessor(binaryLocator: { nil })
        let input = "Any text with `code` and | tables"

        let output = await processor.process(text: input)

        #expect(output == input)
    }

    @Test
    func passthroughOnEmptyInput() async throws {
        let processor = ClaudeCLISpeechProcessor(binaryLocator: {
            // Should never get this far — short-circuit on empty happens
            // before the binary check.
            URL(fileURLWithPath: "/does/not/exist")
        })

        #expect(await processor.process(text: "") == "")
        #expect(await processor.process(text: "   \n  ") == "   \n  ")
    }

    // Longer than a pipe holds, so this also covers a CLI that reads slowly.
    @Test
    func noMessageIsTooLong() async throws {
        try await withFakeCLI("sleep 0.2; printf '{\"type\":\"result\",\"is_error\":false,\"result\":\"%s\"}' $(wc -c)") { scriptURL in
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL })
                .rewrite(text: String(repeating: "x", count: 200_000))
            #expect(rewrite == SpeechRewrite(text: "200000"))
        }
    }

    @Test
    func aCLIThatNeverReadsALongMessageIsGivenUp() async throws {
        try await withFakeCLI("exec /bin/sleep 30") { scriptURL in
            let start = ContinuousClock.now
            let rewrite = await ClaudeCLISpeechProcessor(timeLimit: 0.3, binaryLocator: { scriptURL })
                .rewrite(text: String(repeating: "x", count: 200_000))
            #expect(rewrite.failure != nil)
            #expect(ContinuousClock.now - start < .seconds(3))
        }
    }

    // Other records come first, and a long answer arrives in pieces.
    @Test
    func theAnswerIsFoundAmongOtherRecords() async throws {
        let body = #"""
        cat > /dev/null
        echo '{"type":"system","subtype":"init"}'
        printf '{"type":"result","is_error":false,'
        sleep 0.1
        echo '"result":"Spoken {like} this."}'
        """#
        try await withFakeCLI(body) { scriptURL in
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: "source")
            #expect(rewrite == SpeechRewrite(text: "Spoken {like} this."))
        }
    }

    @Test
    func aCLIThatStopsTalkingButStaysIsStopped() async throws {
        try await withFakeCLI("cat > /dev/null; exec >/dev/null; exec /bin/sleep 20") { scriptURL in
            let start = ContinuousClock.now
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: "source")
            #expect(rewrite.failure != nil)
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    // The real one takes another third of a second to shut down.
    @Test
    func theAnswerIsUsedBeforeTheCLIExits() async throws {
        try await withFakeCLI(#"cat > /dev/null; echo '{"type":"result","is_error":false,"result":" Spoken. "}'; exec /bin/sleep 20"#) { scriptURL in
            let start = ContinuousClock.now
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: "source")
            #expect(rewrite == SpeechRewrite(text: "Spoken."))
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test
    func cancelledTaskTerminatesSubprocessAndReturnsPassthrough() async throws {
        // Stand-in for a long-running `claude` — a shell script that
        // ignores all arguments and sleeps. Using /bin/sleep directly
        // doesn't work because the processor passes claude-style
        // flags (--print --model …) which sleep rejects with an
        // invalid-argument error, exiting immediately, so the test
        // would pass even if the cancellation plumbing didn't work.
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-cli-cancel-test-\(UUID().uuidString).sh")
        try """
        #!/bin/sh
        # Ignore all args — we're a cancellation-test stand-in for
        # `claude`. Sleep for long enough that only cancellation can
        # end the process before the test's own timeout.
        exec /bin/sleep 30
        """.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let processor = ClaudeCLISpeechProcessor(binaryLocator: { scriptURL })
        let input = "anything non-empty"

        let task = Task {
            await processor.process(text: input)
        }
        // Let the subprocess actually start. Without a real wait the
        // cancellation could land in the pre-launch window, which the
        // ProcessBox.cancelledFlag check also handles — but we want
        // to exercise the in-flight termination path here.
        try await Task.sleep(for: .milliseconds(150))

        let start = ContinuousClock.now
        task.cancel()
        let result = await task.value
        let elapsed = ContinuousClock.now - start

        // If cancellation is wired correctly, SIGTERM reaches the
        // shell's `exec sleep 30` and the process exits within a
        // few hundred ms. If it's broken, the task would block for
        // the full 30s sleep.
        #expect(elapsed < .seconds(2))
        // Subprocess exit → process() returns nil → passthrough.
        #expect(result == input)
    }

    @Test
    func cancelledBeforeLaunchDoesNotHang() async throws {
        // Near-immediate cancellation after the process() call — the
        // detached worker typically hasn't reached process.run() yet.
        // Without ProcessBox.cancelledFlag + the pre-launch check,
        // the worker would launch the subprocess anyway and we'd
        // block on waitUntilExit for the full 30s sleep. The fix
        // closes both the pre-launch window (flag skips launch) and
        // the post-launch race (flag re-check SIGTERMs if we just
        // launched).
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-cli-prelaunch-test-\(UUID().uuidString).sh")
        try """
        #!/bin/sh
        exec /bin/sleep 30
        """.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: scriptURL.path
        )
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let processor = ClaudeCLISpeechProcessor(binaryLocator: { scriptURL })
        let start = ContinuousClock.now
        let task = Task {
            await processor.process(text: "non-empty")
        }
        task.cancel()

        let result = await task.value
        let elapsed = ContinuousClock.now - start

        #expect(elapsed < .seconds(2))
        #expect(result == "non-empty")
    }

    @Test
    func onlyRealFailuresCarryAReason() async {
        let missing = ClaudeCLISpeechProcessor(binaryLocator: { nil })
        #expect(await missing.rewrite(text: "text").failure != nil)
        #expect(await missing.rewrite(text: "  ").failure == nil)

        let exitsWithError = ClaudeCLISpeechProcessor(binaryLocator: { URL(fileURLWithPath: "/usr/bin/false") })
        let rewrite = await exitsWithError.rewrite(text: "text")
        #expect(rewrite.text == "text")
        #expect(rewrite.failure != nil)
    }

    @Test
    func personalConfigurationStaysOutOfRewrites() async throws {
        try await withFakeCLI("cat > /dev/null; printf '%s\\n' \"$@\" > \"$0.arguments\"; echo '{\"type\":\"result\",\"is_error\":false,\"result\":\"ok\"}'") { scriptURL in
            let argumentsURL = scriptURL.appendingPathExtension("arguments")
            defer { try? FileManager.default.removeItem(at: argumentsURL) }
            _ = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).process(text: "source")
            let arguments = try String(contentsOf: argumentsURL, encoding: .utf8).components(separatedBy: "\n")
            for flag in ["--safe-mode", "--strict-mcp-config", "--disable-slash-commands", "--no-session-persistence"] {
                #expect(arguments.contains(flag))
            }
            // Would need an API key instead of the user's subscription.
            #expect(!arguments.contains("--bare"))
        }
    }

    // Claude Code looks into `additionalDirectories` when it starts. One in
    // Documents made macOS ask people to let this app in there.
    @Test
    func onlySignInIsTakenFromTheUsersSettings() async throws {
        let body = #"""
        cat > /dev/null; printf '%s\n' "$@" > "$0.arguments"
        echo '{"type":"result","is_error":false,"result":"'"$HTTPS_PROXY $CLAUDE_CODE_MAX_RETRIES $PATH"'"}'
        """#
        try await withFakeCLI(body) { scriptURL in
            let settingsURL = scriptURL.appendingPathExtension("settings"), argumentsURL = scriptURL.appendingPathExtension("arguments")
            defer { for url in [settingsURL, argumentsURL] { try? FileManager.default.removeItem(at: url) } }
            try #"""
            {"apiKeyHelper": "get-key", "permissions": {"additionalDirectories": ["~/Documents/notes"]}, "hooks": {"Stop": []},
             "env": {"HTTPS_PROXY": "http://proxy:1", "CLAUDE_CODE_MAX_RETRIES": "9", "PATH": "/nowhere", "ANTHROPIC_API_KEY": "secret"}}
            """#.write(to: settingsURL, atomically: true, encoding: .utf8)

            let output = await ClaudeCLISpeechProcessor(settingsURL: settingsURL, binaryLocator: { scriptURL }).process(text: "source")
            #expect(output.hasPrefix("http://proxy:1 1 /"))
            #expect(!output.contains("/nowhere"))

            let arguments = try String(contentsOf: argumentsURL, encoding: .utf8)
            #expect(arguments.contains("--setting-sources\n\n"))
            #expect(arguments.contains("--settings\n{\"apiKeyHelper\":\"get-key\"}\n"))
            #expect(!arguments.contains("Documents"))
            #expect(!arguments.contains("secret"))

            try FileManager.default.removeItem(at: settingsURL)
            _ = await ClaudeCLISpeechProcessor(settingsURL: settingsURL, binaryLocator: { scriptURL }).process(text: "source")
            #expect(try !String(contentsOf: argumentsURL, encoding: .utf8).contains("--settings\n"))
        }
    }

    @Test
    func aFailingServiceIsRetriedOnlyOnce() async throws {
        try await withFakeCLI("cat > /dev/null; echo '{\"type\":\"result\",\"is_error\":false,\"result\":\"retries='$CLAUDE_CODE_MAX_RETRIES'\"}'") { scriptURL in
            let output = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).process(text: "source")
            #expect(output == "retries=1")
        }
    }

    @Test
    func aStalledRewriteIsGivenUpAtTheTimeLimit() async throws {
        try await withFakeCLI("cat > /dev/null; exec /bin/sleep 30") { scriptURL in
            let start = ContinuousClock.now
            let rewrite = await ClaudeCLISpeechProcessor(timeLimit: 0.3, binaryLocator: { scriptURL })
                .rewrite(text: "source")
            #expect(rewrite == SpeechRewrite(text: "source", failure: "Claude took too long."))
            #expect(ContinuousClock.now - start < .seconds(3))
        }
    }

    // Before it gets as far as JSON, it explains itself in plain text.
    @Test(arguments: [
        (
            printed: "Not logged in · Please run /login",
            failure: "Claude says “Not logged in · Please run /login”"
        ),
        (
            printed: "API Error: Can’t reach the API server\n\nMore detail.",
            failure: "Claude says “Can’t reach the API server”"
        ),
        (
            printed: #"{"type":"result","is_error":true,"result":"Usage limit reached","usage":{}}"#,
            failure: "Claude says “Usage limit reached”"
        ),
        (printed: "", failure: "Claude exited with an error (status 3)."),
    ])
    func failuresGiveClaudesOwnReason(printed: String, failure: String) async throws {
        try await withFakeCLI("cat > /dev/null; printf '%s' '\(printed)'; exit 3") { scriptURL in
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: "source")
            #expect(rewrite == SpeechRewrite(text: "source", failure: failure))
        }
    }

    // MARK: - Children that misbehave

    private func withFakeCLI(
        _ body: String,
        _ test: (URL) async throws -> Void
    ) async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli-misbehaving-\(UUID().uuidString).sh")
        try "#!/bin/sh\n\(body)\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }
        try await test(scriptURL)
    }

    @Test
    func grandchildHoldingThePipeDoesNotHoldUpTheRewrite() async throws {
        try await withFakeCLI("cat > /dev/null; sleep 20 & echo Broken; exit 3") { scriptURL in
            let start = ContinuousClock.now
            let rewrite = await ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: "source")
            #expect(rewrite.failure == "Claude says “Broken”")
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test
    func cancellationKillsAChildThatIgnoresTermination() async throws {
        try await withFakeCLI("trap '' TERM; while :; do sleep 0.1; done") { scriptURL in
            let processor = ClaudeCLISpeechProcessor(binaryLocator: { scriptURL })
            let rewrite = Task { await processor.process(text: "source") }
            try await Task.sleep(for: .milliseconds(200))
            let start = ContinuousClock.now
            rewrite.cancel()
            #expect(await rewrite.value == "source")
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test
    func writingToAnExitedChildThrowsInsteadOfKillingTheApp() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        let input = Pipe()
        process.standardInput = input
        try process.run()
        process.waitUntilExit()

        // Without the guard this raises SIGPIPE and ends the test run.
        ChildProcess.throwInsteadOfSigPipe(input.fileHandleForWriting)
        #expect(throws: (any Error).self) {
            try input.fileHandleForWriting.write(contentsOf: Data("late".utf8))
        }
    }
}
