import Foundation
import OSLog
import SQLite3

// Read-only wrapper around Codex CLI's `~/.codex/state_5.sqlite`,
// specifically the `threads` table — which is the authoritative,
// 100%-coverage index of all Codex sessions on the user's machine.
//
// A single SELECT query gets us every field the sidebar needs (id,
// rollout_path, cwd, name, title, first user message, mtime), already
// filtered for archived runs and sub-agent rollouts. Walking
// ~/.codex/sessions/ can't replace it: names and archive state exist only
// here, and single rollouts reach 11 GB.
//
// We target current Codex, not older database schemas. Display names
// live in `threads.name` (migration 41, "threads name"); `title` can
// still contain the first prompt even after Codex names the session.
//
// On macOS this uses libsqlite3, the system C library shipped with
// the OS at /usr/lib/libsqlite3.dylib, exposed to Swift via the
// `SQLite3` module. No third-party dependency, no subprocess —
// just an in-process function call.
//
// Concurrent access: we don't read the live DB directly. Each
// loadThreads call snapshots the .sqlite + .sqlite-wal + .sqlite-shm
// files into a per-call temp directory and reads from the copy. See
// the comment block inside loadThreads for the why — neither
// SQLITE_OPEN_READONLY nor `?immutable=1` against the live DB gives
// us a correct read while Codex is actively writing.
// SQLITE_OPEN_NOMUTEX is fine because each call opens its own
// short-lived connection — no shared SQLite handle to protect.
//
// Plain class (not actor) because there's no per-instance mutable
// state worth serializing; the only stored property is how to find the
// database, which is `let`. Calling actors (CodexStorageService) provide all
// the serialization the rest of the system needs.
final class CodexThreadDatabase: Sendable {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "CodexThreadDatabase")

    // Earliest migration containing the columns this query requires;
    // this is a schema sanity check, not an older-version support promise.
    private static let minimumKnownMigration: Int64 = 41

    struct Row {
        let id: String
        let rolloutPath: String
        let cwd: String
        let name: String
        let title: String
        let firstUserMessage: String
        let updatedAt: Date
    }

    // The descriptions reach the user when there are no sessions to show.
    enum DBError: LocalizedError {
        case databaseUnavailable(URL)
        case schemaUnsupported(latestMigration: Int64)
        case sqlError(String)

        var errorDescription: String? {
            switch self {
            case .databaseUnavailable:
                return "Codex's session database is missing."
            case .schemaUnsupported:
                return "This version of Codex is too old. Update Codex to see its sessions."
            case let .sqlError(details):
                return "Couldn't read Codex's session database (\(details))."
            }
        }
    }

    private let locate: @Sendable () -> URL

    // Looked up again on every load: a Codex update can move the database while
    // this app is running, and the file it leaves behind still reads fine.
    init(
        codexDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    ) {
        locate = { Self.preferredDatabaseURL(codexDirectory: codexDirectory) }
    }

    init(path: URL) {
        locate = { path }
    }

    // Codex has moved its state DB in BOTH directions across versions:
    // `~/.codex/state_5.sqlite` → `~/.codex/sqlite/state_5.sqlite` (Codex.app
    // v149, schema migration 35, 2026-06), then BACK to the legacy path in a
    // later release (observed 2026-06-19). Each move leaves the old file
    // behind to go stale, so LOCATION is an unreliable signal — preferring
    // the `sqlite/` subdir whenever it exists silently froze the sidebar on
    // a stale 5-day-old DB after the move back. Pick whichever candidate was
    // written most recently instead.
    static func preferredDatabaseURL(codexDirectory: URL) -> URL {
        let relocated = codexDirectory
            .appendingPathComponent("sqlite", isDirectory: true)
            .appendingPathComponent("state_5.sqlite", isDirectory: false)
        let legacy = codexDirectory
            .appendingPathComponent("state_5.sqlite", isDirectory: false)
        let existing = [relocated, legacy].filter {
            FileManager.default.fileExists(atPath: $0.path)
        }
        // Neither present yet: default to legacy (Codex's current home).
        return existing.max(by: { freshness(of: $0) < freshness(of: $1) }) ?? legacy
    }

    // Most-recent write time for a SQLite DB, taking the max of the main
    // file and its -wal sidecar — active writes can live only in the WAL
    // until a checkpoint, so the bare .sqlite mtime can lag reality.
    private static func freshness(of databaseURL: URL) -> Date {
        let fileManager = FileManager.default
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        let dates = [databaseURL, walURL].compactMap { url in
            (try? fileManager.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
        return dates.max() ?? .distantPast
    }

    // The single query we run. Returns the 50 most-recent non-archived
    // non-sub-agent threads, newest first. No date cutoff here — the
    // caller (CodexStorageService) applies the recency window and the
    // minimum-count floor, the same policy split as the Claude side,
    // so the sidebar can pad from older sessions when recent ones are
    // sparse. 50 is comfortably more than any padding need.
    func loadThreads() throws -> [Row] {
        let path = locate()
        guard FileManager.default.fileExists(atPath: path.path) else {
            throw DBError.databaseUnavailable(path)
        }

        // Snapshot the live SQLite files (main + WAL + SHM) into a
        // private temp directory and read the copy. Two failure modes
        // ruled out the simpler approaches:
        //
        //   - Plain SQLITE_OPEN_READONLY against the live DB fails
        //     with SQLITE_CANTOPEN at prepare time because SQLite
        //     needs to write to -shm for WAL lock coordination, and
        //     Codex's writers hold locks on it. Reproduces from the
        //     CLI: `sqlite3 -readonly` fails identically.
        //   - `?mode=ro&immutable=1` against the live DB succeeds
        //     (tells SQLite to skip the WAL machinery entirely) but
        //     misses every write still sitting in the -wal file. In
        //     practice this lag is hours, not seconds: observed a
        //     3.8 MB -wal containing the user's last several hours of
        //     activity (renamed titles, current updated_at) while the
        //     main DB file's last checkpoint was 3+ hours stale —
        //     causing those sessions to show with old titles and
        //     wrong sort positions in the sidebar. Worse, the stale
        //     `updated_at` can drop sessions out of the `since:`
        //     window cutoff entirely, making them disappear.
        //
        // Snapshot-and-read sidesteps both: the copy isn't held by
        // anyone else, so we open it normally; copying the -wal/-shm
        // alongside the main file means SQLite reads everything
        // through the WAL exactly as Codex itself would. APFS clones
        // the files via copy-on-write, so the per-call disk cost is a
        // few inode operations, not megabytes. A torn WAL frame at
        // the tail (mid-Codex-write during the copy) is gracefully
        // handled — SQLite reads frames in order and stops at the
        // first invalid one. Worst case we miss the very latest
        // write; next refresh tick picks it up.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexDB-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let snapshotDB = tempDir.appendingPathComponent("state.sqlite", isDirectory: false)
        let snapshotWAL = snapshotDB.path + "-wal"
        let snapshotSHM = snapshotDB.path + "-shm"
        let liveWAL = path.path + "-wal"
        let liveSHM = path.path + "-shm"

        let fm = FileManager.default
        try fm.copyItem(atPath: path.path, toPath: snapshotDB.path)
        // Sidecar copies use try? — Codex can checkpoint and delete
        // -wal/-shm between the fileExists check and the copy. Losing
        // that race just means the snapshot reads the pre-checkpoint
        // main file: at most one 5s tick of staleness, self-corrected
        // on the next refresh, which beats failing the whole load.
        if fm.fileExists(atPath: liveWAL) {
            try? fm.copyItem(atPath: liveWAL, toPath: snapshotWAL)
        }
        if fm.fileExists(atPath: liveSHM) {
            try? fm.copyItem(atPath: liveSHM, toPath: snapshotSHM)
        }

        // Open the snapshot READ-WRITE, not read-only. The main file's
        // header says journal_mode=WAL, and SQLite refuses to open a
        // WAL database on a read-only connection unless a valid -shm
        // file already exists — the connection must otherwise build /
        // recover the shm index, which needs write access. When Codex
        // exits cleanly it checkpoints and deletes -wal/-shm, so the
        // snapshot is just the bare main file and a read-only open
        // fails with SQLITE_CANTOPEN at the first statement (observed
        // as "Could not read _sqlx_migrations: code=14"). The snapshot
        // is private to this call's temp dir, so letting SQLite write
        // its shm/recovery state there is harmless.
        var db: OpaquePointer?
        let openFlags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        let openResult = sqlite3_open_v2(snapshotDB.path, &db, openFlags, nil)
        guard openResult == SQLITE_OK, let db else {
            let message = sqlite3StatusMessage(db: db)
            sqlite3_close_v2(db)
            throw DBError.sqlError("sqlite3_open_v2 failed: \(openResult) (\(message))")
        }
        defer { sqlite3_close_v2(db) }

        // Extended result codes give diagnostic-friendly errors
        // (SQLITE_CANTOPEN_NOTEMPDIR, etc.) if something does go
        // wrong on prepare/step.
        sqlite3_extended_result_codes(db, 1)

        try validateSchemaVersion(db: db)

        // `has_user_event` looked like a useful "real conversation"
        // filter from the schema but turned out to be 0 on every
        // thread in practice — Codex never sets it to 1 in the
        // versions we've seen. Filtering on it killed the sidebar.
        // Live with the chance that a few empty-content sessions
        // appear; the user can click past them.
        //
        // Three subagent filters layered together because Codex Desktop
        // encodes "this is a sub-agent rollout, hide it from the user"
        // in three different shapes:
        //   - agent_nickname / agent_role columns (legacy guardian rows)
        //   - source as JSON object: `{"subagent":{"other":"guardian"}}`
        //   - source as JSON object: `{"subagent":"memory_consolidation"}`
        // `exec` threads are non-interactive `codex exec` runs, the Codex
        // counterpart of the `claude -p` runs the Claude registry reader
        // hides: scripts and other agents start them, and Live Speak would
        // read them out as if they were conversations.
        // `originator` catches runs Claude Code's Codex plugin starts (reviews,
        // rescues). They go through the app server, so their source is
        // `vscode`, the same as a conversation in the Codex app.
        // The CASE / json_valid guard keeps plain-string sources like
        // `vscode` (not valid JSON) from short-circuiting the predicate.
        // Don't drop any of these — see CodexThreadDatabaseTests.
        let sql = """
        SELECT id,
               rollout_path,
               cwd,
               COALESCE(name, ''),
               COALESCE(title, ''),
               COALESCE(first_user_message, ''),
               COALESCE(updated_at_ms, updated_at * 1000) AS updated_ms
        FROM threads
        WHERE archived = 0
          AND agent_nickname IS NULL
          AND agent_role IS NULL
          AND source <> 'exec'
          AND originator IS NOT 'Claude Code'
          AND CASE
                WHEN json_valid(source) THEN json_extract(source, '$.subagent') IS NULL
                ELSE 1
              END
        ORDER BY updated_ms DESC
        LIMIT 50;
        """

        var stmt: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepareResult == SQLITE_OK, let stmt else {
            sqlite3_finalize(stmt)
            throw DBError.sqlError("sqlite3_prepare_v2 failed: \(prepareResult) (\(sqlite3StatusMessage(db: db)))")
        }
        defer { sqlite3_finalize(stmt) }

        var rows: [Row] = []
        while true {
            let stepResult = sqlite3_step(stmt)
            switch stepResult {
            case SQLITE_ROW:
                let id = readText(stmt: stmt, column: 0)
                let rolloutPath = readText(stmt: stmt, column: 1)
                let cwd = readText(stmt: stmt, column: 2)
                let name = readText(stmt: stmt, column: 3)
                let title = readText(stmt: stmt, column: 4)
                let firstUserMessage = readText(stmt: stmt, column: 5)
                let updatedMs = sqlite3_column_int64(stmt, 6)
                rows.append(Row(
                    id: id,
                    rolloutPath: rolloutPath,
                    cwd: cwd,
                    name: name,
                    title: title,
                    firstUserMessage: firstUserMessage,
                    updatedAt: Date(timeIntervalSince1970: Double(updatedMs) / 1000)
                ))
            case SQLITE_DONE:
                return rows
            default:
                throw DBError.sqlError("sqlite3_step failed: \(stepResult) (\(sqlite3StatusMessage(db: db)))")
            }
        }
    }

    // MARK: - Internals

    private func validateSchemaVersion(db: OpaquePointer) throws {
        var stmt: OpaquePointer?
        let prepareResult = sqlite3_prepare_v2(db, "SELECT MAX(version) FROM _sqlx_migrations;", -1, &stmt, nil)
        guard prepareResult == SQLITE_OK, let stmt else {
            sqlite3_finalize(stmt)
            let msg = sqlite3StatusMessage(db: db)
            throw DBError.sqlError("Could not read _sqlx_migrations: code=\(prepareResult) msg=\(msg)")
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw DBError.sqlError("_sqlx_migrations had no rows")
        }
        let latest = sqlite3_column_int64(stmt, 0)

        if latest < Self.minimumKnownMigration {
            throw DBError.schemaUnsupported(latestMigration: latest)
        }
        // Don't reject newer migrations just because unrelated columns
        // changed. The SELECT still requires the current column names;
        // a breaking change fails the load like any other storage error.
    }

    private func readText(stmt: OpaquePointer, column: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: cString)
    }

    private func sqlite3StatusMessage(db: OpaquePointer?) -> String {
        guard let db, let msg = sqlite3_errmsg(db) else { return "<no message>" }
        return String(cString: msg)
    }
}
