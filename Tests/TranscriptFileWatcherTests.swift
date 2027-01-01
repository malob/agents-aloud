import Foundation
import Testing
@testable import AgentsAloud

@MainActor
private final class WatcherRecorder {
    private(set) var changeCount = 0
    private(set) var failures: [TranscriptFileWatcherError] = []

    func recordChange() {
        changeCount += 1
    }

    func recordFailure(_ error: TranscriptFileWatcherError) {
        failures.append(error)
    }
}

struct TranscriptFileWatcherTests {
    @Test
    @MainActor
    func watcherRearmsAfterFileReplacement() async throws {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-TranscriptFileWatcherTests-\(UUID().uuidString)", isDirectory: true)
        let watchedFileURL = temporaryDirectory.appendingPathComponent("transcript.jsonl", isDirectory: false)
        let oldFileURL = temporaryDirectory.appendingPathComponent("transcript-old.jsonl", isDirectory: false)
        let watcher = TranscriptFileWatcher()
        let recorder = WatcherRecorder()

        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        try "initial".write(to: watchedFileURL, atomically: true, encoding: .utf8)
        defer {
            watcher.stop()
            try? fileManager.removeItem(at: temporaryDirectory)
        }

        watcher.startWatching(
            fileURL: watchedFileURL,
            onChange: {
                recorder.recordChange()
            },
            onFailure: { error in
                recorder.recordFailure(error)
            }
        )

        let countBeforeReplacement = recorder.changeCount

        // Nothing is written after the replacement, so only the watcher's own
        // announcement can report what the new file already holds.
        try fileManager.moveItem(at: watchedFileURL, to: oldFileURL)
        try "replacement".write(to: watchedFileURL, atomically: true, encoding: .utf8)
        try await waitUntil { recorder.changeCount > countBeforeReplacement }

        let countAfterReplacement = recorder.changeCount
        try append(" more", to: watchedFileURL)
        try await waitUntil { recorder.changeCount > countAfterReplacement }
        #expect(recorder.failures.isEmpty)
    }

    // A session's transcript can move to another folder. The first poll to
    // notice starts watching the new path, which may hold unseen messages.
    // Every later poll asks for the same path again and must stay quiet.
    @Test
    @MainActor
    func eachNewlyWatchedPathIsAnnouncedExactlyOnce() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-TranscriptFileWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let watcher = TranscriptFileWatcher()
        let recorder = WatcherRecorder()
        defer {
            watcher.stop()
            try? FileManager.default.removeItem(at: directory)
        }

        for (index, name) in ["before.jsonl", "after.jsonl"].enumerated() {
            let url = directory.appendingPathComponent(name, isDirectory: false)
            try "already here".write(to: url, atomically: false, encoding: .utf8)
            for _ in 0..<3 {
                watcher.startWatching(
                    fileURL: url,
                    onChange: { recorder.recordChange() },
                    onFailure: { recorder.recordFailure($0) }
                )
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(recorder.changeCount == index + 1)
        }
        #expect(recorder.failures.isEmpty)
    }

    @Test
    @MainActor
    func watcherReportsOpenFailureAfterRetries() async throws {
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-TranscriptFileWatcherTests-\(UUID().uuidString)", isDirectory: true)
        let missingFileURL = temporaryDirectory.appendingPathComponent("missing.jsonl", isDirectory: false)
        let watcher = TranscriptFileWatcher()
        let recorder = WatcherRecorder()

        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer {
            watcher.stop()
            try? fileManager.removeItem(at: temporaryDirectory)
        }

        watcher.startWatching(
            fileURL: missingFileURL,
            onChange: {
                recorder.recordChange()
            },
            onFailure: { error in
                recorder.recordFailure(error)
            }
        )

        // Retries: 3 × 100ms = ~300ms floor, but main-queue scheduling
        // under load can easily push this past 1s. 3s gives enough
        // headroom that CI flakes are caused by real bugs, not by the
        // test being tighter than the code it's exercising.
        try await waitUntil(timeout: .seconds(3)) {
            !recorder.failures.isEmpty
        }

        #expect(recorder.changeCount == 0)
        #expect(recorder.failures == [.openFailed(fileName: "missing.jsonl", errorNumber: ENOENT)])
    }

    @Test
    @MainActor
    func fileThatAppearsLaterReportsItsExistingContent() async throws {
        // Content written before the watch succeeds produces no file event,
        // both inside the retry window and after a reported failure.
        let fileManager = FileManager.default
        let temporaryDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("AgentsAloud-TranscriptFileWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: temporaryDirectory) }

        for waitsForFailure in [false, true] {
            let fileURL = temporaryDirectory.appendingPathComponent("late-\(waitsForFailure).jsonl", isDirectory: false)
            let watcher = TranscriptFileWatcher()
            defer { watcher.stop() }
            let recorder = WatcherRecorder()
            let watch = {
                watcher.startWatching(
                    fileURL: fileURL,
                    onChange: { recorder.recordChange() },
                    onFailure: { recorder.recordFailure($0) }
                )
            }

            watch()
            if waitsForFailure {
                try await waitUntil(timeout: .seconds(3)) { !recorder.failures.isEmpty }
            }
            try "prompt and reply".write(to: fileURL, atomically: false, encoding: .utf8)
            if waitsForFailure { watch() }

            try await waitUntil(timeout: .seconds(3)) { recorder.changeCount > 0 }
        }
    }

    private func append(_ string: String, to fileURL: URL) throws {
        let data = try #require(string.data(using: .utf8))
        let handle = try FileHandle(forWritingTo: fileURL)
        defer {
            try? handle.close()
        }

        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

}
