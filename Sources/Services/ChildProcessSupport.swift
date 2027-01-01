import Darwin
import Foundation
import Synchronization

// What every subprocess this app runs (`say`, `claude`, `codex`) needs in
// order to fail or be cancelled without taking the app down, hanging it, or
// staying behind.
enum ChildProcess {
    // Starts a child that must not outlive the app.
    static func launch(
        _ process: Process,
        guardedBy guardian: OrphanGuard = .shared,
        onExit: @escaping @Sendable () -> Void = {}
    ) throws {
        process.terminationHandler = { process in
            guardian.release(process.processIdentifier)
            onExit()
        }
        try process.run()
        guardian.watch(process.processIdentifier)
    }

    // For work that waits for a child. Everything async shares about as many
    // threads as there are cores, and one that waits is lost to the rest.
    static func onWaitingThread<Value: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable () -> Value
    ) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: qos).async { continuation.resume(returning: work()) }
        }
    }

    // Writing to a child that already exited raises SIGPIPE, which kills the
    // whole app before any `catch` runs. With this set the write throws.
    static func throwInsteadOfSigPipe(_ handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    // SIGTERM, then SIGKILL for a child that ignores it.
    static func terminateThenKill(_ process: Process, gracePeriod: TimeInterval = 1) {
        guard process.isRunning else { return }
        let processIdentifier = process.processIdentifier
        signal(processIdentifier, SIGTERM)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + gracePeriod) {
            guard process.isRunning, process.processIdentifier == processIdentifier else { return }
            signal(processIdentifier, SIGKILL)
        }
    }

    // `Process` starts each child in a process group of its own. Signalling the
    // group reaches what the child started too: a CLI installed with npm is a
    // script with the real program below it.
    private static func signal(_ processIdentifier: pid_t, _ signal: Int32) {
        let leadsItsGroup = getpgid(processIdentifier) == processIdentifier
        _ = kill(leadsItsGroup ? -processIdentifier : processIdentifier, signal)
    }
}

// Stops the children when the app goes away. Left alone, a CLI carries on until
// the model answers, which can take minutes.
//
// A handler for quitting wouldn't run in a crash or a `kill`, so this is a small
// shell process at the other end of a pipe. However the app ends, the pipe
// closes, and the shell stops whatever it was told about and not told to forget.
final class OrphanGuard: @unchecked Sendable {
    static let shared = OrphanGuard()

    private static let script = """
    children=" "
    while read -r action child; do
        case "$action" in
            watch) children="$children$child " ;;
            release) children="${children%% $child *} ${children#* $child }" ;;
        esac
    done
    for child in $children; do kill -TERM -- "-$child"; done
    [ "$children" = " " ] || sleep 1
    for child in $children; do kill -KILL -- "-$child"; done
    """

    // Serial, so a release can't overtake its watch, and off the caller's
    // thread, so a rewrite never waits for it.
    private let queue = DispatchQueue(label: "me.malob.agentsaloud.orphan-guard", qos: .userInitiated)
    private var shell: Process?
    private var pipe: FileHandle?
    private var watched: Set<pid_t> = []
    private var releasedEarly: Set<pid_t> = []

    var watchedProcessIDs: Set<pid_t> { queue.sync { watched } }

    func watch(_ processIdentifier: pid_t) {
        queue.async { [self] in
            // A child can be gone before its launch has returned.
            guard releasedEarly.remove(processIdentifier) == nil else { return }
            watched.insert(processIdentifier)
            if shell?.isRunning != true {
                startShell()
                watched.forEach { send("watch", $0) }
            } else {
                send("watch", processIdentifier)
            }
        }
    }

    func release(_ processIdentifier: pid_t) {
        queue.async { [self] in
            guard watched.remove(processIdentifier) != nil else {
                releasedEarly.insert(processIdentifier)
                return
            }
            send("release", processIdentifier)
        }
    }

    // What the end of the app looks like from the other side.
    func closePipe() {
        queue.sync {
            try? pipe?.close()
            pipe = nil
        }
    }

    private func startShell() {
        let shell = Process()
        let input = Pipe()
        // Not `sh`, which can be set to dash, whose `kill` can't signal groups.
        shell.executableURL = URL(fileURLWithPath: "/bin/bash")
        shell.arguments = ["-c", Self.script]
        shell.standardInput = input
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        ChildProcess.throwInsteadOfSigPipe(input.fileHandleForWriting)
        pipe = nil
        guard (try? shell.run()) != nil else { return }
        self.shell = shell
        pipe = input.fileHandleForWriting
    }

    private func send(_ action: String, _ processIdentifier: pid_t) {
        try? pipe?.write(contentsOf: Data("\(action) \(processIdentifier)\n".utf8))
    }
}

// Collects one of a child's output pipes as it runs. Pipes hold only ~64 KB,
// so a child whose output nobody reads blocks and never exits.
final class ChildOutputCollector: Sendable {
    private let handle: FileHandle
    private let data = Mutex(Data())
    private let ended = DispatchSemaphore(value: 0)

    init(_ pipe: Pipe) {
        handle = pipe.fileHandleForReading
        handle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                self?.ended.signal()
                return
            }
            self?.data.withLock { $0.append(chunk) }
        }
    }

    // Call after the child exits. Its last bytes can still be in flight, so
    // this waits for the end of the pipe, but only briefly: a grandchild that
    // inherited the pipe can hold it open long after.
    func finish(timeout: TimeInterval = 0.5) -> Data {
        _ = ended.wait(timeout: .now() + timeout)
        stop()
        return data.withLock { $0 }
    }

    func stop() {
        handle.readabilityHandler = nil
    }
}
