import Foundation
import SQLite3
import Testing
@testable import AgentsAloud

struct CodexThreadDatabaseTests {
    @Test
    func loadThreadsFiltersSourceSubagentsBeforeLimit() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexThreadDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        try makeCodexStateDatabase(at: dbURL)

        let rows = try CodexThreadDatabase(path: dbURL).loadThreads()

        #expect(rows.map(\.id) == ["normal"])
    }

    @Test
    func loadSessionsUsesCodexNameInsteadOfFirstPromptTitle() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexTitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let writer = try openCodexStateDatabase(at: dbURL)
        defer { sqlite3_close_v2(writer) }
        try populateCodexStateDatabase(writer)

        // The reported session has a short name, while title still carries
        // the long first prompt. Neither title nor the rollout was renamed.
        let firstPrompt = "So I noticed recently while using this app, I don't know if it's as a result of some changes we made recently for other things that the rewriting doesn't seem to be doing its job anymore."
        try exec("""
            UPDATE threads SET name = 'Debug speech rewriting',
                title = \(sqlLiteral(firstPrompt)), first_user_message = \(sqlLiteral(firstPrompt))
            WHERE id = 'normal';
            """, db: writer)

        let row = try #require(CodexThreadDatabase(path: dbURL).loadThreads().first)
        #expect(row.name == "Debug speech rewriting")
        #expect(row.title == firstPrompt)

        let sessions = try await makeCodexStorageService(databaseURL: dbURL).loadSessions(minimumCount: 0)
        let session = try #require(sessions.first)
        #expect(session.summary == "Debug speech rewriting")
        #expect(session.firstPrompt == firstPrompt)
    }

    @Test
    func loadSessionsTrimsNamesAndPreservesTitleFallbacks() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexTitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let writer = try openCodexStateDatabase(at: dbURL)
        defer { sqlite3_close_v2(writer) }
        try populateCodexStateDatabase(writer)
        let service = makeCodexStorageService(databaseURL: dbURL)
        let cases: [(name: String?, title: String, prompt: String, expected: String)] = [
            (" \nDebug speech rewriting\t ", "First prompt preview", "First prompt", "Debug speech rewriting"),
            (nil, " \nExisting title\t ", "First prompt", "Existing title"),
            ("", "Existing title", "First prompt", "Existing title"),
            (" \n\t ", "Existing title", "First prompt", "Existing title"),
            (nil, " \n\t ", "  First prompt line\nSecond line", "First prompt line"),
            (nil, "", " \n\t ", "Session in project")
        ]

        for testCase in cases {
            try exec("""
                UPDATE threads SET name = \(sqlLiteral(testCase.name)),
                    title = \(sqlLiteral(testCase.title)), first_user_message = \(sqlLiteral(testCase.prompt))
                WHERE id = 'normal';
                """, db: writer)
            let sessions = try await service.loadSessions(minimumCount: 0)
            #expect(sessions.first?.summary == testCase.expected)
        }
    }

    @Test
    func loadSessionsPicksUpNameOnlyRenameStillInWAL() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexTitleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let writer = try openCodexStateDatabase(at: dbURL)
        defer { sqlite3_close_v2(writer) }
        try populateCodexStateDatabase(writer)
        try exec("""
            UPDATE threads SET name = 'Before rename' WHERE id = 'normal';
            PRAGMA wal_checkpoint(TRUNCATE);
            """, db: writer)
        let checkpointedBytes = try Data(contentsOf: dbURL)
        let service = makeCodexStorageService(databaseURL: dbURL)
        let beforeSessions = try await service.loadSessions(minimumCount: 0)
        let before = try #require(beforeSessions.first)
        #expect(before.summary == "Before rename")

        try exec("UPDATE threads SET name = 'After rename' WHERE id = 'normal';", db: writer)
        // The main file remains stale: only a WAL-aware snapshot can see
        // this rename. No activity timestamp or rollout change is involved.
        #expect(try Data(contentsOf: dbURL) == checkpointedBytes)
        let walURL = URL(fileURLWithPath: dbURL.path + "-wal")
        #expect(try Data(contentsOf: walURL).count > 32)

        let afterSessions = try await service.loadSessions(minimumCount: 0)
        let after = try #require(afterSessions.first)
        #expect(after.summary == "After rename")
        #expect(after.id == before.id)
        #expect(after.modifiedAt == before.modifiedAt)
        #expect(after.firstPrompt == before.firstPrompt)
        #expect(after.transcriptURL == before.transcriptURL)
    }

    // "No Codex here" and "couldn't read Codex's list" must stay apart: the
    // caller keeps its last known sessions only for the second.
    @Test
    func missingDatabaseMeansNoSessionsButAnUnreadableOneThrows() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexUnreadableTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let service = makeCodexStorageService(databaseURL: dbURL)

        #expect(try await service.loadSessions(minimumCount: 0).isEmpty)

        try Data("not a database".utf8).write(to: dbURL)
        await #expect(throws: CodexThreadDatabase.DBError.self) {
            try await service.loadSessions(minimumCount: 0)
        }

        // A Codex whose index has no `name` column yet.
        try FileManager.default.removeItem(at: dbURL)
        let writer = try openCodexStateDatabase(at: dbURL)
        try exec("CREATE TABLE _sqlx_migrations (version INTEGER); INSERT INTO _sqlx_migrations VALUES (40);", db: writer)
        sqlite3_close_v2(writer)
        await #expect(throws: CodexThreadDatabase.DBError.self) {
            try await service.loadSessions(minimumCount: 0)
        }
    }

    // Codex v149 relocated state_5.sqlite into a `sqlite/`
    // subdirectory; the old top-level path lingers and goes stale.
    // Prefer the relocated DB when it exists, else the legacy path.
    @Test
    func preferredDatabaseURLPicksFreshestNotLocation() throws {
        let fileManager = FileManager.default
        let codexDir = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexPathTests-\(UUID().uuidString)", isDirectory: true)
        let sqliteDir = codexDir.appendingPathComponent("sqlite", isDirectory: true)
        try fileManager.createDirectory(at: sqliteDir, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: codexDir) }

        let legacy = codexDir.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let relocated = sqliteDir.appendingPathComponent("state_5.sqlite", isDirectory: false)

        func write(_ url: URL, modified: Date) throws {
            try Data().write(to: url)
            try fileManager.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        }

        // Neither present yet → legacy (Codex's current default home).
        #expect(CodexThreadDatabase.preferredDatabaseURL(codexDirectory: codexDir) == legacy)

        // Legacy only.
        try write(legacy, modified: Date(timeIntervalSince1970: 1_000_000))
        #expect(CodexThreadDatabase.preferredDatabaseURL(codexDirectory: codexDir) == legacy)

        // Both present, relocated newer (the v149 era) → relocated wins.
        try write(relocated, modified: Date(timeIntervalSince1970: 2_000_000))
        #expect(CodexThreadDatabase.preferredDatabaseURL(codexDirectory: codexDir) == relocated)

        // The reported regression: Codex moved BACK to legacy, leaving a
        // STALE relocated file behind. Freshness must win over location —
        // the newer legacy DB is chosen despite the subdir file existing.
        try write(legacy, modified: Date(timeIntervalSince1970: 3_000_000))
        #expect(CodexThreadDatabase.preferredDatabaseURL(codexDirectory: codexDir) == legacy)
    }

    @Test
    func aDatabaseThatCannotBeOpenedSaysWhy() throws {
        // SQLite refuses to open a folder, unlike a file with junk in it,
        // which only fails at the first query.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexUnopenable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let error = #expect(throws: CodexThreadDatabase.DBError.self) {
            try CodexThreadDatabase(path: folder).loadThreads()
        }
        #expect(error?.localizedDescription.contains("unable to open database file") == true)
    }

    // Codex can move its database while this app is running, and the old file
    // stays behind, still readable, never changing again.
    @Test
    func loadThreadsFollowsADatabaseThatMoves() throws {
        let fileManager = FileManager.default
        let codexDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexMoveTests-\(UUID().uuidString)", isDirectory: true)
        let subdirectory = codexDirectory.appendingPathComponent("sqlite", isDirectory: true)
        try fileManager.createDirectory(at: subdirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: codexDirectory) }
        let before = codexDirectory.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let after = subdirectory.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let database = CodexThreadDatabase(codexDirectory: codexDirectory)

        try makeCodexStateDatabase(at: before)
        #expect(try database.loadThreads().map(\.id) == ["normal"])

        for suffix in ["", "-wal", "-shm"] where fileManager.fileExists(atPath: before.path + suffix) {
            try fileManager.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-60)],
                ofItemAtPath: before.path + suffix
            )
        }
        let writer = try openCodexStateDatabase(at: after)
        defer { sqlite3_close_v2(writer) }
        try populateCodexStateDatabase(writer)
        try exec("UPDATE threads SET id = 'after-the-move' WHERE id = 'normal';", db: writer)
        #expect(try database.loadThreads().map(\.id) == ["after-the-move"])
    }

    // Regression: Codex leaves the DB in WAL journal mode. When it
    // exits cleanly, SQLite checkpoints and DELETES the -wal/-shm
    // sidecars, leaving a bare main file whose header still says WAL.
    // A read-only connection cannot open that file (it would need to
    // create the -shm index, which needs write access), so the
    // snapshot must be opened read-write or every load fails with
    // SQLITE_CANTOPEN.
    @Test
    func loadThreadsOpensCheckpointedWALDatabaseWithoutSidecars() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexThreadDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        try makeCodexStateDatabase(at: dbURL)

        // Closing the fixture's connection checkpoints the WAL into
        // the main file, but Apple's system SQLite persists the (now
        // drained) sidecar files on close, unlike Codex's bundled
        // SQLite which deletes them. Remove them explicitly to
        // reproduce the state a cleanly-exited Codex leaves behind:
        // a bare main file whose header still says WAL.
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        let rows = try CodexThreadDatabase(path: dbURL).loadThreads()

        #expect(rows.map(\.id) == ["normal"])
    }

    // The other half of the snapshot contract: while a writer holds
    // the DB open, committed rows live in the -wal file (the main
    // file may not even contain the schema yet). The snapshot must
    // copy the sidecars and read through them, or it sees a stale /
    // empty database. This pins the original WAL-staleness fix.
    @Test
    func loadThreadsSeesRowsStillInWALWhileWriterIsOpen() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexThreadDatabaseTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let dbURL = temporaryRoot.appendingPathComponent("state_5.sqlite", isDirectory: false)
        let writer = try openCodexStateDatabase(at: dbURL)
        defer { sqlite3_close_v2(writer) }
        try populateCodexStateDatabase(writer)

        // With the writer still open, nothing has been checkpointed:
        // the schema and rows are only reachable through the -wal.
        #expect(FileManager.default.fileExists(atPath: dbURL.path + "-wal"))

        let rows = try CodexThreadDatabase(path: dbURL).loadThreads()

        #expect(rows.map(\.id) == ["normal"])
    }
}

private enum TestSQLiteError: Error {
    case openFailed(String)
    case execFailed(String)
}

private func makeCodexStateDatabase(at url: URL) throws {
    let db = try openCodexStateDatabase(at: url)
    defer { sqlite3_close_v2(db) }
    try populateCodexStateDatabase(db)
}

private func makeCodexStorageService(databaseURL: URL) -> CodexStorageService {
    CodexStorageService(threadDatabase: CodexThreadDatabase(path: databaseURL))
}

private func sqlLiteral(_ value: String?) -> String {
    guard let value else { return "NULL" }
    return "'\(value.replacingOccurrences(of: "'", with: "''"))'"
}

private func openCodexStateDatabase(at url: URL) throws -> OpaquePointer {
    var db: OpaquePointer?
    let openResult = sqlite3_open(url.path, &db)
    guard openResult == SQLITE_OK, let db else {
        defer { sqlite3_close_v2(db) }
        throw TestSQLiteError.openFailed(sqliteMessage(db))
    }
    return db
}

private func populateCodexStateDatabase(_ db: OpaquePointer) throws {
    try exec(
        """
        PRAGMA journal_mode=WAL;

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
            id, rollout_path, cwd, title, first_user_message,
            updated_at, updated_at_ms, archived, agent_nickname, agent_role, source
        ) VALUES
            (
                'guardian',
                '/tmp/guardian.jsonl',
                '/tmp/project',
                'Guardian approval check',
                'The following is the Codex agent history...',
                3000,
                3000000,
                0,
                NULL,
                NULL,
                '{"subagent":{"other":"guardian"}}'
            ),
            (
                'memory',
                '/tmp/memory.jsonl',
                '/tmp/project',
                'Memory consolidation',
                'Consolidate memories',
                2000,
                2000000,
                0,
                NULL,
                NULL,
                '{"subagent":"memory_consolidation"}'
            ),
            (
                'exec-run',
                '/tmp/exec-run.jsonl',
                '/tmp/project',
                'Scripted review',
                'Review this diff',
                4000,
                4000000,
                0,
                NULL,
                NULL,
                'exec'
            ),
            (
                'normal',
                '/tmp/normal.jsonl',
                '/tmp/project',
                'Normal thread',
                'Build the thing',
                1000,
                1000000,
                0,
                NULL,
                NULL,
                'vscode'
            );

        INSERT INTO threads (
            id, rollout_path, cwd, title, first_user_message,
            updated_at, updated_at_ms, source, originator
        ) VALUES (
            'claude-code-review', '/tmp/review.jsonl', '/tmp/project',
            'Plugin review', 'Review this diff', 5000, 5000000, 'vscode', 'Claude Code'
        );
        UPDATE threads SET originator = 'Codex Desktop' WHERE id = 'guardian';
        """,
        db: db
    )
}

private func exec(_ sql: String, db: OpaquePointer) throws {
    var errorMessage: UnsafeMutablePointer<CChar>?
    let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
    guard result == SQLITE_OK else {
        let message = errorMessage.map { String(cString: $0) } ?? sqliteMessage(db)
        sqlite3_free(errorMessage)
        throw TestSQLiteError.execFailed(message)
    }
}

private func sqliteMessage(_ db: OpaquePointer?) -> String {
    guard let db, let message = sqlite3_errmsg(db) else { return "<no sqlite message>" }
    return String(cString: message)
}
