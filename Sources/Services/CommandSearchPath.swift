import Foundation
import Synchronization

// Where to look for the command-line tools the user installed.
//
// An app opened from Finder doesn't get the PATH of the user's terminal, only
// /usr/bin and the like. The tools aren't there, and neither is what they may
// need: `codex` from npm is a script that looks for `node` on its own PATH. So
// the login shell is asked for its PATH, and the children get it too.
final class CommandSearchPath: Sendable {
    static let shared = CommandSearchPath()

    // Searched last. They find most installs without waiting for the shell, and
    // still work if it can't be read.
    private static let commonDirectories: [String] = {
        let home = NSHomeDirectory()
        return [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.nix-profile/bin",
            "/etc/profiles/per-user/\(NSUserName())/bin",
            "/run/current-system/sw/bin",
            "/usr/bin",
            "/bin",
        ]
    }()

    private let inherited: [String]
    private let common: [String]
    private let loginShell: LoginShell?
    private let fromLoginShell = Mutex<[String]>([])
    private let reading = Mutex<Task<Void, Never>?>(nil)

    init(
        inheritedPath: String? = ProcessInfo.processInfo.environment["PATH"],
        commonDirectories: [String] = CommandSearchPath.commonDirectories,
        loginShell: LoginShell? = .current
    ) {
        inherited = Self.absoluteEntries(of: inheritedPath ?? "")
        common = commonDirectories
        self.loginShell = loginShell
    }

    // Reads the shell in the background, once. Shells can take a second or more
    // to start, so this is called well before the first message needs it.
    func prepare() {
        _ = readLoginShell()
    }

    // Waits for the shell only if the command would otherwise not be found, or
    // is a script, which may need something only the shell's PATH has.
    func locate(_ command: String) async -> URL? {
        if let url = find(command), !isScript(url) { return url }
        await readLoginShell().value
        return find(command)
    }

    // What is known right now.
    func find(_ command: String) -> URL? {
        directories
            .map { URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(command) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    var directories: [String] {
        var seen = Set<String>()
        return (inherited + fromLoginShell.withLock { $0 } + common).filter { seen.insert($0).inserted }
    }

    func childEnvironment() -> [String: String] {
        ProcessInfo.processInfo.environment
            .merging(["PATH": directories.joined(separator: ":")]) { $1 }
    }

    // A relative entry means a different place for every working folder, and
    // would run whatever a folder happens to hold.
    fileprivate static func absoluteEntries(of path: String) -> [String] {
        path.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
    }

    private func readLoginShell() -> Task<Void, Never> {
        reading.withLock { task in
            if let task { return task }
            let new = Task.detached(priority: .userInitiated) { [self] in
                let entries = await loginShell?.readPath() ?? []
                fromLoginShell.withLock { $0 = entries }
            }
            task = new
            return new
        }
    }

    private func isScript(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 2)) == Data("#!".utf8)
    }
}

struct LoginShell: Sendable {
    let executableURL: URL
    var environment = ProcessInfo.processInfo.environment
    var timeout: TimeInterval = 5

    // From the user's account. SHELL can be missing, or left by another program.
    static let current: LoginShell? = {
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        guard getpwuid_r(getuid(), &entry, &buffer, buffer.count, &result) == 0,
              result != nil, let shell = entry.pw_shell else { return nil }
        return LoginShell(executableURL: URL(fileURLWithPath: String(cString: shell)))
    }()

    // Empty if the shell can't be read in time.
    func readPath() async -> [String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readPathBlocking())
            }
        }
    }

    private func readPathBlocking() -> [String] {
        // Startup files can print anything, so the answer is fenced in. Only
        // plain commands: the shell may be fish, where `$PATH` and quoting
        // don't work as they do in zsh.
        let fence = "agents-aloud-\(UUID().uuidString)"
        let process = Process()
        process.executableURL = executableURL
        // Interactive too, because many people set PATH in .zshrc, which zsh
        // otherwise skips.
        process.arguments = ["-l", "-i", "-c", "/bin/echo \(fence); /usr/bin/printenv PATH; /bin/echo \(fence)"]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        let output = ChildOutputCollector(pipe)

        let exited = DispatchSemaphore(value: 0)
        guard (try? ChildProcess.launch(process, onExit: { exited.signal() })) != nil else {
            output.stop()
            return []
        }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            output.stop()
            ChildProcess.terminateThenKill(process)
            return []
        }

        let parts = String(decoding: output.finish(), as: UTF8.self).components(separatedBy: fence)
        guard parts.count == 3 else { return [] }
        return CommandSearchPath.absoluteEntries(of: parts[1].trimmed)
    }
}
