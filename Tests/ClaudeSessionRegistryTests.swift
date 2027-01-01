import Foundation
import Testing
@testable import AgentsAloud

struct ClaudeSessionRegistryTests {
    private func makeRegistryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-RegistryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeEntry(
        in directory: URL,
        pid: Int32,
        sessionID: String,
        entrypoint: String,
        name: String? = nil,
        nameSource: String? = nil,
        hostSessionID: String? = nil,
        status: String? = nil,
        startedAt: Date = Date(),
        fileName: String? = nil
    ) throws {
        var fields = [
            "\"pid\":\(pid)",
            "\"sessionId\":\"\(sessionID)\"",
            "\"cwd\":\"/tmp/project\"",
            "\"startedAt\":\(Int64(startedAt.timeIntervalSince1970 * 1000))",
            "\"kind\":\"interactive\"",
            "\"entrypoint\":\"\(entrypoint)\"",
        ]
        if let name { fields.append("\"name\":\"\(name)\"") }
        if let nameSource { fields.append("\"nameSource\":\"\(nameSource)\"") }
        if let hostSessionID { fields.append("\"hostSessionId\":\"\(hostSessionID)\"") }
        if let status { fields.append("\"status\":\"\(status)\"") }
        let json = "{\(fields.joined(separator: ","))}"
        // Keyed by sessionID, not pid: several fixtures share this test
        // process's pid, and the reader doesn't depend on filenames.
        try json.write(
            to: directory.appendingPathComponent("\(fileName ?? sessionID).json", isDirectory: false),
            atomically: true,
            encoding: .utf8
        )
    }

    // A PID that is genuinely dead: spawn a trivial process, let it
    // exit, and use its identifier. (kill(pid, 0) then fails with
    // ESRCH; the reuse window between exit and assertion is far too
    // small for macOS's sequential PID allocation to wrap.)
    private func deadPID() throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }

    @Test
    func missingDirectoryMeansNothingRunningButAnUnreadableOneThrows() throws {
        let registry = ClaudeSessionRegistry(
            directory: URL(fileURLWithPath: "/var/empty/no-such-registry-\(UUID().uuidString)", isDirectory: true)
        )
        #expect(try registry.loadLiveSessions() == [])

        let directory = try makeRegistryDirectory()
        func setReadable(_ readable: Bool) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: readable ? 0o755 : 0],
                ofItemAtPath: directory.path
            )
        }
        defer {
            try? setReadable(true)
            try? FileManager.default.removeItem(at: directory)
        }
        try setReadable(false)
        #expect(throws: (any Error).self) {
            try ClaudeSessionRegistry(directory: directory).loadLiveSessions()
        }
    }

    @Test
    func emptyDirectoryMeansNothingRunning() throws {
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        #expect(try ClaudeSessionRegistry(directory: directory).loadLiveSessions() == [])
    }

    @Test
    func filtersSDKEntrypointsAndDeadProcesses() throws {
        // The sdk-cli exclusion is load-bearing: this app's own speech
        // rewriter spawns `claude --print` per message, and those runs
        // register with kind "interactive"(!) — only entrypoint
        // distinguishes them. Without the filter the sidebar would
        // flash a phantom session on every rewrite.
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let alivePID = ProcessInfo.processInfo.processIdentifier
        try writeEntry(in: directory, pid: alivePID, sessionID: "terminal", entrypoint: "cli", name: "Named one", status: "busy")
        try writeEntry(in: directory, pid: alivePID, sessionID: "desktop", entrypoint: "claude-desktop", hostSessionID: "local_1")
        // `claude -p` run by a tool inside a desktop session inherits its
        // entrypoint but isn't hosted by the app.
        try writeEntry(in: directory, pid: alivePID, sessionID: "headless-child", entrypoint: "claude-desktop", status: "busy")
        try writeEntry(in: directory, pid: alivePID, sessionID: "rewriter", entrypoint: "sdk-cli")
        try writeEntry(in: directory, pid: try deadPID(), sessionID: "crashed", entrypoint: "cli")

        let sessions = try ClaudeSessionRegistry(directory: directory).loadLiveSessions()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.sessionID, $0) })

        #expect(Set(byID.keys) == ["terminal", "desktop"])
        #expect(byID["terminal"]?.name == "Named one")
        #expect(byID["terminal"]?.activity == .busy)
        #expect(byID["desktop"]?.name == nil)
        #expect(byID["desktop"]?.activity == nil)
    }

    // Claude Code rewrites these files in place, so a read can find one empty.
    // Dropping that session, even for one refresh, ends its Live Speak.
    @Test
    func aFileCaughtMidWriteIsReadAgain() throws {
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("1.json", isDirectory: false)
        try writeEntry(
            in: directory,
            pid: ProcessInfo.processInfo.processIdentifier,
            sessionID: "one",
            entrypoint: "cli",
            fileName: "1"
        )
        let contents = try Data(contentsOf: file)
        try Data().write(to: file)

        let registry = ClaudeSessionRegistry(directory: directory, waitBeforeRereading: { try? contents.write(to: file) })
        #expect(try registry.loadLiveSessions().map(\.sessionID) == ["one"])
    }

    @Test
    func aFileThatStaysUnreadableAffectsOnlyItself() throws {
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid = ProcessInfo.processInfo.processIdentifier
        let registry = ClaudeSessionRegistry(directory: directory, waitBeforeRereading: {})
        func file(_ name: String) -> URL { directory.appendingPathComponent("\(name).json", isDirectory: false) }
        func listed() throws -> [String: LiveClaudeSession.Activity?] {
            Dictionary(uniqueKeysWithValues: try registry.loadLiveSessions().map { ($0.sessionID, $0.activity) })
        }

        try Data("{".utf8).write(to: file("never-readable"))
        try writeEntry(in: directory, pid: pid, sessionID: "breaks", entrypoint: "cli", status: "busy")
        try writeEntry(in: directory, pid: pid, sessionID: "fine", entrypoint: "cli", status: "busy")
        #expect(try listed() == ["breaks": .busy, "fine": .busy])

        // The rest of the list keeps moving while one file is stuck.
        try Data("{".utf8).write(to: file("breaks"))
        try writeEntry(in: directory, pid: pid, sessionID: "fine", entrypoint: "cli", status: "idle")
        try writeEntry(in: directory, pid: pid, sessionID: "new", entrypoint: "cli")
        for _ in 0..<2 {
            #expect(try listed() == ["breaks": .busy, "fine": .idle, "new": nil])
        }

        try FileManager.default.removeItem(at: file("breaks"))
        #expect(try listed() == ["fine": .idle, "new": nil])
        try Data("{".utf8).write(to: file("breaks"))
        #expect(try listed() == ["fine": .idle, "new": nil])
    }

    @Test
    func anUnreadableEntryGoesAwayWithItsProcess() throws {
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let registry = ClaudeSessionRegistry(directory: directory, waitBeforeRereading: {})
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()

        try writeEntry(in: directory, pid: process.processIdentifier, sessionID: "one", entrypoint: "cli")
        #expect(try registry.loadLiveSessions().count == 1)
        try Data().write(to: directory.appendingPathComponent("one.json", isDirectory: false))
        #expect(try registry.loadLiveSessions().count == 1)
        process.terminate()
        process.waitUntilExit()
        #expect(try registry.loadLiveSessions() == [])
    }

    @Test
    func derivedNamesAreDroppedSoTranscriptTitlesWin() throws {
        // Since CLI 2.1.19x the registry auto-populates `name` with a
        // directory slug ("malos-23") tagged nameSource "derived" for
        // sessions the user never named. Surfacing those would shadow
        // the richer transcript ai-title, so only names that encode
        // user intent survive: explicit /name entries (no nameSource
        // field) and any unknown future source marker.
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }

        let alivePID = ProcessInfo.processInfo.processIdentifier
        try writeEntry(in: directory, pid: alivePID, sessionID: "derived", entrypoint: "cli", name: "malos-23", nameSource: "derived")
        try writeEntry(in: directory, pid: alivePID, sessionID: "explicit", entrypoint: "cli", name: "AI Summit co-sponsors")
        try writeEntry(in: directory, pid: alivePID, sessionID: "future-source", entrypoint: "cli", name: "Renamed", nameSource: "user")

        let sessions = try ClaudeSessionRegistry(directory: directory).loadLiveSessions()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.sessionID, $0) })

        #expect(byID["derived"]?.name == nil)
        #expect(byID["explicit"]?.name == "AI Summit co-sponsors")
        #expect(byID["future-source"]?.name == "Renamed")
    }

    @Test
    func sessionOpenInTwoTerminalsIsListedOnce() throws {
        let directory = try makeRegistryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pid = ProcessInfo.processInfo.processIdentifier
        let earlier = Date(timeIntervalSince1970: 1_000), later = Date(timeIntervalSince1970: 2_000)

        try writeEntry(in: directory, pid: pid, sessionID: "one-busy", entrypoint: "cli", status: "busy", startedAt: earlier, fileName: "1")
        try writeEntry(in: directory, pid: pid, sessionID: "one-busy", entrypoint: "cli", status: "idle", startedAt: later, fileName: "2")
        try writeEntry(in: directory, pid: pid, sessionID: "both-idle", entrypoint: "cli", status: "idle", startedAt: earlier, fileName: "3")
        try writeEntry(in: directory, pid: pid, sessionID: "both-idle", entrypoint: "cli", status: "idle", startedAt: later, fileName: "4")

        let sessions = try ClaudeSessionRegistry(directory: directory).loadLiveSessions()
        #expect(sessions.map(\.sessionID).sorted() == ["both-idle", "one-busy"])
        #expect(sessions.first { $0.sessionID == "one-busy" }?.activity == .busy)
        #expect(sessions.first { $0.sessionID == "both-idle" }?.startedAt == later)
    }

    @Test
    func projectDirectoryNameReplacesAllNonAlphanumerics() {
        // Verified against real ~/.claude/projects entries: dots and
        // underscores become dashes, not just slashes — /.config
        // produces the double dash.
        #expect(
            ClaudeSessionRegistry.projectDirectoryName(forCWD: "/Users/malo/.config/nix-config")
                == "-Users-malo--config-nix-config"
        )
        #expect(
            ClaudeSessionRegistry.projectDirectoryName(forCWD: "/private/var/folders/tl/abc_def/T")
                == "-private-var-folders-tl-abc-def-T"
        )
    }
}
