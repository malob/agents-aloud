import Foundation
import Testing
@testable import AgentsAloud

struct BackwardLineReaderTests {
    @Test(arguments: [1, 2, 7, 64, 4096])
    func visitsCompleteLinesNewestFirstAtAnyChunkSize(chunkSize: Int) throws {
        let lines = ["first", "", "a much longer second line é", "3", "last"]
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-BackwardLines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let complete = lines.joined(separator: "\n") + "\n"
        try (complete + "still being writ").write(to: url, atomically: true, encoding: .utf8)

        var visited: [String] = []
        let endOffset = try BackwardLineReader.forEachLine(of: url, chunkSize: chunkSize) { line, distance in
            visited.append(String(decoding: line, as: UTF8.self))
            #expect(distance <= complete.utf8.count + 16)
            return true
        }

        #expect(visited == lines.filter { !$0.isEmpty }.reversed())
        #expect(endOffset == complete.utf8.count)
    }

    @Test(arguments: [1, 2, 7, 4096])
    func stopsAtTheGivenOffset(chunkSize: Int) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-BackwardLines-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        let read = "already\nread\n", new = "one\n\ntwo\n"

        for (contents, expected) in [(read + new, ["two", "one"]), (read, []), (read + "unfinished", [])] {
            try contents.write(to: url, atomically: true, encoding: .utf8)
            var visited: [String] = []
            let endOffset = try BackwardLineReader.forEachLine(
                of: url,
                downTo: read.utf8.count,
                chunkSize: chunkSize
            ) { line, _ in
                visited.append(String(decoding: line, as: UTF8.self))
                return true
            }
            #expect(visited == expected)
            #expect(endOffset == (expected.isEmpty ? read : contents).utf8.count)
        }
    }

    @Test
    func handlesFilesWithoutACompleteLine() throws {
        for contents in ["", "partial"] {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("AgentsAloud-BackwardLines-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: url) }
            try contents.write(to: url, atomically: true, encoding: .utf8)
            let endOffset = try BackwardLineReader.forEachLine(of: url) { _, _ in
                Issue.record("no complete line to visit")
                return true
            }
            #expect(endOffset == 0)
        }
    }
}

struct CodexTranscriptLoadingTests {
    private func message(_ text: String, role: String = "assistant", phase: String? = "final_answer", second: Int) -> String {
        let phaseField = phase.map { ",\"phase\":\"\($0)\"" } ?? ""
        let type = role == "user" ? "input_text" : "output_text"
        return "{\"timestamp\":\"2026-12-31T20:00:\(String(format: "%02d", second)).000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"message\",\"role\":\"\(role)\"\(phaseField),\"content\":[{\"type\":\"\(type)\",\"text\":\"\(text)\"}]}}\n"
    }

    private func toolOutput(bytes: Int) -> String {
        "{\"timestamp\":\"2026-12-31T20:00:00.000Z\",\"type\":\"response_item\",\"payload\":{\"type\":\"custom_tool_call_output\",\"output\":\"\(String(repeating: "x", count: bytes))\"}}\n"
    }

    private func withRollout(
        _ contents: String,
        maximumScanBytes: Int = 256 * 1024 * 1024,
        _ body: (URL, @Sendable (Bool) async throws -> [String]) async throws -> Void
    ) async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentsAloud-CodexLoading-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("rollout-2026-12-31T00-00-00-00000000-0000-0000-0000-000000000001.jsonl")
        try contents.write(to: url, atomically: false, encoding: .utf8)
        let service = CodexStorageService(
            threadDatabase: CodexThreadDatabase(path: directory.appendingPathComponent("none.sqlite")),
            maximumScanBytes: maximumScanBytes
        )
        let session = SessionSummary(
            source: .codex,
            id: "thread",
            summary: "Thread",
            firstPrompt: nil,
            modifiedAt: nil,
            projectPath: "/tmp",
            transcriptURL: url
        )
        try await body(url) { finalOnly in
            try await service.loadTranscript(for: session, filterToFinalOnly: finalOnly).messages.map(\.text)
        }
    }

    private func expectTexts(
        _ load: @Sendable (Bool) async throws -> [String],
        finalOnly: Bool,
        _ expected: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let texts = try await load(finalOnly).map { String($0.prefix(11)) }
        #expect(texts == expected, sourceLocation: sourceLocation)
    }

    private func append(_ text: String, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(Double.random(in: 10...10_000))],
            ofItemAtPath: url.path
        )
    }

    @Test
    func findsMessagesBuriedBetweenLargeRecords() async throws {
        let contents = message("question", role: "user", phase: nil, second: 1)
            + toolOutput(bytes: 700_000)
            + message("working", phase: "commentary", second: 2)
            + toolOutput(bytes: 700_000)
            + message(String(repeating: "long answer ", count: 8_000), second: 3)
            + toolOutput(bytes: 10)
        try await withRollout(contents) { _, load in
            try await expectTexts(load, finalOnly: false, ["question", "working", "long answer"])
            try await expectTexts(load, finalOnly: true, ["question", "long answer"])
        }
    }

    @Test
    func anInvalidByteCostsOnlyItsOwnCharacter() {
        let lines = message("one", second: 1) + message("t?o", second: 2) + message("three", second: 3)
        let damaged = Data(lines.utf8.map { $0 == UInt8(ascii: "?") ? 0xFF : $0 })
        #expect(
            CodexTranscriptParser.parseTranscript(data: damaged, sessionID: "s").map(\.text)
                == ["one", "t\u{FFFD}o", "three"]
        )
    }

    @Test
    func identicalMessagesStayDistinct() async throws {
        let twice = message("same", second: 1) + message("same", second: 1)
        try await withRollout(twice) { url, load in
            try await expectTexts(load, finalOnly: false, ["same", "same"])
            let parsed = CodexTranscriptParser.parseTranscript(data: Data(twice.utf8), sessionID: "s")
            #expect(Set(parsed.map(\.id)).count == 2)
        }
    }

    @Test
    func appendedMessagesArriveOnceEvenWhenWrittenInPieces() async throws {
        try await withRollout(message("one", second: 1)) { url, load in
            try await expectTexts(load, finalOnly: false, ["one"])

            let next = message("two", second: 2)
            try append(String(next.prefix(40)), to: url)
            try await expectTexts(load, finalOnly: false, ["one"])
            try append(String(next.dropFirst(40)), to: url)
            try await expectTexts(load, finalOnly: false, ["one", "two"])

            try append(toolOutput(bytes: 100) + message("aside", phase: "commentary", second: 3), to: url)
            try await expectTexts(load, finalOnly: false, ["one", "two", "aside"])
            try await expectTexts(load, finalOnly: true, ["one", "two"])
        }
    }

    // A thread left alone for an hour can have grown by hundreds of megabytes.
    // Coming back to it must be as selective as opening it: same messages, and
    // the same large records skipped unread.
    @Test
    func catchingUpMatchesAFreshLoad() async throws {
        let compaction = "{\"timestamp\":\"2026-12-31T20:00:02.000Z\",\"type\":\"compacted\",\"payload\":{\"message\":\"summary\",\"replacement_history\":\"\(String(repeating: "x", count: 70_000))\"}}\n"
        let first = message("one", second: 1)
        let gap = toolOutput(bytes: 200_000) + compaction
            + message("two", phase: "commentary", second: 3) + toolOutput(bytes: 200_000) + message("three", second: 4)

        for limit in [256 * 1024 * 1024, 100_000] {
            var fresh: [[String]] = []
            try await withRollout(first + gap, maximumScanBytes: limit) { _, load in
                fresh = [try await load(false), try await load(true)]
            }
            for finalOnly in [false, true] {
                try await withRollout(first, maximumScanBytes: limit) { url, load in
                    _ = try await load(finalOnly)
                    try append(gap, to: url)
                    #expect(try await load(finalOnly) == fresh[finalOnly ? 1 : 0])
                }
            }
        }
        // More new messages than the window holds.
        let many = (0..<60).map { message("m\($0)", second: $0) }.joined()
        try await withRollout(first) { url, load in
            _ = try await load(false)
            try append(many, to: url)
            #expect(try await load(false) == (10..<60).map { "m\($0)" })
        }
    }

    @Test
    func rewrittenRolloutIsLoadedAfresh() async throws {
        try await withRollout(message("before", second: 1)) { url, load in
            try await expectTexts(load, finalOnly: false, ["before"])
            try (message("after", second: 2) + message("rewrite", second: 3))
                .write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(60)],
                ofItemAtPath: url.path
            )
            try await expectTexts(load, finalOnly: false, ["after", "rewrite"])
        }
    }

    @Test
    func scanLimitReturnsFewerMessagesButNeverNone() async throws {
        let contents = message("old", second: 1)
            + toolOutput(bytes: 50_000)
            + message("recent", second: 2)
            + toolOutput(bytes: 50_000)
        try await withRollout(contents, maximumScanBytes: 60_000) { _, load in
            try await expectTexts(load, finalOnly: false, ["recent"])
        }
        try await withRollout(contents, maximumScanBytes: 1_000) { _, load in
            try await expectTexts(load, finalOnly: false, ["recent"])
        }
    }

    @Test
    func messagesSentToTheUserMidTurnAppearInBothModes() async throws {
        func item(_ text: String, phase: String, delivery: String, second: Int) -> String {
            "{\"timestamp\":\"2026-12-31T20:00:\(String(format: "%02d", second)).000Z\",\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"AgentMessage\",\"id\":\"i\(second)\",\"phase\":\"\(phase)\",\"delivery\":\(delivery),\"content\":[{\"type\":\"Text\",\"text\":\"\(text)\"}]}}}\n"
        }
        let started = message("start", role: "user", phase: nil, second: 1)
            + item("aside", phase: "commentary", delivery: "null", second: 2)
            + message("aside", phase: "commentary", second: 2)
            + item("which one?", phase: "final_answer", delivery: "\"async\"", second: 3)
        try await withRollout(started) { url, load in
            try await expectTexts(load, finalOnly: false, ["start", "aside", "which one?"])
            try await expectTexts(load, finalOnly: true, ["start", "which one?"])

            try append(
                item("heads up", phase: "final_answer", delivery: "\"async\"", second: 4)
                    + item("done", phase: "final_answer", delivery: "null", second: 5)
                    + message("done", second: 5),
                to: url
            )
            try await expectTexts(load, finalOnly: true, ["start", "which one?", "heads up", "done"])
        }
    }
}
