import Foundation
import SQLite3
import Testing
@testable import AgentsAloud

@MainActor
private final class FakeTranscriptFileWatcher: TranscriptFileWatching {
    private var onChange: (@MainActor @Sendable () -> Void)?
    private var onFailure: (@MainActor @Sendable (TranscriptFileWatcherError) -> Void)?
    private(set) var startCount = 0

    func startWatching(
        fileURL: URL,
        onChange: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor @Sendable (TranscriptFileWatcherError) -> Void
    ) {
        startCount += 1
        self.onChange = onChange
        self.onFailure = onFailure
    }

    func stop() {
        onChange = nil
        onFailure = nil
    }

    func emitChange() {
        onChange?()
    }

    func emitFailure(_ error: TranscriptFileWatcherError) {
        onFailure?(error)
    }
}

@MainActor
private final class LiveSpeakToastPresenterSpy: LiveSpeakToastPresenting {
    private(set) var presentedSessions: [SessionSummary] = []
    private(set) var turnOffActions: [@MainActor () -> Void] = []

    func presentAutoEnabledToast(
        for session: SessionSummary,
        onTurnOff: @escaping @MainActor () -> Void
    ) {
        presentedSessions.append(session)
        turnOffActions.append(onTurnOff)
    }

    private(set) var rewriteFailures: [String] = []
    func presentRewriteFailureToast(reason: String) {
        rewriteFailures.append(reason)
    }

    // Only the latest state matters for assertions — the model pushes
    // on every queue change, so a full history would be mostly noise.
    private(set) var suspendedSpeechState: SuspendedSpeechState?
    private(set) var resumeAction: (@MainActor () -> Void)?

    func updateSuspendedSpeech(
        _ state: SuspendedSpeechState?,
        onResume: @escaping @MainActor () -> Void,
        onClear: @escaping @MainActor () -> Void
    ) {
        suspendedSpeechState = state
        resumeAction = onResume
    }
}

// Claude sessions come from the live-session registry, so a test lists the ones
// it wants, each running in the test's own process. Every test needs a registry
// of its own: the default one holds the dev machine's real sessions.
private func makeLiveSessionRegistry(in root: URL, running sessionIDs: [String] = []) throws -> ClaudeSessionRegistry {
    let registry = ClaudeSessionRegistry(directory: root.appendingPathComponent("registry", isDirectory: true))
    try FileManager.default.createDirectory(at: registry.directory, withIntermediateDirectories: true)
    for sessionID in sessionIDs {
        try registry.start(sessionID)
    }
    return registry
}

private extension ClaudeSessionRegistry {
    func start(_ sessionID: String) throws {
        let entry: [String: Any] = [
            "pid": ProcessInfo.processInfo.processIdentifier,
            "sessionId": sessionID,
            "cwd": "/tmp/demo-project",
            "startedAt": Int64(Date().timeIntervalSince1970 * 1000),
            "entrypoint": "cli",
        ]
        try JSONSerialization.data(withJSONObject: entry).write(to: entryURL(sessionID))
    }

    func end(_ sessionID: String) throws {
        try FileManager.default.removeItem(at: entryURL(sessionID))
    }

    private func entryURL(_ sessionID: String) -> URL {
        directory.appendingPathComponent("\(sessionID).json", isDirectory: false)
    }
}

// A CodexStorageService whose database doesn't exist, so it has no
// sessions. Without overriding `threadDatabase`, tests that call .start()
// would read the dev machine's real ~/.codex/state_5.sqlite.
@MainActor
private func sandboxedCodexStorageService() -> CodexStorageService {
    let nonexistentDB = URL(fileURLWithPath: "/var/empty/codex-tests-no-db-\(UUID().uuidString).sqlite", isDirectory: false)
    return CodexStorageService(
        threadDatabase: CodexThreadDatabase(path: nonexistentDB)
    )
}

private enum TestDatabaseError: Error {
    case setupFailed(String)
}

// Minimal Codex state DB containing ordinary threads, so a test can
// make the Codex source produce sidebar sessions without any rollout
// JSONL on disk. Schema mirrors the fixture in
// CodexThreadDatabaseTests (current schema, migration 51).
private func makeCodexStateDatabase(
    at url: URL,
    threads: [(id: String, updatedAt: Date)]
) throws {
    var db: OpaquePointer?
    guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
        sqlite3_close_v2(db)
        throw TestDatabaseError.setupFailed("sqlite3_open failed for \(url.path)")
    }
    defer { sqlite3_close_v2(db) }

    let rows = threads.map { thread -> String in
        let updatedSeconds = Int64(thread.updatedAt.timeIntervalSince1970)
        return """
        (
            '\(thread.id)',
            '/tmp/rollout-\(thread.id).jsonl',
            '/tmp/project',
            'Codex thread \(thread.id)',
            'Build the thing',
            'Build the thing',
            \(updatedSeconds),
            \(updatedSeconds * 1000),
            0,
            NULL,
            NULL,
            'vscode'
        )
        """
    }
    let sql = """
    CREATE TABLE _sqlx_migrations (version INTEGER NOT NULL PRIMARY KEY);
    INSERT INTO _sqlx_migrations (version) VALUES (51);

    CREATE TABLE threads (
        id TEXT PRIMARY KEY,
        rollout_path TEXT NOT NULL,
        cwd TEXT NOT NULL,
        name TEXT,
        title TEXT NOT NULL,
        first_user_message TEXT NOT NULL,
        updated_at INTEGER NOT NULL,
        updated_at_ms INTEGER,
        archived INTEGER NOT NULL DEFAULT 0,
        agent_nickname TEXT,
        agent_role TEXT,
        source TEXT NOT NULL,
        originator TEXT
    );

    INSERT INTO threads (
        id, rollout_path, cwd, name, title, first_user_message,
        updated_at, updated_at_ms, archived, agent_nickname, agent_role, source
    ) VALUES \(rows.joined(separator: ",\n"));
    """
    var errorMessage: UnsafeMutablePointer<CChar>?
    guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
        let message = errorMessage.map { String(cString: $0) } ?? "sqlite3_exec failed"
        sqlite3_free(errorMessage)
        throw TestDatabaseError.setupFailed(message)
    }
}

@MainActor
private struct TestAppModelFixture {
    let model: AppModel
    let watcher: FakeTranscriptFileWatcher
    let liveReadWatcher: FakeTranscriptFileWatcher
    // Single fake driver wired as systemVoiceDriver — the new default
    // backend after AVSpeech was removed. Tests that previously
    // asserted against `avDriver` now read from this same driver
    // (since `.systemVoice` is the default backend, all playback
    // routes here unless a test explicitly switches to ElevenLabs).
    let fakeDriver: FakeSpeechBackendDriver
    let projectsRoot: URL
    let registry: ClaudeSessionRegistry
    let temporaryRoot: URL
    let userDefaults: UserDefaults

    func cleanup() {
        try? FileManager.default.removeItem(at: temporaryRoot)
    }

    func setRegistryReadable(_ readable: Bool) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: readable ? 0o755 : 0],
            ofItemAtPath: registry.directory.path
        )
    }
}

// A fully-wired AppModel with test-scoped temp dirs, fake watchers, fake speech
// drivers, and unique UserDefaults + Keychain services so parallel tests don't
// collide. Every transcript given belongs to a running session.
@MainActor
private func makeTestAppModel(
    transcripts: [String: String] = [:],
    configureUserDefaults: (UserDefaults) -> Void = { _ in },
    speechTextProcessor: any SpeechTextProcessor = PassthroughSpeechProcessor()
) throws -> TestAppModelFixture {
    let fileManager = FileManager.default
    let temporaryRoot = fileManager.temporaryDirectory
        .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
    let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
    let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
    try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

    for (name, contents) in transcripts {
        let transcriptURL = projectDirectory.appendingPathComponent(name, isDirectory: false)
        try contents.write(to: transcriptURL, atomically: true, encoding: .utf8)
    }
    let registry = try makeLiveSessionRegistry(
        in: temporaryRoot,
        running: transcripts.keys.map { String($0.dropLast(".jsonl".count)) }
    )

    let userDefaults = InMemoryUserDefaults()
    configureUserDefaults(userDefaults)
    let watcher = FakeTranscriptFileWatcher()
    let liveReadWatcher = FakeTranscriptFileWatcher()
    let fakeDriver = FakeSpeechBackendDriver(
        availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
    )
    let speechController = SpeechController(
        systemVoiceDriver: fakeDriver
    )
    // Not created here, so there are no Codex sessions; without the
    // override, tests would read the dev machine's ~/.codex/state_5.sqlite.
    let codexDBPath = temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)

    let model = AppModel(
        storageService: ClaudeStorageService(projectsRoot: projectsRoot),
        codexStorageService: CodexStorageService(
            threadDatabase: CodexThreadDatabase(path: codexDBPath)
        ),
        speechController: speechController,
        userDefaults: userDefaults,
        selectedTranscriptWatcher: watcher,
        liveReadWatcherFactory: { liveReadWatcher },
        liveSessionRegistry: registry,
        registryWatcher: FakeTranscriptFileWatcher(),
        keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)"),
        speechTextProcessor: speechTextProcessor
    )

    return TestAppModelFixture(
        model: model,
        watcher: watcher,
        liveReadWatcher: liveReadWatcher,
        fakeDriver: fakeDriver,
        projectsRoot: projectsRoot,
        registry: registry,
        temporaryRoot: temporaryRoot,
        userDefaults: userDefaults
    )
}

private let fourMessageTranscript = """
{"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-1","cwd":"/Users/malo/Code/demo-project","message":{"role":"user","content":"First question."}}
{"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Reply one."}]}}
{"type":"user","origin":{"kind":"human"},"uuid":"user-2","timestamp":"2026-04-17T17:00:02Z","sessionId":"session-1","message":{"role":"user","content":"Second question."}}
{"type":"assistant","uuid":"assistant-2","timestamp":"2026-04-17T17:00:03Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Reply two."}]}}

"""

struct AppModelTests {
    @Test
    @MainActor
    func transcriptFailurePreservesLastKnownMessages() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        let watcher = FakeTranscriptFileWatcher()
        let userDefaults = InMemoryUserDefaults()

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        // Pass a test-scoped Keychain service so AppModel.init doesn't
        // read from the real app's Keychain item. Without this, every
        // `swift test` run prompts "swiftpm-testing-helper wants to
        // access me.malob.agentsaloud" because the test binary's
        // identity doesn't match the real app's ACL.
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: watcher,
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        let firstSession = try #require(model.sessions.first)
        model.selectedSessionID = firstSession.id

        // Wait for the async refreshTranscript kicked off by selectedSessionID.didSet.
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).count == 2 }

        let selectedSessionID = try #require(model.selectedSessionID)
        let originalMessages = model.transcriptState.messages(for: selectedSessionID)

        try fileManager.removeItem(at: transcriptURL)
        watcher.emitChange()

        // Wait for the file-read error to propagate into .failed state.
        try await waitUntil {
            model.transcriptState.errorMessage(for: selectedSessionID) != nil
        }

        #expect(model.transcriptState.messages(for: selectedSessionID) == originalMessages)
        #expect(model.transcriptState.errorMessage(for: selectedSessionID)?.contains("Unable to load transcript") == true)
        #expect(model.errorMessage == nil)
    }

    @Test
    @MainActor
    func newSessionWithNoTranscriptFileShowsEmptyNotError() async throws {
        // A live session can be listed (from the registry) before its
        // JSONL exists — started but no message sent yet. Selecting it
        // must read as an empty session, NOT a load error or banner.
        // (Contrast transcriptFailurePreservesLastKnownMessages: there a
        // file vanished AFTER content loaded, so the error is kept.)
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        let userDefaults = InMemoryUserDefaults()

        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try initialTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()
        let session = try #require(model.sessions.first)

        // Delete the file BEFORE selecting: the session is listed but has
        // no transcript on disk and nothing was ever loaded — exactly the
        // "started, no message yet" shape.
        try fileManager.removeItem(at: transcriptURL)
        model.selectedSessionID = session.id

        try await waitUntil {
            if case let .loaded(sid, _) = model.transcriptState { return sid == session.id }
            return false
        }
        #expect(model.transcriptState.messages(for: session.id).isEmpty)
        #expect(model.transcriptState.errorMessage(for: session.id) == nil)
        #expect(model.errorMessage == nil)
    }

    // MARK: - Session load failures

    private func makeUnreadableFolder(in parent: URL) throws -> URL {
        let folder = parent.appendingPathComponent("unreadable-registry", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0]
        )
        return folder
    }

    @Test
    @MainActor
    func havingNeitherAgentInstalledIsNotAnError() async throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }
        try FileManager.default.removeItem(at: fixture.projectsRoot)
        try FileManager.default.removeItem(at: fixture.registry.directory)

        await fixture.model.start()

        #expect(fixture.model.sessionsState == .loaded([]))
        #expect(fixture.model.errorMessage == nil)
    }

    @Test
    @MainActor
    func sessionLoadFailureWithEmptySidebarReportsFailingSource() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        // Unreadable, so the Claude side throws, while the sandboxed
        // Codex service returns [].
        let registryDirectory = try makeUnreadableFolder(in: temporaryRoot)
        let userDefaults = InMemoryUserDefaults()
        defer {
            // A folder that can't be read can't be deleted either.
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: registryDirectory.path)
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: temporaryRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.isEmpty)
        let message = try #require(model.errorMessage)
        #expect(message.contains("Unable to load sessions"))
        #expect(message.contains("Claude:"))
    }

    @Test
    @MainActor
    func singleSourceFailureKeepsSurvivingSourcesSessions() async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        // Claude's session registry is unreadable → that source throws.
        // Codex serves one thread from its state DB → the sidebar
        // should show it, and the Claude failure stays log-only.
        let registryDirectory = try makeUnreadableFolder(in: temporaryRoot)
        let codexDBPath = temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)
        try makeCodexStateDatabase(at: codexDBPath, threads: [(id: "codex-thread-1", updatedAt: Date())])
        let userDefaults = InMemoryUserDefaults()
        defer {
            // A folder that can't be read can't be deleted either.
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: registryDirectory.path)
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: temporaryRoot),
            codexStorageService: CodexStorageService(
                threadDatabase: CodexThreadDatabase(path: codexDBPath)
            ),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.map(\.id) == ["codex-thread-1"])
        #expect(model.sessions.first?.source == .codex)
        #expect(model.errorMessage == nil)
    }

    @Test
    @MainActor
    func unreadableCodexDatabaseKeepsItsSessions() async throws {
        let fileManager = FileManager.default
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }
        let codexDBPath = fixture.temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)
        try makeCodexStateDatabase(at: codexDBPath, threads: [(id: "codex-thread-1", updatedAt: Date())])
        await fixture.model.start()
        #expect(fixture.model.sessions.map(\.id) == ["codex-thread-1"])

        try fileManager.removeItem(at: codexDBPath)
        try Data("not a database".utf8).write(to: codexDBPath)
        await fixture.model.refreshSessions()
        #expect(fixture.model.sessions.map(\.id) == ["codex-thread-1"])
    }

    @Test
    @MainActor
    func unreadableRegistryKeepsItsSessions() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        await fixture.model.start()
        let sessions = fixture.model.sessions
        #expect(sessions.map(\.id) == ["session-1"])

        try fixture.setRegistryReadable(false)
        defer { try? fixture.setRegistryReadable(true) }
        await fixture.model.refreshSessions()
        #expect(fixture.model.sessions == sessions)
    }

    @Test
    @MainActor
    func interruptedClaudeLoadKeepsSessionsAndLiveSpeakChoices() async throws {
        // Two ways a Claude load used to fail while Codex still produced a
        // row: the refresh was cancelled mid-read, and one transcript was
        // unreadable. Either one dropped every Claude session, and the next
        // pass auto-enabled Live Speak on them as "new".
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }
        let cwd = "/Users/demo/project"
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent(
            ClaudeSessionRegistry.projectDirectoryName(forCWD: cwd),
            isDirectory: true
        )
        let registryDirectory = temporaryRoot.appendingPathComponent("registry", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: registryDirectory, withIntermediateDirectories: true)
        let transcriptURL = projectDirectory.appendingPathComponent("live-session.jsonl", isDirectory: false)
        try fourMessageTranscript
            .replacingOccurrences(of: "session-1", with: "live-session")
            .write(to: transcriptURL, atomically: true, encoding: .utf8)
        let pid = ProcessInfo.processInfo.processIdentifier
        try "{\"pid\":\(pid),\"sessionId\":\"live-session\",\"cwd\":\"\(cwd)\",\"startedAt\":\(Int64(Date().timeIntervalSince1970 * 1000)),\"kind\":\"interactive\",\"entrypoint\":\"cli\",\"status\":\"busy\"}"
            .write(to: registryDirectory.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        let codexDBPath = temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)
        try makeCodexStateDatabase(at: codexDBPath, threads: [(id: "codex-thread-1", updatedAt: Date())])

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: CodexStorageService(
                threadDatabase: CodexThreadDatabase(path: codexDBPath)
            ),
            speechController: SpeechController(systemVoiceDriver: FakeSpeechBackendDriver()),
            userDefaults: InMemoryUserDefaults(),
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveReadWatcherFactory: { FakeTranscriptFileWatcher() },
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        let spy = LiveSpeakToastPresenterSpy()
        model.toastPresenter = spy
        model.autoLiveSpeakNewSessions = true
        await model.start()
        let everySession: Set<String> = ["live-session", "codex-thread-1"]
        #expect(Set(model.sessions.map(\.id)) == everySession)

        // A new mtime forces a real read instead of a summary-cache hit.
        for offset in 1...3 {
            try fileManager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(Double(offset))],
                ofItemAtPath: transcriptURL.path
            )
            let refresh = Task { await model.refreshSessions() }
            refresh.cancel()
            await refresh.value
            #expect(Set(model.sessions.map(\.id)) == everySession)
        }

        try fileManager.setAttributes(
            [.modificationDate: Date().addingTimeInterval(10), .posixPermissions: 0],
            ofItemAtPath: transcriptURL.path
        )
        await model.refreshSessions()
        #expect(Set(model.sessions.map(\.id)) == everySession)

        try fileManager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: transcriptURL.path)
        await model.refreshSessions()
        #expect(Set(model.sessions.map(\.id)) == everySession)
        #expect(model.liveReadSessionIDs.isEmpty)
        #expect(spy.presentedSessions.isEmpty)
    }

    // MARK: - Live-session registry

    @Test
    @MainActor
    func sidebarShowsOnlyLiveClaudeSessionsWhenRegistryPresent() async throws {
        // Two recent transcripts on disk, but only one has a running
        // process in the registry. Live-only: the dead one must not
        // appear, however fresh its mtime; the live one carries the
        // registry's name and busy status.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        // Live session's project dir uses the real munged-cwd naming so
        // the exact-path construction (not just the fallback sweep) is
        // exercised.
        let liveCWD = "/Users/malo/Code/demo-project"
        let liveProjectDirectory = projectsRoot.appendingPathComponent(
            ClaudeSessionRegistry.projectDirectoryName(forCWD: liveCWD),
            isDirectory: true
        )
        let deadProjectDirectory = projectsRoot.appendingPathComponent("other-project", isDirectory: true)
        try fileManager.createDirectory(at: liveProjectDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: deadProjectDirectory, withIntermediateDirectories: true)
        try fourMessageTranscript
            .replacingOccurrences(of: "session-1", with: "live-session")
            .write(to: liveProjectDirectory.appendingPathComponent("live-session.jsonl"), atomically: true, encoding: .utf8)
        try fourMessageTranscript
            .replacingOccurrences(of: "session-1", with: "dead-session")
            .write(to: deadProjectDirectory.appendingPathComponent("dead-session.jsonl"), atomically: true, encoding: .utf8)

        let registryDirectory = temporaryRoot.appendingPathComponent("registry", isDirectory: true)
        try fileManager.createDirectory(at: registryDirectory, withIntermediateDirectories: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        let entry = "{\"pid\":\(pid),\"sessionId\":\"live-session\",\"cwd\":\"\(liveCWD)\",\"startedAt\":\(Int64(Date().timeIntervalSince1970 * 1000)),\"kind\":\"interactive\",\"entrypoint\":\"cli\",\"name\":\"Registry name wins\",\"status\":\"busy\"}"
        try entry.write(to: registryDirectory.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.map(\.id) == ["live-session"])
        #expect(model.sessions.first?.summary == "Registry name wins")
        #expect(model.sessions.first?.liveness == .liveBusy)
    }

    @Test
    @MainActor
    func liveSessionWithoutTranscriptYetGetsPlaceholderRow() async throws {
        // A just-launched session has a registry entry before Claude
        // writes any JSONL. It should still appear immediately, with
        // registry metadata standing in for the transcript-derived
        // title.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        try fileManager.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        let registryDirectory = temporaryRoot.appendingPathComponent("registry", isDirectory: true)
        try fileManager.createDirectory(at: registryDirectory, withIntermediateDirectories: true)
        let pid = ProcessInfo.processInfo.processIdentifier
        let entry = "{\"pid\":\(pid),\"sessionId\":\"fresh-session\",\"cwd\":\"/tmp/somewhere\",\"startedAt\":\(Int64(Date().timeIntervalSince1970 * 1000)),\"kind\":\"interactive\",\"entrypoint\":\"cli\",\"status\":\"idle\"}"
        try entry.write(to: registryDirectory.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.map(\.id) == ["fresh-session"])
        #expect(model.sessions.first?.summary == "New session")
        #expect(model.sessions.first?.liveness == .liveIdle)
        #expect(model.sessions.first?.projectName == "somewhere")
    }

    // MARK: - Sidebar recency windows (no padding)

    @Test
    @MainActor
    func staleSessionsNeverPadTheSidebar() async throws {
        // Five fresh Codex sessions; Claude has only a transcript from ten
        // days ago, with nothing running it. The stale session must not
        // appear — no floor, no padding. This is the "five ancient Codex sessions
        // at the bottom of the sidebar" bug, with the sources swapped.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let userDefaults = InMemoryUserDefaults()
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let staleClaudeURL = projectDirectory.appendingPathComponent("stale-claude.jsonl", isDirectory: false)
        try fourMessageTranscript
            .replacingOccurrences(of: "session-1", with: "stale-claude")
            .write(to: staleClaudeURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-10 * 24 * 60 * 60)],
            ofItemAtPath: staleClaudeURL.path
        )

        let codexDBPath = temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)
        let freshCodexIDs = (1...5).map { "codex-fresh-\($0)" }
        try makeCodexStateDatabase(
            at: codexDBPath,
            threads: freshCodexIDs.enumerated().map { offset, id in
                // Stagger by a minute so the sort order is deterministic.
                (id: id, updatedAt: Date().addingTimeInterval(TimeInterval(-60 * offset)))
            }
        )

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: CodexStorageService(
                threadDatabase: CodexThreadDatabase(path: codexDBPath)
            ),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.map(\.id) == freshCodexIDs)
        #expect(model.sessions.allSatisfy { $0.source == .codex })
    }

    @Test
    @MainActor
    func sparseWindowStaysSparseInsteadOfPaddingWithRelics() async throws {
        // One running Claude session, one that ended long ago, one
        // stale Codex thread. Only the running session shows: a sparse
        // sidebar that reflects reality beats one padded with relics.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let userDefaults = InMemoryUserDefaults()
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        for (name, age) in [("fresh-claude", TimeInterval(0)), ("stale-claude", 10 * 24 * 60 * 60)] {
            let url = projectDirectory.appendingPathComponent("\(name).jsonl", isDirectory: false)
            try fourMessageTranscript
                .replacingOccurrences(of: "session-1", with: name)
                .write(to: url, atomically: true, encoding: .utf8)
            try fileManager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-age)],
                ofItemAtPath: url.path
            )
        }

        let codexDBPath = temporaryRoot.appendingPathComponent("codex-state.sqlite", isDirectory: false)
        try makeCodexStateDatabase(
            at: codexDBPath,
            threads: [(id: "stale-codex", updatedAt: Date().addingTimeInterval(-5 * 24 * 60 * 60))]
        )

        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: CodexStorageService(
                threadDatabase: CodexThreadDatabase(path: codexDBPath)
            ),
            speechController: SpeechController(),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["fresh-claude"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )

        await model.start()

        #expect(model.sessions.map(\.id) == ["fresh-claude"])
    }

    // MARK: - Unseen-activity badge

    @Test
    @MainActor
    func unseenActivityBadgesFollowSelectionAndActivity() async throws {
        let sessionTwoTranscript = fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2")
        let fixture = try makeTestAppModel(transcripts: [
            "session-1.jsonl": fourMessageTranscript,
            "session-2.jsonl": sessionTwoTranscript,
        ])
        defer { fixture.cleanup() }
        let model = fixture.model

        func appendLine(to name: String, uuid: String) throws {
            let url = fixture.projectsRoot
                .appendingPathComponent("demo-project", isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            let line = "{\"type\":\"assistant\",\"uuid\":\"\(uuid)\",\"timestamp\":\"2026-04-17T17:00:09Z\",\"sessionId\":\"session-2\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"More.\"}]}}\n"
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            try handle.close()
        }

        await model.start()
        #expect(model.sessions.count == 2)
        // Launch baseline: nothing is unseen.
        #expect(model.sessions.allSatisfy { !model.hasUnseenActivity($0) })

        let sessionOneID = "session-1"
        model.selectedSessionID = sessionOneID

        // Activity lands on the UNSELECTED session-2 → badge.
        try await Task.sleep(for: .milliseconds(50))  // ensure mtime advances
        try appendLine(to: "session-2.jsonl", uuid: "assistant-3")
        await model.refreshSessions()

        let sessionTwo = try #require(model.sessions.first(where: { $0.id == "session-2" }))
        let sessionOne = try #require(model.sessions.first(where: { $0.id == sessionOneID }))
        #expect(model.hasUnseenActivity(sessionTwo))
        #expect(!model.hasUnseenActivity(sessionOne))

        // Selecting session-2 clears its badge immediately.
        model.selectedSessionID = sessionTwo.id
        #expect(!model.hasUnseenActivity(sessionTwo))

        // Activity on the SELECTED session never badges — its updates
        // render live in the transcript view.
        try await Task.sleep(for: .milliseconds(50))
        try appendLine(to: "session-2.jsonl", uuid: "assistant-4")
        await model.refreshSessions()
        let refreshedTwo = try #require(model.sessions.first(where: { $0.id == "session-2" }))
        #expect(!model.hasUnseenActivity(refreshedTwo))

        // Switching away afterwards stays clear until NEW activity.
        model.selectedSessionID = sessionOneID
        let backgroundTwo = try #require(model.sessions.first(where: { $0.id == "session-2" }))
        #expect(!model.hasUnseenActivity(backgroundTwo))
    }

    // MARK: - New-messages marker

    @Test
    @MainActor
    func newMessagesMarkerFreezesAtSelectionAndSplitsTranscript() async throws {
        let sessionTwoTranscript = fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2")
        let fixture = try makeTestAppModel(transcripts: [
            "session-1.jsonl": fourMessageTranscript,
            "session-2.jsonl": sessionTwoTranscript,
        ])
        defer { fixture.cleanup() }
        let model = fixture.model

        // Wall-clock fractional timestamps, like production: a
        // message's content timestamp is written just before the file
        // mtime advances, so it lands after the previous visit's
        // frontier and at-or-before the pinned-while-viewing one.
        func appendAssistantLine(uuid: String) throws {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let timestamp = formatter.string(from: Date())
            let line = "{\"type\":\"assistant\",\"uuid\":\"\(uuid)\",\"timestamp\":\"\(timestamp)\",\"sessionId\":\"session-2\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"More.\"}]}}\n"
            let url = fixture.projectsRoot
                .appendingPathComponent("demo-project", isDirectory: true)
                .appendingPathComponent("session-2.jsonl", isDirectory: false)
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            try handle.close()
        }

        await model.start()
        model.selectedSessionID = "session-1"

        // New content lands on session-2 while session-1 is selected.
        try await Task.sleep(for: .milliseconds(100))
        try appendAssistantLine(uuid: "new-1")
        await model.refreshSessions()

        // Visiting session-2 freezes the marker at the pre-append
        // frontier: the line lands above the appended message.
        model.selectedSessionID = "session-2"
        try await waitUntil { model.transcriptState.messages(for: "session-2").count == 5 }
        #expect(model.firstNewMessageID == "new-1")

        // Arrivals DURING the visit go below the line; the line
        // doesn't move.
        try appendAssistantLine(uuid: "new-2")
        fixture.watcher.emitChange()
        try await waitUntil { model.transcriptState.messages(for: "session-2").count == 6 }
        #expect(model.firstNewMessageID == "new-1")

        // Session-1 had no arrivals — no line there.
        model.selectedSessionID = "session-1"
        try await waitUntil { model.transcriptState.messages(for: "session-1").count == 4 }
        #expect(model.firstNewMessageID == nil)

        // Re-visiting session-2: everything was on screen during the
        // previous visit, so the line is gone.
        model.selectedSessionID = "session-2"
        try await waitUntil { model.transcriptState.messages(for: "session-2").count == 6 }
        #expect(model.firstNewMessageID == nil)
    }

    // MARK: - playMessagesFromHere

    @Test
    @MainActor
    func playMessagesFromHereStartingAtAssistantPlaysAllSubsequentAssistants() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let firstAssistant = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessagesFromHere(firstAssistant)

        // Both assistant messages should be driven: first via playNow (started),
        // second via enqueue (started once first finishes). The fake driver
        // doesn't auto-finish, so only the first reaches the driver.
        // Wait for the async processing + playNow to land.
        try await waitUntil { fixture.fakeDriver.startedRequests.map(\.messageID) == ["assistant-1"] }
        // And the next message must have been enqueued before we emit didFinish.
        try await waitUntil { fixture.model.speechController.currentMessageID == "assistant-1" }

        fixture.fakeDriver.emit(.didFinish(fixture.fakeDriver.startedRequests[0].playbackID))

        try await waitUntil {
            fixture.fakeDriver.startedRequests.map(\.messageID) == ["assistant-1", "assistant-2"]
        }
    }

    @Test
    @MainActor
    func playMessagesFromHereStartingAtUserSkipsToNextAssistant() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let secondUser = try #require(messages.first(where: { $0.id == "user-2" }))

        fixture.model.playMessagesFromHere(secondUser)

        // user-2 should be skipped; assistant-2 is the first speakable
        // message at-or-after the anchor.
        try await waitUntil { fixture.fakeDriver.startedRequests.map(\.messageID) == ["assistant-2"] }
    }

    @Test
    @MainActor
    func playMessagesFromHereWithNoSubsequentAssistantsIsNoOp() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let lastAssistant = try #require(messages.first(where: { $0.id == "assistant-2" }))

        fixture.model.playMessagesFromHere(lastAssistant)

        // Last assistant plays; nothing queued after.
        try await waitUntil { fixture.fakeDriver.startedRequests.map(\.messageID) == ["assistant-2"] }

        fixture.fakeDriver.emit(.didFinish(fixture.fakeDriver.startedRequests[0].playbackID))
        // Still only one started — queue drained.
        #expect(fixture.fakeDriver.startedRequests.count == 1)
    }

    // MARK: - Live Speak seeding

    @Test
    @MainActor
    func liveSpeakEnabledDuringColdLoadDoesNotReplayHistory() async throws {
        // Select a never-loaded session and toggle Live Speak before
        // the first transcript load lands. The toggle must not seed an
        // explicit empty known-set — that would make the entire loaded
        // history look "new" and speak up to a full window of old
        // messages. New arrivals after the load should still speak.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        try fourMessageTranscript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let watcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: watcher,
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        let firstSession = try #require(model.sessions.first)

        // Toggle Live Speak synchronously after selecting, before the
        // selection's load task has had a chance to run — the cold-load
        // race window.
        model.selectedSessionID = firstSession.id
        model.setLiveReadEnabled(true)

        try await waitUntil { model.transcriptState.messages(for: firstSession.id).count == 4 }

        // The two historical assistant messages must not have entered
        // the speech pipeline.
        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.isEmpty)

        // A genuinely new arrival should still speak.
        let assistantLine = "{\"type\":\"assistant\",\"uuid\":\"assistant-3\",\"timestamp\":\"2026-04-17T17:00:04Z\",\"sessionId\":\"session-1\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Reply three.\"}]}}\n"
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(assistantLine.utf8))
        try handle.close()

        watcher.emitChange()

        try await waitUntil { controller.currentMessageID == "assistant-3" }
    }

    @Test
    @MainActor
    func liveSpeakDoesNotReplayMessagesThatScrollBackIntoTheWindow() async throws {
        // The real incident (2026-08-12): with Live Speak on, the user
        // escaped a response during the thinking phase — before any
        // assistant record landed. Claude Code appended its interruption
        // marker, whose parse-time effect removes the aborted prompt.
        // The visible list shrank by one, the rolling 50-message window
        // slid one message BACKWARD, and the assistant message that
        // scrolled in at the top wasn't in the previous window's
        // known-set — so the app spoke an hours-old message. Set
        // membership alone can't distinguish "arrived" from "scrolled
        // in from the past"; the timestamp frontier must gate it.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        // 60 assistant messages — more than the 50-message window, so
        // the window has history to slide back into.
        func assistantLine(index: Int, timestamp: String) -> String {
            "{\"type\":\"assistant\",\"uuid\":\"msg-\(index)\",\"timestamp\":\"\(timestamp)\",\"sessionId\":\"session-1\",\"cwd\":\"/tmp/demo-project\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"Reply \(index).\"}]}}\n"
        }
        var transcript = ""
        for index in 0..<60 {
            let timestamp = String(format: "2026-04-17T17:00:%02dZ", index) // :00 … :59
            transcript += assistantLine(index: index, timestamp: timestamp)
        }
        try transcript.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let watcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: watcher,
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        let firstSession = try #require(model.sessions.first)
        model.selectedSessionID = firstSession.id
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).count == 50 }
        model.setLiveReadEnabled(true)

        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: transcriptURL)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
            try handle.close()
        }

        // The prompt lands and commits — the window slides FORWARD over
        // msg-10, replacing the known-set with a window that no longer
        // contains it.
        try append("{\"type\":\"user\",\"origin\":{\"kind\":\"human\"},\"uuid\":\"user-60\",\"timestamp\":\"2026-04-17T17:01:00Z\",\"sessionId\":\"session-1\",\"message\":{\"role\":\"user\",\"content\":\"Yeah, go ahead.\"}}\n")
        watcher.emitChange()
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).last?.id == "user-60" }

        // Escape: the marker record lands (text-block form, as CLI
        // 2.1.222 writes it). Its parse-time rule drops the prompt, and
        // the window slides BACK — msg-10 scrolls in.
        try append("{\"type\":\"user\",\"origin\":{\"kind\":\"human\"},\"uuid\":\"user-61\",\"timestamp\":\"2026-04-17T17:01:04Z\",\"sessionId\":\"session-1\",\"message\":{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[Request interrupted by user]\"}]}}\n")
        watcher.emitChange()
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).last?.id == "msg-59" }

        // msg-10 re-entered the window but predates the frontier — it
        // must NOT be spoken.
        #expect(model.transcriptState.messages(for: firstSession.id).first?.id == "msg-10")
        #expect(controller.currentMessageID == nil)
        #expect(controller.queue.isEmpty)

        // A genuinely new assistant reply after the escape still speaks.
        try append(assistantLine(index: 62, timestamp: "2026-04-17T17:02:00Z"))
        watcher.emitChange()
        try await waitUntil { controller.currentMessageID == "msg-62" }
    }

    @Test
    @MainActor
    func liveSpeakOnEmptySessionSpeaksFirstNewAssistantMessage() async throws {
        // Session starts with only a user prompt; the assistant hasn't
        // responded yet. User enables Live Speak, then a new assistant
        // message arrives. The old `!previousIDs.isEmpty` guard would
        // incorrectly skip this first message and mark it "known" forever.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        // Start with a session that has only a user prompt, no assistant reply.
        let initialContent = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-1","cwd":"/Users/malo/Code/demo-project","message":{"role":"user","content":"Start question."}}

        """
        try initialContent.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let watcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: watcher,
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        let firstSession = try #require(model.sessions.first)
        model.selectedSessionID = firstSession.id
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).count == 1 }

        // Enable Live Speak — seeds knownAssistantMessageIDsBySession
        // with the empty set (no assistant messages yet).
        model.setLiveReadEnabled(true)

        // Append the first assistant reply to the session.
        let assistantLine = "{\"type\":\"assistant\",\"uuid\":\"assistant-1\",\"timestamp\":\"2026-04-17T17:00:01Z\",\"sessionId\":\"session-1\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"First reply.\"}]}}\n"
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(assistantLine.utf8))
        try handle.close()

        watcher.emitChange()

        try await waitUntil {
            fakeDriver.startedRequests.contains(where: { $0.messageID == "assistant-1" })
        }
    }

    // MARK: - isPreparingPlayback flag lifecycle

    @Test
    @MainActor
    func stopPlaybackClearsPreparingFlagImmediately() async throws {
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let first = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessage(first)
        try await waitUntil { processor.pendingCount == 1 }
        #expect(fixture.model.isPreparingPlayback)

        fixture.model.stopPlayback()

        // Flag MUST clear synchronously — otherwise the Stop button
        // appears briefly still-enabled after user pressed it.
        #expect(!fixture.model.isPreparingPlayback)

        // Resume the suspended continuation so the prep Task can exit
        // cleanly (its guard `!Task.isCancelled` then bails). Otherwise
        // the Task lingers until process exit, holding references.
        processor.releaseAll()
    }

    @Test
    @MainActor
    func sessionSwitchDoesNotClearPlaybackQueue() async throws {
        // The queue is cross-session. Navigating away from session A
        // — even to nil (no selection) — leaves A's queued and in-
        // flight items alone. User's "Stop" button is the only way
        // to clear them.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let first = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessage(first)
        try await waitUntil { processor.pendingCount == 1 }
        #expect(fixture.model.isPreparingPlayback)

        fixture.model.selectedSessionID = nil

        // Queue + in-flight rewrite survive the navigation. Flag stays
        // true because the item is still being prepared.
        #expect(fixture.model.isPreparingPlayback)
        #expect(fixture.model.speechController.queue.contains(where: { $0.id == "assistant-1" }))

        processor.releaseAll()
    }

    @Test
    @MainActor
    func disablingLiveSpeakPreservesManualQueuedItems() async throws {
        // When the user disables Live Speak, auto-queued Live Speak
        // arrivals should drain — but manual clicks shouldn't, since
        // they're independent of the auto feature. Manual Speak
        // already in flight must keep going.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let first = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.setLiveReadEnabled(true)
        fixture.model.playMessage(first)
        try await waitUntil { processor.pendingCount == 1 }
        #expect(fixture.model.isPreparingPlayback)

        fixture.model.setLiveReadEnabled(false)

        // Manual click survives: its queue entry and in-flight rewrite
        // are preserved. isPreparingPlayback stays true.
        #expect(fixture.model.isPreparingPlayback)
        #expect(fixture.model.speechController.queue.contains(where: { $0.id == "assistant-1" }))

        processor.releaseAll()
    }

    // MARK: - Preprocessing cancellation

    @Test
    @MainActor
    func stopDuringPreprocessingCancelsPendingPlayback() async throws {
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let firstAssistant = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessage(firstAssistant)

        // Wait for the processor to start processing the message.
        try await waitUntil { processor.invocationCount == 1 }
        #expect(processor.pendingCount == 1)

        // User presses Stop before processing completes.
        fixture.model.stopPlayback()

        // Release the processor. The pending task should have been
        // cancelled — playNow must NOT be called.
        processor.releaseAll()

        // Give any would-be stale Task time to land if the cancellation
        // didn't take.
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.fakeDriver.startedRequests.isEmpty)
    }

    @Test
    @MainActor
    func rapidSpeakReclickQueuesBothMessagesInOrder() async throws {
        // Clicking Speak on two messages back-to-back lands both in
        // the queue. The queue's single serial rewriter works on
        // the first, then the second — ordering is determined by
        // queue position, not by rewrite-completion order.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let first = try #require(messages.first(where: { $0.id == "assistant-1" }))
        let second = try #require(messages.first(where: { $0.id == "assistant-2" }))

        fixture.model.playMessage(first)
        try await waitUntil { processor.pendingCount == 1 }
        #expect(fixture.model.speechController.queue.map(\.id) == ["assistant-1"])

        // Second click: goes after the first manual (FIFO). Rewriter
        // stays on assistant-1; pendingCount does NOT grow to 2.
        fixture.model.playMessage(second)
        try await Task.sleep(for: .milliseconds(20))
        #expect(fixture.model.speechController.queue.map(\.id) == ["assistant-1", "assistant-2"])
        #expect(processor.pendingCount == 1)
        #expect(fixture.model.isPreparingPlayback)

        // Release assistant-1's rewrite. It gets promoted to playing;
        // rewriter moves on to assistant-2.
        processor.releaseNext()
        try await waitUntil { fixture.model.speechController.currentMessageID == "assistant-1" }
        try await waitUntil { processor.pendingCount == 1 }  // assistant-2 now rewriting

        // Release assistant-2. It becomes .ready in the queue (waits
        // behind the still-playing assistant-1).
        processor.releaseAll()
        try await waitUntil {
            fixture.model.speechController.queue.first?.readyText != nil
        }

        // Finish assistant-1's playback → assistant-2 promotes.
        let firstPlaybackID = try #require(fixture.fakeDriver.startedRequests.first?.playbackID)
        fixture.fakeDriver.emit(.didFinish(firstPlaybackID))
        try await waitUntil { fixture.model.speechController.currentMessageID == "assistant-2" }
    }

    @Test
    @MainActor
    func clickingSpeakOnSecondMessageDoesNotCancelFirstsRewrite() async throws {
        // Regression: earlier implementations either cancelled the
        // first rewrite on second click, or ran both concurrently
        // producing out-of-order playback. Current queue model: both
        // enter the queue, the serial rewriter works on them in
        // queue-position order, both play in queue order.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let assistantOne = try #require(messages.first(where: { $0.id == "assistant-1" }))
        let assistantTwo = try #require(messages.first(where: { $0.id == "assistant-2" }))

        fixture.model.playMessage(assistantOne)
        try await waitUntil { processor.pendingCount == 1 }

        // Click on the second message. It lands in the queue after
        // the first. The first's rewrite keeps going (not cancelled).
        fixture.model.playMessage(assistantTwo)
        try await Task.sleep(for: .milliseconds(20))
        #expect(fixture.model.speechController.queue.map(\.id) == ["assistant-1", "assistant-2"])
        #expect(processor.pendingCount == 1)

        // Serial rewriter: release one at a time. Releasing assistant-1
        // promotes it to active playback, then the rewriter begins
        // work on assistant-2. Releasing again completes assistant-2
        // (which then waits in the queue behind the playing first).
        processor.releaseNext()
        try await waitUntil { fixture.model.speechController.currentMessageID == "assistant-1" }
        try await waitUntil { processor.pendingCount == 1 }
        processor.releaseNext()
        try await waitUntil { fixture.model.speechController.queue.first?.readyText != nil }
    }

    @Test
    @MainActor
    func liveSpeakAutoEnqueuesArrivalsOnNonSelectedSession() async throws {
        // Cross-session Live Speak: Live Speak stays enabled for A
        // even after the user navigates to B. New assistant messages
        // on A's file auto-enqueue via the dedicated live-read
        // watcher, independent of which session the user is viewing.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        // Two sessions on disk, each with a user prompt seed.
        let sessionA = projectDirectory.appendingPathComponent("session-a.jsonl", isDirectory: false)
        let sessionB = projectDirectory.appendingPathComponent("session-b.jsonl", isDirectory: false)
        try """
        {"type":"user","origin":{"kind":"human"},"uuid":"u-a","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-a","cwd":"/x","message":{"role":"user","content":"A's prompt."}}

        """.write(to: sessionA, atomically: true, encoding: .utf8)
        try """
        {"type":"user","origin":{"kind":"human"},"uuid":"u-b","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-b","cwd":"/x","message":{"role":"user","content":"B's prompt."}}

        """.write(to: sessionB, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let selectedWatcher = FakeTranscriptFileWatcher()
        let liveReadWatcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: selectedWatcher,
            liveReadWatcherFactory: { liveReadWatcher },
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-a", "session-b"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        try await waitUntil { model.sessions.count == 2 }

        // Select A, enable Live Speak, switch to B.
        let aID = try #require(model.sessions.first(where: { $0.id == "session-a" })?.id)
        let bID = try #require(model.sessions.first(where: { $0.id == "session-b" })?.id)
        model.selectedSessionID = aID
        try await waitUntil { model.transcriptState.messages(for: aID).count == 1 }
        model.setLiveReadEnabled(true)
        #expect(model.liveReadSessionIDs.contains(aID))

        model.selectedSessionID = bID
        #expect(model.liveReadSessionIDs.contains(aID))  // survives navigation
        try await waitUntil { model.transcriptState.messages(for: bID).count == 1 }

        // Append an assistant message to A's file. liveReadWatcher is
        // the one watching it now (selected != live).
        let newAssistantLine = "{\"type\":\"assistant\",\"uuid\":\"a-reply-1\",\"timestamp\":\"2026-04-17T17:00:02Z\",\"sessionId\":\"session-a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"A's background reply.\"}]}}\n"
        let handle = try FileHandle(forWritingTo: sessionA)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(newAssistantLine.utf8))
        try handle.close()
        liveReadWatcher.emitChange()

        // A's new message auto-enqueued despite B being selected.
        try await waitUntil {
            fakeDriver.startedRequests.contains(where: { $0.messageID == "a-reply-1" })
        }
    }

    @Test(arguments: [true, false])
    @MainActor
    func changingTheNarrationSettingNeitherReplaysNorSkips(isSelected: Bool) async throws {
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryRoot) }

        func reply(_ id: String, stopReason: String, second: Int) -> String {
            #"{"type":"assistant","uuid":"\#(id)","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"live","message":{"id":"m-\#(id)","role":"assistant","stop_reason":"\#(stopReason)","content":[{"type":"text","text":"Reply \#(id)."}]}}"# + "\n"
        }
        // Follows each narration line, as in a real transcript.
        func toolCall(for id: String, second: Int) -> String {
            #"{"type":"assistant","uuid":"\#(id)-call","timestamp":"2026-12-31T17:00:\#(String(format: "%02d", second))Z","sessionId":"live","message":{"id":"m-\#(id)","role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t-\#(id)","name":"Bash","input":{}}]}}"# + "\n"
        }
        func prompt(session: String) -> String {
            #"{"type":"user","origin":{"kind":"human"},"uuid":"prompt-\#(session)","timestamp":"2026-12-31T17:00:00Z","sessionId":"\#(session)","cwd":"/x","message":{"role":"user","content":"Go."}}"# + "\n"
        }
        let liveURL = projectDirectory.appendingPathComponent("live.jsonl", isDirectory: false)
        try (prompt(session: "live") + reply("first", stopReason: "end_turn", second: 1))
            .write(to: liveURL, atomically: true, encoding: .utf8)
        try prompt(session: "other").write(
            to: projectDirectory.appendingPathComponent("other.jsonl", isDirectory: false),
            atomically: true,
            encoding: .utf8
        )
        func append(_ text: String) throws {
            let handle = try FileHandle(forWritingTo: liveURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(text.utf8))
        }

        let selectedWatcher = FakeTranscriptFileWatcher()
        let liveReadWatcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: InMemoryUserDefaults(),
            selectedTranscriptWatcher: selectedWatcher,
            liveReadWatcherFactory: { liveReadWatcher },
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["live", "other"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        model.showOnlyFinalAssistantMessages = true
        await model.start()
        try await waitUntil { model.sessions.count == 2 }
        model.selectedSessionID = "live"
        try await waitUntil { model.transcriptState.messages(for: "live").count == 2 }
        model.setLiveReadEnabled(true)
        if !isSelected {
            model.selectedSessionID = "other"
            try await waitUntil { model.transcriptState.messages(for: "other").count == 1 }
        }
        let watcher = isSelected ? selectedWatcher : liveReadWatcher
        func queuedIDs() -> [String] {
            [controller.currentMessageID].compactMap(\.self) + controller.queue.map(\.id)
        }

        // Narration hidden by the filter, then a reply that shows it was read.
        try append(
            reply("hidden-1", stopReason: "tool_use", second: 2) + toolCall(for: "hidden-1", second: 3)
                + reply("second", stopReason: "end_turn", second: 4)
                + reply("hidden-2", stopReason: "tool_use", second: 5) + toolCall(for: "hidden-2", second: 6)
        )
        watcher.emitChange()
        try await waitUntil { queuedIDs() == ["second"] }

        // Turned off with a reply on disk that no refresh has seen yet: that
        // one is spoken, the narration hidden so far is not.
        try append(reply("third", stopReason: "end_turn", second: 7))
        model.showOnlyFinalAssistantMessages = false
        try await waitUntil { queuedIDs().contains("third") }
        #expect(queuedIDs() == ["second", "third"])

        // Narration is spoken from here on, and turning the filter back on
        // repeats nothing.
        try append(reply("narration", stopReason: "tool_use", second: 8) + toolCall(for: "narration", second: 9))
        watcher.emitChange()
        try await waitUntil { queuedIDs().contains("narration") }
        try append(reply("fourth", stopReason: "end_turn", second: 10))
        model.showOnlyFinalAssistantMessages = true
        try await waitUntil { queuedIDs().contains("fourth") }
        #expect(queuedIDs() == ["second", "third", "narration", "fourth"])
    }

    @Test
    @MainActor
    func enablingLiveSpeakOnTwoSessionsReadsArrivalsFromBoth() async throws {
        // Multi-session Live Speak is additive: enabling B does not
        // disable A. A new assistant message on EITHER session's file
        // auto-enqueues — A via its dedicated live-read watcher (it's
        // non-selected), B via the selected watcher.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        let sessionA = projectDirectory.appendingPathComponent("session-a.jsonl", isDirectory: false)
        let sessionB = projectDirectory.appendingPathComponent("session-b.jsonl", isDirectory: false)
        try """
        {"type":"user","origin":{"kind":"human"},"uuid":"u-a","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-a","cwd":"/x","message":{"role":"user","content":"A's prompt."}}

        """.write(to: sessionA, atomically: true, encoding: .utf8)
        try """
        {"type":"user","origin":{"kind":"human"},"uuid":"u-b","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-b","cwd":"/x","message":{"role":"user","content":"B's prompt."}}

        """.write(to: sessionB, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let selectedWatcher = FakeTranscriptFileWatcher()
        let liveReadWatcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: selectedWatcher,
            liveReadWatcherFactory: { liveReadWatcher },
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-a", "session-b"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        try await waitUntil { model.sessions.count == 2 }
        let aID = try #require(model.sessions.first(where: { $0.id == "session-a" })?.id)
        let bID = try #require(model.sessions.first(where: { $0.id == "session-b" })?.id)

        // Enable Live Speak on A, navigate to B, enable it there too.
        model.selectedSessionID = aID
        try await waitUntil { model.transcriptState.messages(for: aID).count == 1 }
        model.setLiveReadEnabled(true)
        model.selectedSessionID = bID
        try await waitUntil { model.transcriptState.messages(for: bID).count == 1 }
        model.setLiveReadEnabled(true)
        #expect(model.liveReadSessionIDs == [aID, bID])

        // New reply on A (non-selected → its live-read watcher fires).
        let aReply = "{\"type\":\"assistant\",\"uuid\":\"a-reply\",\"timestamp\":\"2026-04-17T17:00:02Z\",\"sessionId\":\"session-a\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"A reply.\"}]}}\n"
        let aHandle = try FileHandle(forWritingTo: sessionA)
        try aHandle.seekToEnd()
        try aHandle.write(contentsOf: Data(aReply.utf8))
        try aHandle.close()
        liveReadWatcher.emitChange()

        // New reply on B (selected → the selected watcher fires).
        let bReply = "{\"type\":\"assistant\",\"uuid\":\"b-reply\",\"timestamp\":\"2026-04-17T17:00:03Z\",\"sessionId\":\"session-b\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"B reply.\"}]}}\n"
        let bHandle = try FileHandle(forWritingTo: sessionB)
        try bHandle.seekToEnd()
        try bHandle.write(contentsOf: Data(bReply.utf8))
        try bHandle.close()
        selectedWatcher.emitChange()

        // Both sessions' arrivals entered the speech pipeline. One is
        // playing and the other queued behind it (the fake driver never
        // finishes, so we don't require both to have *started* — only
        // that both were auto-enqueued, which is the multi-session
        // guarantee under test).
        func enteredPipeline(_ id: String) -> Bool {
            controller.currentMessageID == id
                || controller.queue.contains(where: { $0.id == id })
                || fakeDriver.startedRequests.contains(where: { $0.messageID == id })
        }
        try await waitUntil { enteredPipeline("a-reply") && enteredPipeline("b-reply") }
    }

    @Test
    @MainActor
    func reEnablingLiveSpeakOnSameSessionKeepsItsQueuedAutoItems() async throws {
        // Re-enabling Live Speak on a session that already has it is a
        // no-op — it must NOT drain that session's already-queued auto
        // items. (Navigating away and back, then re-toggling, is a path
        // users hit when reorganising windows.)
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        // Seed an auto item in the queue by pretending Live Speak
        // caught a new arrival on A.
        fixture.model.speechController.insertAuto(
            messageID: "auto-from-a",
            sourceText: "auto",
            sessionID: firstSession.id
        )
        fixture.model.setLiveReadEnabled(true)
        #expect(fixture.model.liveReadSessionIDs.contains(firstSession.id))

        // Simulate viewing a different session (for test purposes we
        // just set selectedSessionID to nil — represents navigation
        // away). The live set retains it.
        fixture.model.selectedSessionID = nil
        #expect(fixture.model.liveReadSessionIDs.contains(firstSession.id))

        // Re-enter the session and re-toggle — equivalent to
        // "transfer to same session" which should be a no-op.
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }
        fixture.model.setLiveReadEnabled(true)
        // The auto item we seeded is still in the queue (not drained).
        #expect(fixture.model.speechController.queue.contains(where: { $0.id == "auto-from-a" })
                || fixture.model.speechController.currentMessageID == "auto-from-a")

        // Release any pending rewriter work to tidy up.
        processor.releaseAll()
    }

    @Test
    @MainActor
    func explicitLiveSpeakOffDrainsOnlyThatSessionsAutoItems() async throws {
        // Explicit off: user toggles Live Speak off while viewing
        // the session that has it. Drain THAT session's auto items
        // from the queue. Manual items (from any session) stay.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        fixture.model.setLiveReadEnabled(true)

        // Seed both a manual and an auto item in the queue.
        fixture.model.speechController.insertManual(
            messageID: "manual-1",
            sourceText: "m",
            sessionID: firstSession.id
        )
        fixture.model.speechController.insertAuto(
            messageID: "auto-1",
            sourceText: "a",
            sessionID: firstSession.id
        )
        try await waitUntil {
            // Queue should contain at least the manual item; the auto
            // may still be rewriting or in queue depending on timing.
            fixture.model.speechController.queue.contains(where: { $0.id == "manual-1" })
                || fixture.model.speechController.currentMessageID == "manual-1"
        }

        fixture.model.setLiveReadEnabled(false)

        // auto-1 drained; manual-1 preserved (may be in queue or
        // active depending on rewrite progress).
        #expect(!fixture.model.speechController.queue.contains(where: { $0.id == "auto-1" }))
        #expect(fixture.model.speechController.currentMessageID != "auto-1")
        let manualStillPresent = fixture.model.speechController.queue.contains(where: { $0.id == "manual-1" })
            || fixture.model.speechController.currentMessageID == "manual-1"
        #expect(manualStillPresent)

        processor.releaseAll()
    }

    @Test
    @MainActor
    func clickingSpeakOnSameMessageTwiceDoesNotDoubleRewrite() async throws {
        // Dedupe: a second click on a message that's already in the
        // queue is a no-op.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let assistantOne = try #require(
            fixture.model.transcriptState.messages(for: firstSession.id)
                .first(where: { $0.id == "assistant-1" })
        )

        fixture.model.playMessage(assistantOne)
        try await waitUntil { processor.pendingCount == 1 }

        fixture.model.playMessage(assistantOne)
        fixture.model.playMessage(assistantOne)
        try await Task.sleep(for: .milliseconds(20))
        // Still exactly one rewrite in flight; still one item in queue.
        #expect(processor.pendingCount == 1)
        #expect(fixture.model.speechController.queue.map(\.id) == ["assistant-1"])

        processor.releaseAll()
        try await waitUntil { fixture.model.speechController.queue.isEmpty }
    }

    @Test
    @MainActor
    func liveSpeakArrivalsEnterTheQueueInRewritingState() async throws {
        // Live Speak arrivals flow through the speech queue's rewriter
        // pipeline (insertAuto). This test pins that when a new
        // assistant message lands via the file watcher, the item shows
        // up in the queue as `.rewriting` while the processor call is
        // in flight — giving the UI a "Rewriting…" signal during the
        // 5–10s CLI wait instead of feeling like the click was dropped.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        let projectDirectory = projectsRoot.appendingPathComponent("demo-project", isDirectory: true)
        let transcriptURL = projectDirectory.appendingPathComponent("session-1.jsonl", isDirectory: false)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)

        let initialContent = """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-1","cwd":"/Users/malo/Code/demo-project","message":{"role":"user","content":"Start question."}}

        """
        try initialContent.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let userDefaults = InMemoryUserDefaults()
        let watcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver(
            availableVoices: [SpeechVoiceOption(id: "system.voice", name: "System", language: "en-US")]
        )
        let controller = SpeechController(systemVoiceDriver: fakeDriver)
        let processor = ControllableSpeechTextProcessor()
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: controller,
            userDefaults: userDefaults,
            selectedTranscriptWatcher: watcher,
            liveSessionRegistry: try makeLiveSessionRegistry(in: temporaryRoot, running: ["session-1"]),
            registryWatcher: FakeTranscriptFileWatcher(),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)"),
            speechTextProcessor: processor
        )
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        await model.start()
        let firstSession = try #require(model.sessions.first)
        model.selectedSessionID = firstSession.id
        try await waitUntil { model.transcriptState.messages(for: firstSession.id).count == 1 }

        model.setLiveReadEnabled(true)

        // Append the first assistant reply — live-read should pick it up
        // and call the processor.
        let assistantLine = "{\"type\":\"assistant\",\"uuid\":\"assistant-1\",\"timestamp\":\"2026-04-17T17:00:01Z\",\"sessionId\":\"session-1\",\"message\":{\"role\":\"assistant\",\"content\":[{\"type\":\"text\",\"text\":\"First reply.\"}]}}\n"
        let handle = try FileHandle(forWritingTo: transcriptURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(assistantLine.utf8))
        try handle.close()
        watcher.emitChange()

        // Processor is suspended — we should see the row marked as
        // preparing for the duration of the rewrite.
        try await waitUntil { processor.pendingCount == 1 }
        #expect(model.speechController.status(for: "assistant-1") == .rewriting)
        #expect(model.isPreparingPlayback)

        // Resolve the rewrite; the item promotes out of the queue into
        // active playback, so it leaves the "rewriting" set.
        processor.releaseAll()
        try await waitUntil { model.speechController.status(for: "assistant-1") != .rewriting }
        try await waitUntil { fakeDriver.startedRequests.contains(where: { $0.messageID == "assistant-1" }) }
    }

    @Test
    @MainActor
    func speakFromHereQueuesSequenceAndRewritesHeadFirst() async throws {
        // playMessagesFromHere inserts the whole sequence into the
        // queue as a contiguous manual block. The queue's serial
        // rewriter works on head first, so the UI sees the first
        // message as `.rewriting` while subsequent items sit in
        // `.pending`; when head promotes to active, the rewriter
        // moves to the next item.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let assistantOne = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessagesFromHere(assistantOne)
        try await waitUntil { processor.pendingCount == 1 }

        // Both messages land in the queue up front; the rewriter
        // serially works on assistant-1 first. From the UI's
        // perspective both show "Rewriting…" — assistant-2 because
        // it's still .pending (not yet started but committed to play).
        #expect(fixture.model.speechController.queue.map(\.id) == ["assistant-1", "assistant-2"])

        // Release assistant-1: it promotes out (becomes active), and
        // the rewriter moves on to assistant-2.
        processor.releaseNext()
        try await waitUntil { fixture.model.speechController.currentMessageID == "assistant-1" }
        try await waitUntil { processor.pendingCount == 1 }

        processor.releaseAll()
        try await waitUntil { fixture.model.speechController.queue.first?.readyText != nil }
    }

    @Test
    @MainActor
    func sessionSwitchDuringPreprocessingDoesNotCancelPendingPlayback() async throws {
        // Session switch is cross-session-safe now — an in-flight
        // rewrite continues even if the user navigates away, and
        // when it completes the item plays normally.
        let processor = ControllableSpeechTextProcessor()
        let fixture = try makeTestAppModel(
            transcripts: ["session-1.jsonl": fourMessageTranscript],
            speechTextProcessor: processor
        )
        defer { fixture.cleanup() }

        await fixture.model.start()
        let firstSession = try #require(fixture.model.sessions.first)
        fixture.model.selectedSessionID = firstSession.id
        try await waitUntil { fixture.model.transcriptState.messages(for: firstSession.id).count == 4 }

        let messages = fixture.model.transcriptState.messages(for: firstSession.id)
        let firstAssistant = try #require(messages.first(where: { $0.id == "assistant-1" }))

        fixture.model.playMessage(firstAssistant)
        try await waitUntil { processor.invocationCount == 1 }

        // User switches away mid-process. Queue should persist.
        fixture.model.selectedSessionID = nil

        processor.releaseAll()
        // Item should land in the driver's started requests once the
        // rewrite completes — queue didn't get cancelled.
        try await waitUntil {
            fixture.fakeDriver.startedRequests.contains(where: { $0.messageID == "assistant-1" })
        }
    }

    // MARK: - Backend switch preserves ElevenLabs voice preference

    @Test
    @MainActor
    func switchingBackendDoesNotClobberPreferredElevenLabsVoiceID() async throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }

        fixture.model.preferredElevenLabsVoiceID = "11l.voice"

        fixture.model.preferredSpeechBackend = .systemVoice
        #expect(fixture.model.preferredElevenLabsVoiceID == "11l.voice")

        fixture.model.preferredSpeechBackend = .elevenLabs
        #expect(fixture.model.preferredElevenLabsVoiceID == "11l.voice")

        fixture.model.preferredSpeechBackend = .systemVoice
        #expect(fixture.model.preferredElevenLabsVoiceID == "11l.voice")
    }

    // MARK: - currentVoiceIdentifier backend routing

    @Test
    @MainActor
    func currentVoiceIdentifierRoutesThroughActiveBackendDriver() async throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }

        fixture.model.preferredElevenLabsVoiceID = "explicit.eleven"

        fixture.model.preferredSpeechBackend = .systemVoice
        // SystemVoice ignores app-level voice IDs entirely.
        #expect(fixture.model.currentVoiceIdentifier == nil)

        fixture.model.preferredSpeechBackend = .elevenLabs
        // No voice list is loaded in tests, as after an offline launch:
        // a saved voice is still used, and a first-time user without one
        // gets nil (noVoiceSelected at the driver).
        #expect(fixture.model.currentVoiceIdentifier == "explicit.eleven")
        fixture.model.preferredElevenLabsVoiceID = nil
        #expect(fixture.model.currentVoiceIdentifier == nil)
    }

    @Test
    @MainActor
    func rewriteFailuresAreReportedOncePerStreak() async throws {
        struct ScriptedProcessor: SpeechTextProcessor {
            func process(text: String) async -> String { text }
            func rewrite(text: String) async -> SpeechRewrite {
                SpeechRewrite(text: text, failure: text.hasPrefix("bad") ? "No luck." : nil)
            }
        }
        let fixture = try makeTestAppModel(speechTextProcessor: ScriptedProcessor())
        defer { fixture.cleanup() }
        let spy = LiveSpeakToastPresenterSpy()
        fixture.model.toastPresenter = spy
        let controller = fixture.model.speechController

        for (id, text) in [("1", "bad"), ("2", "bad"), ("3", "good"), ("4", "bad")] {
            controller.insertAuto(messageID: id, sourceText: text, sessionID: "s")
        }
        try await waitUntil { controller.queue.allSatisfy { $0.readyText != nil } && controller.currentMessageID == "1" }

        // Failed rewrites are still spoken, from the source text.
        #expect(controller.queue.map(\.readyText) == ["bad", "good", "bad"])
        #expect(spy.rewriteFailures == ["No luck.", "No luck."])
    }

    @Test
    @MainActor
    func closedSessionKeepsItsNameAndCanStillBeSilenced() async throws {
        let fixture = try makeTestAppModel(transcripts: [
            "session-1.jsonl": fourMessageTranscript,
            "session-2.jsonl": fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2"),
        ])
        defer { fixture.cleanup() }
        let model = fixture.model
        await model.start()
        let name = try #require(model.sessions.first { $0.id == "session-2" }?.summary)

        model.speechController.insertAuto(messageID: "a", sourceText: "From one", sessionID: "session-1")
        for id in ["b", "c"] {
            model.speechController.insertAuto(messageID: id, sourceText: "From two", sessionID: "session-2")
        }
        try await waitUntil {
            model.speechController.currentMessageID == "a"
                && model.speechController.queue.allSatisfy { $0.readyText != nil }
        }

        // session-2 closes while its messages wait.
        try fixture.registry.end("session-2")
        await model.refreshSessions()
        #expect(model.sessions.map(\.id) == ["session-1"])

        let first = try #require(fixture.fakeDriver.startedRequests.first)
        fixture.fakeDriver.emit(.didFinish(first.playbackID))
        #expect(fixture.fakeDriver.startedRequests.last?.text == "From \(name). From two")
        #expect(model.currentSpokenMessage == .init(text: "From two", sessionTitle: name, projectPath: nil))

        // The notice's Turn Off button still reaches what is left.
        model.disableLiveRead(for: "session-2")
        #expect(model.speechController.queue.isEmpty)
    }

    @Test
    @MainActor
    func jumpButtonsUseTheChosenLength() async throws {
        let fixture = try makeTestAppModel(configureUserDefaults: { $0.set(7, forKey: "jumpSeconds") })
        defer { fixture.cleanup() }
        let model = fixture.model
        // Seven has no button to show it on.
        #expect(model.jumpSeconds == 5)

        // Nothing playing, nothing to move in.
        model.jumpForward()
        model.speechController.insertAuto(messageID: "m", sourceText: "One", sessionID: "s")
        try await waitUntil { model.speechController.canJump }
        model.jumpForward()
        model.jumpSeconds = 15
        model.jumpBack()
        #expect(fixture.fakeDriver.jumps == [5, -15])
        #expect(fixture.userDefaults.integer(forKey: "jumpSeconds") == 15)
    }

    // MARK: - Suspended-speech chip

    @Test
    @MainActor
    func chipExplainsAPlaybackFailureAndItsButtonRetries() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let spy = LiveSpeakToastPresenterSpy()
        fixture.model.toastPresenter = spy
        fixture.fakeDriver.startError = URLError(.notConnectedToInternet)
        let reason = URLError(.notConnectedToInternet).localizedDescription

        fixture.model.speechController.insertAuto(messageID: "m1", sourceText: "One", sessionID: "session-1")
        try await waitUntil {
            spy.suspendedSpeechState == SuspendedSpeechState(reason: .failed(message: reason), waiting: 1)
        }

        fixture.fakeDriver.startError = nil
        spy.resumeAction?()
        #expect(fixture.model.speechController.currentMessageID == "m1")
        try await waitUntil { spy.suspendedSpeechState == nil }
    }

    @Test
    @MainActor
    func suspendedSpeechChipAppearsOnlyOnceSomethingIsWaiting() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        let spy = LiveSpeakToastPresenterSpy()
        model.toastPresenter = spy

        await model.start()

        // Holding with an empty queue is deliberately invisible —
        // nothing is stacking up, so there's nothing to be missed.
        model.speechController.isHoldingAutoItems = true
        #expect(spy.suspendedSpeechState == nil)

        // A Live Speak arrival under the hold is what earns the chip
        // its screen space.
        model.speechController.insertAuto(
            messageID: "a1",
            sourceText: "A1",
            sessionID: "session-1"
        )
        try await waitUntil {
            spy.suspendedSpeechState == SuspendedSpeechState(reason: .holding, waiting: 1)
        }

        // Resume from the chip means "make speech go again": the hold
        // clears and the backlog drains.
        let resume = try #require(spy.resumeAction)
        resume()
        #expect(!model.speechController.isHoldingAutoItems)
        try await waitUntil { model.speechController.currentMessageID == "a1" }
        try await waitUntil { spy.suspendedSpeechState == nil }
    }

    // MARK: - Sessions that leave the sidebar and come back

    // One assistant reply, timed relative to now.
    private func reply(_ id: String, session: String, secondsFromNow: TimeInterval) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let timestamp = formatter.string(from: Date().addingTimeInterval(secondsFromNow))
        return "{\"type\":\"assistant\",\"uuid\":\"\(id)\",\"timestamp\":\"\(timestamp)\",\"sessionId\":\"\(session)\",\"message\":{\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"\(id)\"}]}}\n"
    }

    @MainActor
    private func url(_ session: String, in fixture: TestAppModelFixture) -> URL {
        fixture.projectsRoot
            .appendingPathComponent("demo-project", isDirectory: true)
            .appendingPathComponent("\(session).jsonl", isDirectory: false)
    }

    @Test
    @MainActor
    func liveSpeakIsStillOnWhenASessionComesBack() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        await model.start()
        model.selectedSessionID = "session-1"
        try await waitUntil { model.transcriptMessages.count == 4 }
        model.setLiveReadEnabled(true)

        try fixture.registry.end("session-1")
        await model.refreshSessions()
        #expect(model.sessions.isEmpty)

        try (fourMessageTranscript + reply("while-away", session: "session-1", secondsFromNow: 0))
            .write(to: url("session-1", in: fixture), atomically: true, encoding: .utf8)
        try fixture.registry.start("session-1")
        await model.refreshSessions()
        #expect(model.liveReadSessionIDs == ["session-1"])
        // What it says on its return is read, what came before is not.
        try await waitUntil { !fixture.fakeDriver.startedRequests.isEmpty }
        #expect(fixture.fakeDriver.startedRequests.map(\.messageID) == ["while-away"])
        #expect(model.speechController.queue.isEmpty)
    }

    @Test
    @MainActor
    func sessionTurnedOffByTheUserStaysOffWhenItComesBack() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        let spy = LiveSpeakToastPresenterSpy()
        model.toastPresenter = spy
        model.autoLiveSpeakNewSessions = true
        await model.start()

        try fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2")
            .write(to: url("session-2", in: fixture), atomically: true, encoding: .utf8)
        try fixture.registry.start("session-2")
        await model.refreshSessions()
        let turnOff = try #require(spy.turnOffActions.first)
        turnOff()

        try fixture.registry.end("session-2")
        await model.refreshSessions()
        #expect(model.sessions.map(\.id) == ["session-1"])
        try fixture.registry.start("session-2")
        await model.refreshSessions()
        #expect(model.sessions.count == 2)
        #expect(model.liveReadSessionIDs.isEmpty)
        #expect(spy.presentedSessions.count == 1)
    }

    // A Codex conversation is only noticed on the next poll, by which time it
    // may have answered. The same goes for a Claude session with a quick reply.
    @Test
    @MainActor
    func newSessionThatHasAlreadyRepliedIsReadAloud() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        model.autoLiveSpeakNewSessions = true
        await model.start()

        try (reply("copied-history", session: "session-2", secondsFromNow: -3_600)
            + reply("quick-reply", session: "session-2", secondsFromNow: 0))
            .write(to: url("session-2", in: fixture), atomically: true, encoding: .utf8)
        try fixture.registry.start("session-2")
        await model.refreshSessions()
        try await waitUntil { !fixture.fakeDriver.startedRequests.isEmpty }
        #expect(fixture.fakeDriver.startedRequests.map(\.messageID) == ["quick-reply"])
        #expect(model.speechController.queue.isEmpty)
    }

    @Test
    @MainActor
    func turningOnLiveSpeakDuringAReloadDoesNotReadTheBacklog() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        await model.start()
        model.selectedSessionID = "session-1"
        try await waitUntil { model.transcriptMessages.count == 4 }
        model.selectedSessionID = nil

        try (fourMessageTranscript
            + reply("missed-1", session: "session-1", secondsFromNow: -20)
            + reply("missed-2", session: "session-1", secondsFromNow: -10))
            .write(to: url("session-1", in: fixture), atomically: true, encoding: .utf8)
        // The rows from last time are on screen while the file is read again.
        model.selectedSessionID = "session-1"
        model.setLiveReadEnabled(true)
        try await waitUntil { model.transcriptMessages.count == 6 }
        #expect(model.speechController.currentMessageID == nil)
        #expect(model.speechController.queue.isEmpty)
    }

    // MARK: - How soon a change is read

    // Live Speak on for "live", which is selected or in the background, and a
    // way to add to its transcript.
    @MainActor
    private func makeListeningFixture(
        isSelected: Bool
    ) async throws -> (fixture: TestAppModelFixture, append: (Data) throws -> Void) {
        let fixture = try makeTestAppModel(transcripts: [
            "live.jsonl": fourMessageTranscript.replacingOccurrences(of: "session-1", with: "live"),
            "other.jsonl": fourMessageTranscript.replacingOccurrences(of: "session-1", with: "other"),
        ])
        let model = fixture.model
        await model.start()
        model.selectedSessionID = "live"
        try await waitUntil { model.transcriptMessages.count == 4 }
        model.setLiveReadEnabled(true)
        if !isSelected { model.selectedSessionID = "other" }
        try await waitUntil { !model.isLoadingTranscript }

        let liveURL = url("live", in: fixture)
        let watcher = isSelected ? fixture.watcher : fixture.liveReadWatcher
        return (fixture, { data in
            let handle = try FileHandle(forWritingTo: liveURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
            watcher.emitChange()
        })
    }

    @MainActor
    private func spokenOrQueued(_ fixture: TestAppModelFixture) -> [String] {
        let controller = fixture.model.speechController
        return [controller.currentMessageID].compactMap(\.self) + controller.queue.map(\.id)
    }

    @Test(arguments: [true, false])
    @MainActor
    func repliesAreReadAtOnce(isSelected: Bool) async throws {
        let (fixture, append) = try await makeListeningFixture(isSelected: isSelected)
        defer { fixture.cleanup() }

        // The quickest of a few, since a busy machine can hold up any of them.
        var quickest = Duration.seconds(10)
        for index in 1...5 {
            try await Task.sleep(for: .milliseconds(150))
            let written = ContinuousClock.now
            try append(Data(reply("r\(index)", session: "live", secondsFromNow: 0).utf8))
            try await waitUntil(pollInterval: .milliseconds(1)) { spokenOrQueued(fixture).contains("r\(index)") }
            quickest = min(quickest, ContinuousClock.now - written)
        }
        #expect(quickest < .milliseconds(75))
        #expect(spokenOrQueued(fixture) == (1...5).map { "r\($0)" })
    }

    @Test(arguments: [true, false])
    @MainActor
    func constantWritingDoesNotHoldUpAReply(isSelected: Bool) async throws {
        let (fixture, append) = try await makeListeningFixture(isSelected: isSelected)
        defer { fixture.cleanup() }
        let bookkeeping = Data(#"{"type":"system","subtype":"progress","sessionId":"live"}"#.utf8) + Data("\n".utf8)

        try append(Data(reply("r1", session: "live", secondsFromNow: 0).utf8))
        let deadline = ContinuousClock.now + .seconds(2)
        while !spokenOrQueued(fixture).contains("r1"), ContinuousClock.now < deadline {
            try append(bookkeeping)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(spokenOrQueued(fixture) == ["r1"])
    }

    // Long records take several writes, and a read can come between any two.
    @Test(arguments: [true, false])
    @MainActor
    func partlyWrittenReplyIsReadOnceItIsWhole(isSelected: Bool) async throws {
        let (fixture, append) = try await makeListeningFixture(isSelected: isSelected)
        defer { fixture.cleanup() }

        var expected: [String] = []
        for (index, position) in ["start", "inside a character", "before the newline"].enumerated() {
            let id = "é\(index)"
            let line = Data(reply(id, session: "live", secondsFromNow: 0).utf8)
            let cut = switch position {
            case "start": 1
            case "inside a character": try #require(line.firstIndex(of: 0xC3)) + 1
            default: line.count - 1
            }
            try append(line.prefix(cut))
            try await Task.sleep(for: .milliseconds(120))
            #expect(spokenOrQueued(fixture) == expected)
            try append(line.suffix(from: cut))
            expected.append(id)
            try await waitUntil { spokenOrQueued(fixture).count >= expected.count }
            #expect(spokenOrQueued(fixture) == expected)
        }
        #expect(fixture.fakeDriver.startedRequests.map(\.text) == ["é0"])
        #expect(fixture.model.speechController.queue.map(\.sourceText) == ["é1", "é2"])
    }

    @Test
    @MainActor
    func liveSpeakRecoversFromAnyWatcherFailure() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        await model.start()
        model.selectedSessionID = "session-1"
        try await waitUntil { model.transcriptMessages.count == 4 }
        model.setLiveReadEnabled(true)
        model.selectedSessionID = nil
        #expect(fixture.liveReadWatcher.startCount == 1)

        fixture.liveReadWatcher.emitFailure(.openFailed(fileName: "session-1.jsonl", errorNumber: EMFILE))
        await model.refreshSessions()
        #expect(fixture.liveReadWatcher.startCount == 2)
    }

    @Test
    @MainActor
    func loadErrorStaysDismissedAndGoesAwayOnceLoadingWorks() async throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }
        let model = fixture.model
        defer { try? fixture.setRegistryReadable(true) }

        try fixture.setRegistryReadable(false)
        await model.start()
        #expect(model.errorMessage != nil)
        model.dismissErrorMessage()
        await model.refreshSessions()
        #expect(model.errorMessage == nil)

        try fixture.setRegistryReadable(true)
        await model.refreshSessions()
        try fixture.setRegistryReadable(false)
        await model.refreshSessions()
        #expect(model.errorMessage != nil)
        try fixture.setRegistryReadable(true)
        await model.refreshSessions()
        #expect(model.errorMessage == nil)
    }

    // MARK: - Auto Live Speak for new sessions

    @Test
    @MainActor
    func autoLiveSpeakEnablesSessionsAppearingAfterBaseline() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        let spy = LiveSpeakToastPresenterSpy()
        model.toastPresenter = spy
        model.autoLiveSpeakNewSessions = true

        await model.start()

        // Launch baseline: the session already running is "existing",
        // not "new" — no auto-enable, no toast.
        #expect(model.liveReadSessionIDs.isEmpty)
        #expect(spy.presentedSessions.isEmpty)

        // A session appearing after the baseline is a newcomer.
        let sessionTwoTranscript = fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2")
        let url = fixture.projectsRoot
            .appendingPathComponent("demo-project", isDirectory: true)
            .appendingPathComponent("session-2.jsonl", isDirectory: false)
        try sessionTwoTranscript.write(to: url, atomically: true, encoding: .utf8)
        try fixture.registry.start("session-2")
        await model.refreshSessions()

        #expect(model.liveReadSessionIDs == ["session-2"])
        #expect(spy.presentedSessions.map(\.id) == ["session-2"])

        // A newcomer is a newcomer once — the next refresh doesn't
        // re-enable or re-toast it.
        await model.refreshSessions()
        #expect(spy.presentedSessions.count == 1)

        // The toast's Turn Off action disables exactly that session.
        let turnOff = try #require(spy.turnOffActions.first)
        turnOff()
        #expect(model.liveReadSessionIDs.isEmpty)
    }

    @Test
    @MainActor
    func autoLiveSpeakOffLeavesNewcomersAlone() async throws {
        let fixture = try makeTestAppModel(transcripts: ["session-1.jsonl": fourMessageTranscript])
        defer { fixture.cleanup() }
        let model = fixture.model
        let spy = LiveSpeakToastPresenterSpy()
        model.toastPresenter = spy

        // Off is the default — no stored preference reads as disabled.
        #expect(!model.autoLiveSpeakNewSessions)

        await model.start()

        let sessionTwoTranscript = fourMessageTranscript.replacingOccurrences(of: "session-1", with: "session-2")
        let url = fixture.projectsRoot
            .appendingPathComponent("demo-project", isDirectory: true)
            .appendingPathComponent("session-2.jsonl", isDirectory: false)
        try sessionTwoTranscript.write(to: url, atomically: true, encoding: .utf8)
        try fixture.registry.start("session-2")
        await model.refreshSessions()

        #expect(model.sessions.count == 2)
        #expect(model.liveReadSessionIDs.isEmpty)
        #expect(spy.presentedSessions.isEmpty)
    }

    @Test
    @MainActor
    func autoLiveSpeakReArmsWatcherWhenTranscriptDoesNotExistYet() async throws {
        // The primary auto-Live-Speak case: a session registers at
        // launch BEFORE Claude writes any JSONL. The live-read
        // watcher's ENOENT retries are tuned for the atomic-rename
        // race and fail terminally on a not-yet-created file — the
        // pool must drop the dead watcher and re-arm it on the next
        // sessions refresh, or the auto-enabled session never speaks.
        let fileManager = FileManager.default
        let temporaryRoot = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-AppModelTests-\(UUID().uuidString)", isDirectory: true)
        let projectsRoot = temporaryRoot.appendingPathComponent("projects", isDirectory: true)
        try fileManager.createDirectory(at: projectsRoot, withIntermediateDirectories: true)
        let registryDirectory = temporaryRoot.appendingPathComponent("registry", isDirectory: true)
        try fileManager.createDirectory(at: registryDirectory, withIntermediateDirectories: true)
        let userDefaults = InMemoryUserDefaults()
        defer {
            try? fileManager.removeItem(at: temporaryRoot)
        }

        let liveReadWatcher = FakeTranscriptFileWatcher()
        let fakeDriver = FakeSpeechBackendDriver()
        let model = AppModel(
            storageService: ClaudeStorageService(projectsRoot: projectsRoot),
            codexStorageService: sandboxedCodexStorageService(),
            speechController: SpeechController(systemVoiceDriver: fakeDriver),
            userDefaults: userDefaults,
            selectedTranscriptWatcher: FakeTranscriptFileWatcher(),
            liveReadWatcherFactory: { liveReadWatcher },
            liveSessionRegistry: ClaudeSessionRegistry(directory: registryDirectory),
            keychain: KeychainStorage(service: "AgentsAloud-AppModelTests-\(UUID().uuidString)")
        )
        model.autoLiveSpeakNewSessions = true

        await model.start()
        #expect(model.sessions.isEmpty)

        // A session launches: registry entry exists, JSONL doesn't.
        let pid = ProcessInfo.processInfo.processIdentifier
        let entry = "{\"pid\":\(pid),\"sessionId\":\"fresh-session\",\"cwd\":\"/tmp/somewhere\",\"startedAt\":\(Int64(Date().timeIntervalSince1970 * 1000)),\"kind\":\"interactive\",\"entrypoint\":\"cli\",\"status\":\"idle\"}"
        try entry.write(to: registryDirectory.appendingPathComponent("\(pid).json"), atomically: true, encoding: .utf8)
        await model.refreshSessions()

        #expect(model.liveReadSessionIDs == ["fresh-session"])
        #expect(liveReadWatcher.startCount == 1)

        // Terminal ENOENT: the transcript still isn't on disk when
        // the watcher's rename-race retries run out.
        liveReadWatcher.emitFailure(.openFailed(fileName: "fresh-session.jsonl", errorNumber: ENOENT))

        // Prompt and first reply both land before the next refresh, along
        // with history a fork would copy in.
        let projectDirectory = projectsRoot.appendingPathComponent("-tmp-somewhere", isDirectory: true)
        try fileManager.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ id: String, _ role: String, secondsFromNow: TimeInterval) -> String {
            let timestamp = formatter.string(from: Date().addingTimeInterval(secondsFromNow))
            return "{\"type\":\"\(role)\",\"uuid\":\"\(id)\",\"timestamp\":\"\(timestamp)\",\"sessionId\":\"fresh-session\",\"message\":{\"role\":\"\(role)\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"\(id)\"}]}}\n"
        }
        try (line("copied-history", "assistant", secondsFromNow: -3600)
            + line("prompt", "user", secondsFromNow: 1)
            + line("first-reply", "assistant", secondsFromNow: 2))
            .write(to: projectDirectory.appendingPathComponent("fresh-session.jsonl"), atomically: true, encoding: .utf8)

        // The next refresh pass re-creates the watcher and speaks the reply.
        await model.refreshSessions()
        #expect(model.liveReadSessionIDs == ["fresh-session"])
        #expect(liveReadWatcher.startCount == 2)
        try await waitUntil { !fakeDriver.startedRequests.isEmpty }
        #expect(fakeDriver.startedRequests.map(\.messageID) == ["first-reply"])
    }

    @Test
    @MainActor
    func autoLiveSpeakSettingPersistsToUserDefaults() async throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }

        fixture.model.autoLiveSpeakNewSessions = true
        #expect(fixture.userDefaults.bool(forKey: "autoLiveSpeakNewSessions"))

        fixture.model.autoLiveSpeakNewSessions = false
        #expect(!fixture.userDefaults.bool(forKey: "autoLiveSpeakNewSessions"))
    }

    @Test
    @MainActor
    func codexRewriterUsesEvaluatedDefaults() throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }

        #expect(fixture.model.codexCLIModel == .gpt6Luna)
        #expect(fixture.model.codexCLIEffort == .low)
        #expect(fixture.model.codexCLIVerbosity == .low)
        #expect(!fixture.model.codexCLIFastModeEnabled)
    }

    @Test
    @MainActor
    func codexFastModePreferencePersistsAndRestores() throws {
        let fixture = try makeTestAppModel(configureUserDefaults: { userDefaults in
            userDefaults.set(true, forKey: "codexCLIFastModeEnabled")
        })
        defer { fixture.cleanup() }

        #expect(fixture.model.codexCLIFastModeEnabled)

        fixture.model.codexCLIFastModeEnabled = false
        #expect(!fixture.userDefaults.bool(forKey: "codexCLIFastModeEnabled"))
    }

    @Test @MainActor
    func changedRewriterInstructionsAreKeptUntilTheyMatchTheDefaultAgain() throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }
        let model = fixture.model
        #expect(model.rewriterInstructions == SpeechRewriterInstructions.defaultText)

        model.rewriterInstructions = "Read it like a pirate.\n"
        #expect(model.customRewriterInstructions == "Read it like a pirate.")
        #expect(fixture.userDefaults.string(forKey: "customRewriterInstructions") == "Read it like a pirate.")

        // Saving the default must not freeze it: later versions improve it.
        for restored in [SpeechRewriterInstructions.defaultText, " \n"] {
            model.rewriterInstructions = restored
            #expect(model.customRewriterInstructions == nil)
            #expect(fixture.userDefaults.string(forKey: "customRewriterInstructions") == nil)
            model.rewriterInstructions = "Something else."
        }
    }

    @Test @MainActor
    func choosingAModelSetsTheEffortThatSuitsIt() throws {
        let fixture = try makeTestAppModel()
        defer { fixture.cleanup() }
        let model = fixture.model
        #expect(model.claudeCLIModel == .sonnet)
        #expect(model.claudeCLIEffort == .low)
        model.claudeCLIEffort = .max
        model.claudeCLIModel = .opus
        #expect(model.claudeCLIEffort == .low)
        model.codexCLIEffort = .xhigh
        model.codexCLIModel = .gpt61Terra
        #expect(model.codexCLIEffort == .low)
    }

    @Test
    @MainActor
    func retiredCodexModelPreferencesMigrateToTheDefaultAndPersist() throws {
        #expect(!CodexCLIModel.retiredRawValues.isEmpty)
        for retired in CodexCLIModel.retiredRawValues {
            let fixture = try makeTestAppModel(configureUserDefaults: { userDefaults in
                userDefaults.set(retired, forKey: "codexCLIModel")
            })
            defer { fixture.cleanup() }

            #expect(CodexCLIModel(rawValue: retired) == nil)
            #expect(fixture.model.codexCLIModel == .defaultValue)
            #expect(
                fixture.userDefaults.string(forKey: "codexCLIModel")
                    == CodexCLIModel.defaultValue.rawValue
            )
        }
    }

    // MARK: - Fixtures

    private var initialTranscript: String {
        """
        {"type":"user","origin":{"kind":"human"},"uuid":"user-1","timestamp":"2026-04-17T17:00:00Z","sessionId":"session-1","cwd":"/Users/malo/Code/demo-project","message":{"role":"user","content":"Please review this branch."}}
        {"type":"assistant","uuid":"assistant-1","timestamp":"2026-04-17T17:00:01Z","sessionId":"session-1","message":{"role":"assistant","content":[{"type":"text","text":"Happy to."}]}}

        """
    }
}
