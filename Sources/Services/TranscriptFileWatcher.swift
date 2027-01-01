import Darwin
import Foundation

@MainActor
protocol TranscriptFileWatching: AnyObject {
    // Reports a change once as soon as a watch takes hold, then for every
    // write. Asking again for the file already being watched does nothing.
    func startWatching(
        fileURL: URL,
        onChange: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor @Sendable (TranscriptFileWatcherError) -> Void
    )
    func stop()
}

enum TranscriptFileWatcherError: LocalizedError, Equatable {
    case openFailed(fileName: String, errorNumber: Int32)

    var errorDescription: String? {
        switch self {
        case let .openFailed(fileName, errorNumber):
            let systemMessage = String(cString: strerror(errorNumber))
            return "\(fileName) (\(systemMessage))"
        }
    }
}

@MainActor
final class TranscriptFileWatcher: TranscriptFileWatching {
    // A successful arm owns both a watched URL and the DispatchSource on
    // its file descriptor. Bundling them keeps the two-optionals-that-
    // must-move-together invariant structural instead of enforced by
    // convention across stop() / armWatcher() / deinit.
    private struct ActiveWatch {
        let url: URL
        let source: DispatchSourceFileSystemObject
    }

    private var active: ActiveWatch?
    private var retryTask: Task<Void, Never>?

    func startWatching(
        fileURL: URL,
        onChange: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor @Sendable (TranscriptFileWatcherError) -> Void
    ) {
        guard active?.url != fileURL else {
            return
        }

        armWatcher(
            fileURL: fileURL,
            onChange: onChange,
            onFailure: onFailure
        )
    }

    private func armWatcher(
        fileURL: URL,
        onChange: @escaping @MainActor @Sendable () -> Void,
        onFailure: @escaping @MainActor @Sendable (TranscriptFileWatcherError) -> Void,
        retryCount: Int = 0
    ) {
        stop()

        let fileDescriptor = open(fileURL.path, O_EVTONLY)
        let openErrorNumber = errno
        guard fileDescriptor >= 0 else {
            // Brief retry window: Claude Code writes transcripts via atomic
            // temp-file rename, so open() can hit ENOENT in the millisecond
            // gap between the old file being unlinked and the new one
            // appearing. Three tries at 100ms covers that race; anything
            // persistent after 300ms is a real missing-file and surfaces
            // via onFailure.
            if openErrorNumber == ENOENT, retryCount < 3 {
                retryTask = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(100))
                    guard let self, !Task.isCancelled else {
                        return
                    }

                    self.armWatcher(
                        fileURL: fileURL,
                        onChange: onChange,
                        onFailure: onFailure,
                        retryCount: retryCount + 1
                    )
                }
                return
            }

            onFailure(.openFailed(fileName: fileURL.lastPathComponent, errorNumber: openErrorNumber))
            return
        }

        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .extend, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else {
                return
            }

            let events = source.data

            if events.contains(.rename) || events.contains(.delete) {
                // Rearm against the original path because rename/delete can orphan the current
                // file descriptor even when a replacement file shows up at the same location.
                self.armWatcher(
                    fileURL: fileURL,
                    onChange: onChange,
                    onFailure: onFailure
                )
                return
            }

            onChange()
        }
        source.setCancelHandler {
            close(fileDescriptor)
        }
        source.resume()

        active = ActiveWatch(url: fileURL, source: source)

        // Whatever the file already holds was written before anyone was
        // watching, and no event will announce it. That matters when it just
        // appeared, replaced the previous one, or moved here from another path.
        onChange()
    }

    func stop() {
        retryTask?.cancel()
        retryTask = nil
        active?.source.cancel()
        active = nil
    }

    deinit {
        retryTask?.cancel()
        active?.source.cancel()
    }
}
