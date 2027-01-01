import Foundation
import Testing
@testable import AgentsAloud

struct ChildProcessTests {
    // Like an npm-installed CLI: a script with the real program below it. Both
    // ignore a polite request to stop.
    private struct StubbornChild {
        let process = Process()
        let grandchildURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("stubborn-\(UUID().uuidString)")

        func launch(_ run: (Process) throws -> Void) async throws {
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", """
            trap '' TERM
            /bin/sh -c 'trap "" TERM; while :; do sleep 0.1; done' &
            echo $! > '\(grandchildURL.path)'
            wait
            """]
            try run(process)
            try await waitUntil { grandchildID != nil }
        }

        var grandchildID: pid_t? {
            (try? String(contentsOf: grandchildURL, encoding: .utf8))?.trimmedNonEmpty.flatMap { pid_t($0) }
        }

        var isGone: Bool {
            guard let grandchildID else { return false }
            return !process.isRunning && kill(grandchildID, 0) != 0
        }

        func cleanup() {
            if let grandchildID { kill(grandchildID, SIGKILL) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            try? FileManager.default.removeItem(at: grandchildURL)
        }
    }

    @Test
    func stoppingAChildStopsWhatItStarted() async throws {
        let child = StubbornChild()
        defer { child.cleanup() }
        try await child.launch { try $0.run() }

        ChildProcess.terminateThenKill(child.process, gracePeriod: 0.2)
        try await waitUntil(timeout: .seconds(3)) { child.isGone }
    }

    @Test
    func childrenStopWhenTheAppIsGone() async throws {
        let guardian = OrphanGuard()
        // The second starts while the guard's pipe is open. If it inherited the
        // pipe, it would hold open what the guard is waiting on.
        let children = [StubbornChild(), StubbornChild()]
        defer { children.forEach { $0.cleanup() } }
        for child in children {
            try await child.launch { try ChildProcess.launch($0, guardedBy: guardian) }
        }

        // All the guard sees of a quit, a crash or a kill.
        guardian.closePipe()
        try await waitUntil(timeout: .seconds(4)) { children.allSatisfy(\.isGone) }
    }

    @Test
    func aFinishedChildIsNotStoppedLater() async throws {
        let guardian = OrphanGuard()
        let finished = Process()
        finished.executableURL = URL(fileURLWithPath: "/bin/sleep")
        finished.arguments = ["0.3"]
        try ChildProcess.launch(finished, guardedBy: guardian)
        // Its number may soon belong to some other program.
        #expect(guardian.watchedProcessIDs == [finished.processIdentifier])
        try await waitUntil { guardian.watchedProcessIDs.isEmpty }
    }
}
