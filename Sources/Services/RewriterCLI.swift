import Foundation
import OSLog
import Synchronization

// What the two command-line rewriters share.
enum RewriterCLI {
    struct Failure: Error, Equatable {
        // For the log, which must not quote messages or what a CLI printed.
        enum Category: String {
            case cancelled
            case notFound = "command not found"
            case launch = "couldn't start"
            case input = "closed its input"
            case timeLimit = "time limit"
            case connection = "connection"
            case service = "error from the service"
            case exit = "exited early"
            case output = "unusable output"
        }

        let category: Category
        var exitStatus: Int32?
        // In words for the user. Can quote the CLI, so it's shown, not logged.
        let reason: String

        static let cancelled = Failure(category: .cancelled, reason: "Cancelled.")
    }

    // The child, shared by the worker that waits for it and the cancellation
    // handler that stops it. `Process` methods are thread-safe per Apple's docs.
    //
    // The flag covers the gap before launch: stopping a child that isn't
    // running yet does nothing, and the worker would then start it anyway. So
    // the worker checks the flag right before and right after launching.
    final class ProcessBox: @unchecked Sendable {
        let process = Process()
        private let cancelledFlag = Mutex(false)

        var isCancelled: Bool {
            cancelledFlag.withLock { $0 }
        }

        func terminate() {
            cancelledFlag.withLock { $0 = true }
            ChildProcess.terminateThenKill(process)
        }
    }

    // A pipe holds about 64 KB, so a longer message waits here until the CLI has
    // read some of it. One that never does is stopped, which ends the wait.
    static func send(_ text: String, to pipe: Pipe, of process: Process, timeLimit: TimeInterval) throws {
        let stop = DispatchWorkItem { ChildProcess.terminateThenKill(process) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeLimit, execute: stop)
        defer { stop.cancel() }
        ChildProcess.throwInsteadOfSigPipe(pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try pipe.fileHandleForWriting.close()
    }

    // One line per rewrite. None for a cancelled one: nothing went wrong.
    static func log(
        _ result: Result<String, Failure>,
        characterCount: Int,
        startedAt: ContinuousClock.Instant,
        settings: String,
        to logger: Logger
    ) {
        let milliseconds = Int((ContinuousClock.now - startedAt) / .milliseconds(1))
        switch result {
        case let .success(text):
            logger.info(
                "Rewrite finished in \(milliseconds, privacy: .public) ms: \(characterCount, privacy: .public) characters in, \(text.count, privacy: .public) out (\(settings, privacy: .public))"
            )
        case let .failure(failure) where failure.category == .cancelled:
            break
        case let .failure(failure):
            let status = failure.exitStatus.map { ", status \($0)" } ?? ""
            logger.error(
                "Rewrite failed after \(milliseconds, privacy: .public) ms: \(failure.category.rawValue, privacy: .public)\(status, privacy: .public), \(characterCount, privacy: .public) characters in (\(settings, privacy: .public))"
            )
        }
    }

    // How long to wait before speaking the source text instead. A failed
    // rewrite costs the listener some polish; waiting costs them silence, for
    // every message in the queue.
    //
    // It grows with the message because the model writes the whole thing out
    // again. Measured with the default models on 2026-12-31: GPT-6 Luna took at
    // most 4 s for a short message, 10 s for 2,000 characters, 19 s for 4,000
    // and 32 s for 7,900; Claude Sonnet needed half that for the long ones. The
    // limit leaves 1.7 to 3 times as much.
    static func timeLimit(characterCount: Int, effort: String?) -> TimeInterval {
        switch effort {
        case "low", "medium":
            return 10 + 6 * Double(characterCount) / 1000
        default:
            // Slower on purpose, and not measured: someone chose it in Settings.
            return max(60, 10 + 6 * Double(characterCount) / 1000)
        }
    }

    // A CLI's own explanation, cut down to what fits a notice: its first line,
    // or as much of that as the notice's four lines hold.
    static func shortReason(_ text: String) -> String? {
        let maximumLength = 120
        guard let line = text.trimmedNonEmpty?.split(whereSeparator: \.isNewline).first else { return nil }
        guard line.count > maximumLength else { return String(line).trimmedNonEmpty }
        let start = line.prefix(maximumLength)
        let lastSpace = start.lastIndex(of: " ") ?? start.endIndex
        return start[..<lastSpace] + "…"
    }
}
