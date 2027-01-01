import Foundation
import Testing
@testable import AgentsAloud

struct CodexExecJSONStreamTests {
    @Test
    func fragmentedJSONSelectsLatestAgentMessageOnlyAtTurnCompletion() throws {
        let stream = CodexExecJSONStream()
        let first = """
        {"type":"unknown.future.event","value":1}\r\n
        {"type":"item.completed","item":{"type":"agent_message","text":"First 😀"}}\n
        {"type":"item.completed","item":{"type":"reasoning","text":"ignore"}}\n
        {"type":"item.completed","item":{"type":"agent_message","text":"Final message"}}\n
        """
        let bytes = Data(first.utf8)

        for byte in bytes {
            stream.append(Data([byte]))
        }

        #expect(stream.snapshot().terminal == nil)

        let terminal = """
        {"type":"turn.completed","usage":{"input_tokens":91,"cached_input_tokens":40,"output_tokens":7,"reasoning_output_tokens":2}}\n
        """
        stream.append(Data(terminal.utf8))

        guard case let .completed(message, usage) = stream.snapshot().terminal else {
            Issue.record("Expected a completed terminal event")
            return
        }
        #expect(message == "Final message")
        #expect(usage == .init(
            inputTokens: 91,
            cachedInputTokens: 40,
            outputTokens: 7,
            reasoningOutputTokens: 2
        ))
    }

    @Test
    func malformedLinePreventsEarlyTerminalSuccess() {
        let stream = CodexExecJSONStream()
        stream.append(Data("not-json\n".utf8))
        stream.append(Data("""
        {"type":"item.completed","item":{"type":"agent_message","text":"Unsafe"}}
        {"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1,"reasoning_output_tokens":0}}
        """.utf8))
        stream.finish()

        #expect(stream.snapshot().terminal == nil)
        #expect(stream.snapshot().malformedLineCount == 1)
    }

    // Message texts as codex-cli 0.180.0 words them.
    @Test(arguments: [
        "Reconnecting... waiting for network (Connection failed: error sending request)",
        "Reconnecting... 1/5 (unexpected status 503 Service Unavailable: overloaded, url: https://example.com/v1/responses)",
    ])
    func hopelessConnectionsEndTheTurnAtOnce(message: String) {
        let stream = CodexExecJSONStream()
        stream.append(Data("{\"type\":\"turn.started\"}\n{\"type\":\"error\",\"message\":\"\(message)\"}\n".utf8))
        #expect(stream.snapshot().terminal == .connectionLost(message: message))
    }

    @Test
    func aDroppedStreamGetsOneMoreTry() {
        func notice(_ attempt: Int) -> String {
            "Reconnecting... \(attempt)/5 (stream disconnected before completion: stream closed)"
        }
        let stream = CodexExecJSONStream()
        stream.append(Data("{\"type\":\"error\",\"message\":\"\(notice(1))\"}\n".utf8))
        #expect(stream.snapshot().terminal == nil)
        stream.append(Data("{\"type\":\"error\",\"message\":\"\(notice(2))\"}\n".utf8))
        #expect(stream.snapshot().terminal == .connectionLost(message: notice(2)))
    }
}
