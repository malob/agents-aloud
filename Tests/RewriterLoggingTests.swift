import Foundation
import OSLog
import Testing
@testable import AgentsAloud

// The system log is readable by every admin on the Mac and ends up in
// diagnostic reports, so it's no place for anyone's conversations.
//
// One at a time, and on a thread of its own: reading the log takes a second or
// more, and doing that on the threads tasks share held up every other test.
@Suite(.serialized)
struct RewriterLoggingTests {
    private func logged(since start: Date) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result {
                    let store = try OSLogStore(scope: .currentProcessIdentifier)
                    return try store
                        .getEntries(
                            at: store.position(date: start),
                            matching: NSPredicate(format: "subsystem == %@", "me.malob.agentsaloud")
                        )
                        .map(\.composedMessage)
                })
            }
        }
    }

    private func withFakeCLI(_ body: String, _ test: (URL) async throws -> Void) async throws {
        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rewriter-logging-\(UUID().uuidString).sh")
        try "#!/bin/sh\ncat > /dev/null\n\(body)\n".write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }
        try await test(scriptURL)
    }

    // Other tests log at the same time; the message's length tells runs apart.
    private func message(length: Int, marker: String) -> String {
        marker.padding(toLength: length, withPad: "x", startingAt: 0)
    }

    private static let agentMessage = #"{"type":"item.completed","item":{"type":"agent_message","text":"MARKER"}}"#

    private static let scripts = [
        "echo 'MARKER'; echo 'MARKER' >&2; exit 3",
        "echo '\(agentMessage)'; echo 'MARKER' >&2; exit 3",
        #"echo '{"type":"turn.failed","error":{"message":"MARKER"}}'; echo 'MARKER' >&2; exit 3"#,
        #"echo '{"type":"error","message":"unexpected status 503 (MARKER)"}'; exec sleep 5"#,
        "echo '\(agentMessage)'; echo '{\"type\":\"turn.completed\"}'; echo 'MARKER' >&2; exit 3",
    ]

    @Test
    func neitherTheMessageNorTheOutputIsLogged() async throws {
        let start = Date()
        let marker = "private-\(UUID().uuidString)"
        let firstLength = Int.random(in: 3_000...6_900)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, script) in Self.scripts.enumerated() {
                group.addTask {
                    try await withFakeCLI(script.replacingOccurrences(of: "MARKER", with: marker)) { scriptURL in
                        let text = message(length: firstLength + index, marker: marker)
                        _ = await CodexCLISpeechProcessor(binaryLocator: { scriptURL }).rewrite(text: text)
                        _ = await ClaudeCLISpeechProcessor(timeLimit: 1, binaryLocator: { scriptURL }).rewrite(text: text)
                    }
                }
            }
            try await group.waitForAll()
        }
        // The background reaper logs a moment after the rewrite returns.
        try await Task.sleep(for: .milliseconds(300))

        let messages = try await logged(since: start)
        #expect(!messages.contains { $0.contains(marker) })
        // Still useful: both runs of each are there, with their size.
        for index in Self.scripts.indices {
            #expect(messages.filter { $0.contains("\(firstLength + index) characters in") }.count == 2)
        }
    }

    @Test
    func aCancelledRewriteLogsNothing() async throws {
        let start = Date()
        let marker = "private-\(UUID().uuidString)"
        let length = Int.random(in: 7_001...7_999)
        let script = "echo '\(Self.agentMessage)'; echo 'MARKER' >&2; exec sleep 5"
        try await withFakeCLI(script.replacingOccurrences(of: "MARKER", with: marker)) { scriptURL in
            let text = message(length: length, marker: marker)
            for processor in [
                CodexCLISpeechProcessor(binaryLocator: { scriptURL }) as any SpeechTextProcessor,
                ClaudeCLISpeechProcessor(binaryLocator: { scriptURL }),
            ] {
                let rewrite = Task { await processor.rewrite(text: text) }
                try await Task.sleep(for: .milliseconds(200))
                rewrite.cancel()
                _ = await rewrite.value
            }
        }
        let messages = try await logged(since: start)
        #expect(!messages.contains { $0.contains(marker) || $0.contains("\(length)") })
    }
}
