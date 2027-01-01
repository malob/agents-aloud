import Darwin
import Foundation
import OSLog
import Synchronization

// Reader for Claude Code's live-session registry: ~/.claude/sessions/
// holds one JSON file per running process, named <pid>.json, written
// by the CLI on launch, heartbeated with status updates, and removed
// on clean exit. This is the same data `claude agents --json` prints,
// read directly so the sidebar gets it without spawning a subprocess.
//
// Hard-won facts about the registry (verified empirically
// against claude CLI 2.1.17x, 2026-06):
//
// - `entrypoint` is the field that separates real conversations from
//   noise. Interactive terminal sessions are "cli", the desktop app
//   is "claude-desktop", and `claude --print` runs register as
//   "sdk-cli" — with `kind` still claiming "interactive"(!). This
//   app's own speech rewriter spawns `claude --print` per message,
//   so without the sdk-cli exclusion the sidebar would flash a
//   phantom session on every rewrite.
//
// - `entrypoint` is inherited through the environment, so a headless
//   `claude -p` started from inside a desktop-app session also claims
//   "claude-desktop". The desktop app stamps the sessions it hosts with
//   `hostSessionId`, and those children lack it. (An inherited "cli"
//   doesn't leak: such runs still register as "sdk-cli". Checked against
//   CLI 2.1.358, 2026-12.)
//
// - Files can outlive crashed processes (cleanup is on clean exit
//   only), so every entry is validated with kill(pid, 0) before use.
//   `procStart` exists as a PID-reuse guard; at macOS PID-recycling
//   rates the kill check alone is adequate for a sidebar.
//
// - Terminal /name and desktop-app titles both land in `name`.
//   Unnamed sessions fall back to transcript-derived titles.
//
// - Since CLI 2.1.19x (2026-07) every session gets an auto-derived
//   slug name ("malos-23", "claude-code-voice-d2") tagged
//   `nameSource: "derived"`; explicit /name entries carry no
//   nameSource field. A name is only worth surfacing when it encodes
//   user intent, so derived names are dropped here — otherwise the
//   slug shadows the richer transcript title chain (custom-title →
//   ai-title → first prompt). Absent or unknown nameSource is
//   trusted, so a future explicit marker (e.g. "user") keeps working.
//
// - Files are rewritten in place, truncated first, so a read can find one
//   empty or cut short.
final class ClaudeSessionRegistry: Sendable {
    private static let logger = Logger(subsystem: "me.malob.agentsaloud", category: "SessionRegistry")

    // Entrypoints that represent a conversation the user is actually
    // having. Exclude-by-default for anything else: the known
    // pollution case is "sdk-cli" (--print / SDK runs, including our
    // own rewriter), and future automation entrypoints are more
    // likely to be noise than conversations.
    private static let conversationEntrypoints: Set<String> = ["cli", "claude-desktop"]

    let directory: URL
    private let waitBeforeRereading: @Sendable () -> Void
    // What each file held when it could last be read.
    private let lastReadable = Mutex<[URL: RegistryEntry]>([:])

    init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("sessions", isDirectory: true),
        waitBeforeRereading: @escaping @Sendable () -> Void = { Thread.sleep(forTimeInterval: 0.005) }
    ) {
        self.directory = directory
        self.waitBeforeRereading = waitBeforeRereading
    }

    // Returns nil when the registry directory doesn't exist — the
    // signal that this claude version doesn't maintain one and the
    // caller should fall back to the transcript-walk source. An
    // existing-but-empty directory returns [] and means exactly what
    // it says: nothing is running.
    func loadLiveSessions() -> [LiveClaudeSession]? {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        var sessions: [LiveClaudeSession] = []
        for entry in readEntries(in: files.filter { $0.pathExtension == "json" }) {
            guard let entrypoint = entry.entrypoint,
                  Self.conversationEntrypoints.contains(entrypoint),
                  entrypoint != "claude-desktop" || entry.hostSessionId != nil else {
                continue
            }

            // kill(pid, 0) delivers no signal but performs the
            // existence check; EPERM still means "alive, not ours".
            guard kill(entry.pid, 0) == 0 || errno == EPERM else {
                Self.logger.debug("Skipping stale registry entry for dead pid \(entry.pid, privacy: .public)")
                continue
            }

            sessions.append(LiveClaudeSession(
                pid: entry.pid,
                sessionID: entry.sessionId,
                cwd: entry.cwd,
                name: entry.nameSource == "derived" ? nil : entry.name?.trimmedNonEmpty,
                activity: entry.status.flatMap(LiveClaudeSession.Activity.init(rawValue:)),
                startedAt: Date(timeIntervalSince1970: Double(entry.startedAt) / 1000)
            ))
        }
        return Self.oneEntryPerSession(sessions)
    }

    // A session missing from the list for a single refresh loses its Live Speak
    // setting, so a file that can't be read isn't taken to mean it ended: read
    // it again once Claude Code has had time to finish writing, then make do
    // with what it last held. The caller still checks that the process is alive.
    private func readEntries(in files: [URL]) -> [RegistryEntry] {
        var entries: [URL: RegistryEntry] = [:]
        for file in files { entries[file] = Self.readEntry(at: file) }

        var unreadable = files.filter { entries[$0] == nil }
        if !unreadable.isEmpty {
            waitBeforeRereading()
            for file in unreadable { entries[file] = Self.readEntry(at: file) }
            unreadable.removeAll { entries[$0] != nil || !FileManager.default.fileExists(atPath: $0.path) }
        }

        return lastReadable.withLock { lastReadable in
            for file in unreadable {
                Self.logger.debug("Unreadable registry entry \(file.lastPathComponent, privacy: .public)")
                entries[file] = lastReadable[file]
            }
            lastReadable = entries
            return files.compactMap { entries[$0] }
        }
    }

    private static func readEntry(at file: URL) -> RegistryEntry? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(RegistryEntry.self, from: $0) }
    }

    // Resuming a session in a second terminal registers a second process for
    // it. The sidebar needs one row per session, so the busy process wins,
    // then the newest.
    private static func oneEntryPerSession(_ entries: [LiveClaudeSession]) -> [LiveClaudeSession] {
        let preferred = Dictionary(grouping: entries, by: \.sessionID).compactMapValues { entries in
            entries.max { a, b in
                let aBusy = a.activity == .busy, bBusy = b.activity == .busy
                return aBusy == bBusy ? a.startedAt < b.startedAt : bBusy
            }
        }
        return entries.filter { preferred[$0.sessionID] == $0 }
    }

    // Claude Code's mapping from a session's cwd to its directory
    // under ~/.claude/projects/: every non-alphanumeric character
    // becomes '-'. Verified against real examples including
    // /Users/malo/.config/nix-config -> -Users-malo--config-nix-config
    // (the dot produces the double dash) and underscores in
    // /private/var/folders paths also becoming dashes.
    static func projectDirectoryName(forCWD cwd: String) -> String {
        String(cwd.map { character in
            character.isASCII && (character.isLetter || character.isNumber) ? character : "-"
        })
    }

    private struct RegistryEntry: Decodable {
        let pid: Int32
        let sessionId: String
        let cwd: String
        let startedAt: Int64
        let entrypoint: String?
        let hostSessionId: String?
        let name: String?
        let nameSource: String?
        let status: String?
    }
}
