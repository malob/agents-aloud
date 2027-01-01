import Foundation
import Testing
@testable import AgentsAloud

// An app opened from Finder gets a PATH with little more than /usr/bin on it.
struct CommandSearchPathTests {
    private final class Sandbox {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-path-\(UUID().uuidString)", isDirectory: true)

        init() throws {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func script(_ path: String, _ contents: String) throws -> URL {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try contents.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }

        // Stands in for a login shell: runs `setup`, then the command it was given.
        func shell(_ setup: String, timeout: TimeInterval = 5) throws -> LoginShell {
            let url = try script("shells/\(UUID().uuidString)", """
            #!/bin/sh
            \(setup)
            while [ "$1" != '-c' ]; do shift; done
            eval "$2"
            echo 'logout message'
            """)
            return LoginShell(executableURL: url, environment: ["PATH": "/usr/bin:/bin"], timeout: timeout)
        }

        func searchPath(_ shell: LoginShell?) -> CommandSearchPath {
            CommandSearchPath(inheritedPath: "/usr/bin:/bin", commonDirectories: [], loginShell: shell)
        }
    }

    @Test
    func findsACommandOnlyTheLoginShellKnowsAbout() async throws {
        let sandbox = try Sandbox()
        let tool = try sandbox.script("tools/claude", "#!/bin/sh\n")
        let searchPath = sandbox.searchPath(try sandbox.shell("""
        echo 'Welcome! PATH=/not/this'
        PATH="\(tool.deletingLastPathComponent().path):$PATH"; export PATH
        """))

        #expect(await searchPath.locate("claude")?.path == tool.path)
        #expect(await searchPath.locate("no-such-command") == nil)
    }

    @Test
    func relativeEntriesAreIgnored() async throws {
        let sandbox = try Sandbox()
        // "." and friends would run whatever the current folder holds.
        let shell = try sandbox.shell("PATH='.:bin::~/bin:/opt/real:/usr/bin'; export PATH")
        #expect(await shell.readPath() == ["/opt/real", "/usr/bin"])

        let searchPath = CommandSearchPath(
            inheritedPath: ".:bin::/usr/bin", commonDirectories: ["/opt/common"], loginShell: nil
        )
        #expect(searchPath.directories == ["/usr/bin", "/opt/common"])
        #expect(searchPath.childEnvironment()["PATH"] == "/usr/bin:/opt/common")
    }

    @Test
    func aShellThatHangsIsGivenUp() async throws {
        let sandbox = try Sandbox()
        let processIDURL = sandbox.root.appendingPathComponent("pid")
        // Interactive shells ignore a polite request to stop.
        let shell = try sandbox.shell(
            "trap '' TERM; echo $$ > '\(processIDURL.path)'; while :; do sleep 0.1; done", timeout: 0.5
        )
        let start = ContinuousClock.now
        #expect(await shell.readPath().isEmpty)
        #expect(ContinuousClock.now - start < .seconds(2))

        let processID = try #require(pid_t(try String(contentsOf: processIDURL, encoding: .utf8).trimmed))
        try await waitUntil(timeout: .seconds(3)) { kill(processID, 0) != 0 }
    }

    @Test
    func aCommandInAKnownPlaceNeverWaitsForTheShell() async throws {
        let sandbox = try Sandbox()
        let tools = sandbox.root.appendingPathComponent("tools")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try FileManager.default.copyItem(
            at: URL(fileURLWithPath: "/usr/bin/true"), to: tools.appendingPathComponent("codex")
        )
        let searchPath = CommandSearchPath(
            inheritedPath: "/usr/bin", commonDirectories: [tools.path], loginShell: try sandbox.shell("sleep 4")
        )

        let start = ContinuousClock.now
        #expect(await searchPath.locate("codex") != nil)
        #expect(ContinuousClock.now - start < .seconds(1))
    }

    @Test
    func theShellIsReadOnlyOnce() async throws {
        let sandbox = try Sandbox()
        let logURL = sandbox.root.appendingPathComponent("log")
        let searchPath = sandbox.searchPath(try sandbox.shell("echo run >> '\(logURL.path)'"))

        searchPath.prepare()
        async let first = searchPath.locate("missing")
        async let second = searchPath.locate("missing")
        _ = await (first, second, searchPath.locate("missing"))
        #expect(try String(contentsOf: logURL, encoding: .utf8) == "run\n")
    }

    // npm installs `codex` as a script for an interpreter that is itself only on
    // the login shell's PATH.
    @Test
    func aScriptedCLIFindsItsInterpreter() async throws {
        let sandbox = try Sandbox()
        try sandbox.script("tools/fakenode", "#!/bin/sh\nexec /bin/sh \"$@\"\n")
        try sandbox.script("tools/codex", """
        #!/usr/bin/env fakenode
        cat > /dev/null
        echo '{"type":"item.completed","item":{"type":"agent_message","text":"Codex rewrite."}}'
        echo '{"type":"turn.completed"}'
        """)
        try sandbox.script("tools/claude", "#!/usr/bin/env fakenode\ncat > /dev/null\necho '{\"type\":\"result\",\"is_error\":false,\"result\":\"Claude rewrite.\"}'\n")
        let searchPath = sandbox.searchPath(
            try sandbox.shell("PATH=\"$PATH:\(sandbox.root.path)/tools\"; export PATH")
        )

        let codex = await CodexCLISpeechProcessor(searchPath: searchPath).rewrite(text: "source")
        #expect(codex == SpeechRewrite(text: "Codex rewrite."))
        let claude = await ClaudeCLISpeechProcessor(searchPath: searchPath).rewrite(text: "source")
        #expect(claude == SpeechRewrite(text: "Claude rewrite."))
    }

    // MARK: - Real shells

    private static let fishURL = ["/run/current-system/sw/bin/fish", "/opt/homebrew/bin/fish", "/usr/local/bin/fish"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }
        .map { URL(fileURLWithPath: $0) }

    private func pathFromRealShell(_ executableURL: URL, startupFile: String, _ contents: String) async throws -> [String] {
        let sandbox = try Sandbox()
        try sandbox.script(startupFile, contents)
        return await LoginShell(
            executableURL: executableURL,
            environment: ["HOME": sandbox.root.path, "PATH": "/usr/bin:/bin", "TERM": "dumb"],
            timeout: 10
        ).readPath()
    }

    @Test(arguments: [("/bin/zsh", ".zshrc"), ("/bin/bash", ".bash_profile")])
    func readsPosixShells(shell: String, startupFile: String) async throws {
        let path = try await pathFromRealShell(
            URL(fileURLWithPath: shell),
            startupFile: startupFile,
            "echo noise\nexport PATH=\"/opt/from startup file:$PATH\"\n"
        )
        #expect(path.contains("/opt/from startup file"))
    }

    @Test(.enabled(if: fishURL != nil))
    func readsFish() async throws {
        let path = try await pathFromRealShell(
            try #require(Self.fishURL),
            startupFile: ".config/fish/config.fish",
            "echo noise\nset -gx PATH '/opt/from startup file' $PATH\n"
        )
        #expect(path.contains("/opt/from startup file"))
    }
}
