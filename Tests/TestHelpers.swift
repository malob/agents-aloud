import Foundation
import Testing
@testable import AgentsAloud

// Poll a @MainActor-isolated condition until it becomes true or the timeout
// elapses. Preferred over a fixed `Task.sleep(for: .milliseconds(X))` when
// the goal is "wait for an async side effect to complete" — fixed sleeps are
// flaky on loaded CI machines (the side effect may not land in X ms),
// whereas polling returns as soon as the condition holds and only times out
// if something is actually wrong.
//
// Default `pollInterval: 25ms` balances responsiveness against wasted work.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(2),
    pollInterval: Duration = .milliseconds(25),
    file: StaticString = #file,
    line: UInt = #line,
    _ condition: @MainActor @escaping () -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() {
            return
        }
        try await Task.sleep(for: pollInterval)
    }

    Issue.record("Timed out after \(timeout) waiting for condition")
}

// UserDefaults that never reaches disk. A named suite can't be cleaned up
// reliably: cfprefsd writes the emptied domain back out AFTER a test deletes
// its plist, so every run left files behind in ~/Library/Preferences. The typed
// getters (bool / integer / string) all read through object(forKey:).
//
// @unchecked Sendable: only touched from @MainActor-isolated test bodies.
final class InMemoryUserDefaults: UserDefaults, @unchecked Sendable {
    private var storage: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { storage[defaultName] }
    override func set(_ value: Any?, forKey defaultName: String) { storage[defaultName] = value }
    override func set(_ value: Bool, forKey defaultName: String) { storage[defaultName] = value }
    override func set(_ value: Int, forKey defaultName: String) { storage[defaultName] = value }
    override func removeObject(forKey defaultName: String) { storage[defaultName] = nil }
}

// Shared fake driver for tests that need to drive SpeechController without
// playing real audio. Records started requests + pause/resume/stop calls so
// assertions can check what the controller routed to the driver.
@MainActor
final class FakeSpeechBackendDriver: SpeechBackendDriver {
    struct StartFailure: LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    let availableVoices: [SpeechVoiceOption]
    private(set) var startedRequests: [SpeechRequest] = []
    private(set) var pauseCallCount = 0
    private(set) var resumeCallCount = 0
    private(set) var stopCallCount = 0
    var startError: Error?
    private var eventHandler: (@MainActor @Sendable (SpeechDriverEvent) -> Void)?

    init(availableVoices: [SpeechVoiceOption] = []) {
        self.availableVoices = availableVoices
    }

    func resolveVoiceIdentifier(_ identifier: String?) -> String? {
        if let identifier {
            return identifier
        }
        return availableVoices.first?.id
    }

    func start(
        request: SpeechRequest,
        eventHandler: @escaping @MainActor @Sendable (SpeechDriverEvent) -> Void
    ) throws {
        if let startError {
            throw startError
        }

        self.eventHandler = eventHandler
        startedRequests.append(request)
    }

    // The real drivers report pausing and resuming from inside the call.
    func pause() {
        pauseCallCount += 1
        startedRequests.last.map { emit(.didPause($0.playbackID)) }
    }

    func resume() {
        resumeCallCount += 1
        startedRequests.last.map { emit(.didResume($0.playbackID)) }
    }

    func stop() { stopCallCount += 1 }

    private(set) lazy var previewDriver = FakeSpeechBackendDriver(availableVoices: availableVoices)
    func makePreviewDriver() -> any SpeechBackendDriver { previewDriver }

    private(set) var prepareCallCount = 0
    func prepare(wordsPerMinute: Int) { prepareCallCount += 1 }

    private(set) var jumps: [Double] = []
    func jump(by seconds: Double) { jumps.append(seconds) }

    func emit(_ event: SpeechDriverEvent) {
        eventHandler?(event)
    }
}

// Slow fake processor for testing cancellation semantics. Awaits an
// external "release" signal before returning the processed text.
// Tests: spawn a playback, then trigger a user-intent change (stop,
// session switch, Live Speak off), then release — processed text
// should NOT reach the driver.
@MainActor
final class ControllableSpeechTextProcessor: SpeechTextProcessor {
    // `continuations` keyed by invocation id so a test can release
    // specific calls in order.
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var invocationCount = 0

    func process(text: String) async -> String {
        invocationCount += 1
        await withCheckedContinuation { cc in
            waiters.append(cc)
        }
        return text + " [processed]"
    }

    // Release the next-earliest pending process() call.
    func releaseNext() {
        guard !waiters.isEmpty else { return }
        let cc = waiters.removeFirst()
        cc.resume()
    }

    // Release all pending process() calls.
    func releaseAll() {
        let pending = waiters
        waiters.removeAll()
        for cc in pending {
            cc.resume()
        }
    }

    var pendingCount: Int { waiters.count }
}

// For tests that play audio through the system, silent or not. Each player
// keeps the main thread waiting on the audio server, and with dozens at once
// it was gone for up to a second at a time, long enough for unrelated tests to
// time out.
struct PlaysAudio: SuiteTrait, TestTrait, TestScoping {
    private static let limit = Limit(4)
    let isRecursive = true

    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? {
        testCase == nil ? nil : self
    }

    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        await Self.limit.enter()
        do {
            try await function()
        } catch {
            await Self.limit.leave()
            throw error
        }
        await Self.limit.leave()
    }

    private actor Limit {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []

        init(_ count: Int) { free = count }

        func enter() async {
            if free > 0 { free -= 1; return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func leave() {
            if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
        }
    }
}

extension Trait where Self == PlaysAudio {
    static var playsAudio: Self { PlaysAudio() }
}
