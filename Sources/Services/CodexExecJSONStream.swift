import Foundation
import Synchronization

// Incremental parser for `codex exec --json`. The CLI emits one JSON
// object per line, but FileHandle callbacks can split or coalesce those
// lines arbitrarily. Keeping framing here lets the processor react to
// the protocol's terminal turn event without waiting for process exit.
final class CodexExecJSONStream: @unchecked Sendable {
    struct TokenUsage: Sendable, Equatable {
        let inputTokens: Int
        let cachedInputTokens: Int
        let outputTokens: Int
        let reasoningOutputTokens: Int
    }

    enum Terminal: Sendable, Equatable {
        case completed(message: String, usage: TokenUsage?)
        case failed(message: String?)
        // Codex is still trying, but not in a way worth waiting for.
        case connectionLost(message: String?)
    }

    struct Snapshot: Sendable {
        let terminal: Terminal?
        let firstEventUptimeNanoseconds: UInt64?
        let agentMessageCompletedUptimeNanoseconds: UInt64?
        let turnCompletedUptimeNanoseconds: UInt64?
        let malformedLineCount: Int
    }

    private struct State {
        var pendingBytes = Data()
        var latestAgentMessage: String?
        var firstEventUptimeNanoseconds: UInt64?
        var agentMessageCompletedUptimeNanoseconds: UInt64?
        var turnCompletedUptimeNanoseconds: UInt64?
        var malformedLineCount = 0
        var streamIsValid = true
        var errorCount = 0
        var terminal: Terminal?
    }

    private let state = Mutex(State())
    private let wakeSemaphore = DispatchSemaphore(value: 0)

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        let shouldWake = state.withLock { state -> Bool in
            state.pendingBytes.append(data)
            var shouldWake = false

            while let newlineIndex = state.pendingBytes.firstIndex(of: 0x0A) {
                let line = Data(state.pendingBytes[..<newlineIndex])
                state.pendingBytes.removeSubrange(...newlineIndex)
                shouldWake = parse(line, state: &state) || shouldWake
            }
            return shouldWake
        }
        if shouldWake { wakeSemaphore.signal() }
    }

    // Parse a final unterminated JSON object after stdout reaches EOF.
    func finish() {
        let shouldWake = state.withLock { state -> Bool in
            guard !state.pendingBytes.isEmpty else { return false }
            let trailingLine = state.pendingBytes
            state.pendingBytes.removeAll(keepingCapacity: false)
            return parse(trailingLine, state: &state)
        }
        if shouldWake == true { wakeSemaphore.signal() }
    }

    // Process termination and protocol terminal events share one wait
    // point. Callers re-check both pieces of state after every wake.
    func signalProcessExit() {
        wakeSemaphore.signal()
    }

    func wait(timeout: DispatchTime) -> DispatchTimeoutResult {
        wakeSemaphore.wait(timeout: timeout)
    }

    func snapshot() -> Snapshot {
        state.withLock { state in
            Snapshot(
                terminal: state.terminal,
                firstEventUptimeNanoseconds: state.firstEventUptimeNanoseconds,
                agentMessageCompletedUptimeNanoseconds: state.agentMessageCompletedUptimeNanoseconds,
                turnCompletedUptimeNanoseconds: state.turnCompletedUptimeNanoseconds,
                malformedLineCount: state.malformedLineCount
            )
        }
    }

    private func parse(_ rawLine: Data, state: inout State) -> Bool {
        let line = rawLine.drop(while: { $0 == 0x0D || $0 == 0x20 || $0 == 0x09 })
        guard !line.isEmpty else { return false }

        guard let object = try? JSONSerialization.jsonObject(with: Data(line)),
              let event = object as? [String: Any],
              let type = event["type"] as? String else {
            state.malformedLineCount += 1
            state.streamIsValid = false
            return false
        }

        let now = DispatchTime.now().uptimeNanoseconds
        if state.firstEventUptimeNanoseconds == nil {
            state.firstEventUptimeNanoseconds = now
        }

        switch type {
        case "item.completed":
            guard let item = event["item"] as? [String: Any],
                  item["type"] as? String == "agent_message",
                  let text = item["text"] as? String else { return false }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            state.latestAgentMessage = trimmed
            state.agentMessageCompletedUptimeNanoseconds = now
            return false

        case "turn.completed":
            let usage = Self.tokenUsage(from: event["usage"] as? [String: Any])
            guard state.terminal == nil else { return false }
            state.turnCompletedUptimeNanoseconds = now
            // A malformed stream or missing agent item cannot be
            // trusted for early completion. Keep draining until
            // process exit and let --output-last-message recover.
            guard state.streamIsValid,
                  let message = state.latestAgentMessage else { return false }
            state.terminal = .completed(message: message, usage: usage)
            return true

        case "turn.failed":
            let message = Self.errorMessage(from: event)
            guard state.terminal == nil else { return false }
            state.terminal = .failed(message: message)
            return true

        // Each of these is a reconnect attempt, and Codex makes them for
        // minutes. A dropped stream is often back a moment later, so the first
        // is let go. Without a network, or once the service has answered with an
        // error status (by then Codex has asked about five times), waiting
        // rarely helps.
        case "error":
            let message = Self.errorMessage(from: event)
            state.errorCount += 1
            let isHopeless = ["waiting for network", "unexpected status"].contains {
                message?.contains($0) == true
            }
            guard state.terminal == nil, isHopeless || state.errorCount > 1 else { return false }
            state.terminal = .connectionLost(message: message)
            return true

        default:
            return false
        }
    }

    private static func tokenUsage(from usage: [String: Any]?) -> TokenUsage? {
        guard let usage,
              let inputTokens = integer(usage["input_tokens"]),
              let cachedInputTokens = integer(usage["cached_input_tokens"]),
              let outputTokens = integer(usage["output_tokens"]),
              let reasoningOutputTokens = integer(usage["reasoning_output_tokens"]) else {
            return nil
        }
        return TokenUsage(
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            outputTokens: outputTokens,
            reasoningOutputTokens: reasoningOutputTokens
        )
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int {
            return value
        }
        return (value as? NSNumber)?.intValue
    }

    private static func errorMessage(from event: [String: Any]) -> String? {
        if let message = event["message"] as? String {
            return message
        }
        if let error = event["error"] as? [String: Any] {
            return error["message"] as? String
        }
        return nil
    }
}
