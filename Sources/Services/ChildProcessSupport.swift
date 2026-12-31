import Darwin
import Foundation
import Synchronization

// What every subprocess this app runs (`say`, `claude`, `codex`) needs in
// order to fail or be cancelled without taking the app down or hanging it.
enum ChildProcess {
    // Writing to a child that already exited raises SIGPIPE, which kills the
    // whole app before any `catch` runs. With this set the write throws.
    static func throwInsteadOfSigPipe(_ handle: FileHandle) {
        _ = fcntl(handle.fileDescriptor, F_SETNOSIGPIPE, 1)
    }

    // SIGTERM, then SIGKILL for a child that ignores it.
    static func terminateThenKill(_ process: Process, gracePeriod: TimeInterval = 1) {
        guard process.isRunning else { return }
        let processIdentifier = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + gracePeriod) {
            guard process.isRunning, process.processIdentifier == processIdentifier else { return }
            _ = kill(processIdentifier, SIGKILL)
        }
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
