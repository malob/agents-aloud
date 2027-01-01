import Foundation
import OSLog
import Synchronization
import Darwin
@testable import AgentsAloud

// Kept in the test target so that it can still be measured without shipping
// in the app. See docs/rewriter-optimization.md.
//
// Experimental speech rewriter backed by one long-lived `codex app-server`
// process. Each rewrite still receives a fresh ephemeral root thread, so no
// source text or model context carries between messages; only process startup
// and authentication state are amortized.
//
// This deliberately remains completion-only. Agent deltas are timed so the
// eval can distinguish time-to-first-token from time-to-usable-rewrite, but
// callers do not receive partial text and TTS does not begin until a successful
// `turn/completed` notification arrives.
actor CodexAppServerSpeechProcessor: SpeechTextProcessor {
    private static let logger = Logger(
        subsystem: "me.malob.agentsaloud",
        category: "CodexAppServerSpeechProcessor"
    )

    struct TokenUsage: Sendable, Equatable {
        let inputTokens: Int
        let cachedInputTokens: Int
        let cacheWriteInputTokens: Int
        let outputTokens: Int
        let reasoningOutputTokens: Int
        let totalTokens: Int
    }

    struct Metrics: Sendable {
        let serverWasCold: Bool
        let serverInitializationMilliseconds: Double?
        let threadStartMilliseconds: Double
        let turnStartResponseMilliseconds: Double
        let callToFirstAgentDeltaMilliseconds: Double?
        let callToAgentMessageCompletedMilliseconds: Double?
        let callToTurnCompletedMilliseconds: Double
        let turnToFirstAgentDeltaMilliseconds: Double?
        let turnToAgentMessageCompletedMilliseconds: Double?
        let turnToCompletedMilliseconds: Double
        let totalMilliseconds: Double
        let tokenUsage: TokenUsage?
        let unexpectedNotificationMethods: [String]
        let serverCanBeReused: Bool
    }

    struct EvaluationResult: Sendable {
        let text: String
        let wasRewritten: Bool
        let metrics: Metrics?
        let failureDescription: String?
    }

    private struct StartedSession: Sendable {
        let session: Session
        let initializationMilliseconds: Double
    }

    private static let maxInputChars = 8000
    private static let maxRewritesPerServer = 20

    private let instructions: String
    private let model: String
    private let effort: String
    private let verbosity: String
    private let useFastTier: Bool
    private let binaryURLProvider: @Sendable () -> URL?
    private let authenticationURLProvider: @Sendable () -> URL?

    private var session: Session?
    private var successfulRewriteCount = 0
    // SpeechController serializes rewrites today. This guard makes that
    // assumption explicit and prevents actor reentrancy from multiplexing two
    // protocol conversations onto the same JSONL stream in future callers.
    private var rewriteInProgress = false

    init(
        instructions: String = SpeechRewriterInstructions.defaultText,
        model: String = CodexCLIModel.defaultValue.cliArgument,
        effort: String = CodexCLIEffort.defaultValue.cliArgument,
        verbosity: String = CodexCLIVerbosity.defaultValue.cliArgument,
        useFastTier: Bool = false,
        binaryLocator: @escaping @Sendable () -> URL? = {
            CommandSearchPath.shared.find("codex")
        },
        authenticationLocator: @escaping @Sendable () -> URL? = {
            CodexAppServerSpeechProcessor.findCodexAuthenticationFile()
        }
    ) {
        self.instructions = instructions
        self.model = model
        self.effort = effort
        self.verbosity = verbosity
        self.useFastTier = useFastTier
        self.binaryURLProvider = binaryLocator
        self.authenticationURLProvider = authenticationLocator
    }

    func process(text: String) async -> String {
        await processForEvaluation(text: text).text
    }

    func processForEvaluation(text: String) async -> EvaluationResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: nil
            )
        }
        guard text.count <= Self.maxInputChars else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: "Input exceeds the 8,000-character rewrite limit."
            )
        }
        guard !rewriteInProgress else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: "Another App Server rewrite is already in progress."
            )
        }
        guard let binaryURL = binaryURLProvider() else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: "codex CLI was not found."
            )
        }
        guard let authenticationURL = authenticationURLProvider() else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: "Codex subscription authentication was not found."
            )
        }

        rewriteInProgress = true
        defer { rewriteInProgress = false }

        let callStarted = DispatchTime.now().uptimeNanoseconds
        let serverWasCold = session == nil
        var initializationMilliseconds: Double?

        if session == nil {
            let startupTask = Task.detached(priority: .userInitiated) {
                Self.startSession(
                    binaryURL: binaryURL,
                    authenticationURL: authenticationURL,
                    model: self.model
                )
            }
            let startResult = await withTaskCancellationHandler {
                await startupTask.value
            } onCancel: {
                startupTask.cancel()
            }

            if Task.isCancelled {
                if case let .success(started) = startResult {
                    started.session.shutdown()
                }
                return EvaluationResult(
                    text: text,
                    wasRewritten: false,
                    metrics: nil,
                    failureDescription: SessionFailure.cancelled.description
                )
            }

            switch startResult {
            case let .success(started):
                session = started.session
                initializationMilliseconds = started.initializationMilliseconds
            case let .failure(failure):
                Self.logger.error(
                    "Failed to start Codex App Server: \(failure.description, privacy: .public)"
                )
                return EvaluationResult(
                    text: text,
                    wasRewritten: false,
                    metrics: nil,
                    failureDescription: failure.description
                )
            }
        }

        guard let activeSession = session else {
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: "Codex App Server session was unavailable after startup."
            )
        }

        let configuration = Session.RewriteConfiguration(
            instructions: instructions,
            model: model,
            effort: effort,
            verbosity: verbosity,
            useFastTier: useFastTier
        )
        let runResult = await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                activeSession.rewrite(input: text, configuration: configuration)
            }.value
        } onCancel: {
            // Interrupting the entire private server is simpler and safer than
            // leaving an interrupted root subscribed with unread events. The
            // next request lazily starts a clean process.
            activeSession.cancelAndTerminate()
        }

        switch runResult {
        case let .success(run):
            let totalMilliseconds = Self.milliseconds(
                from: callStarted,
                to: DispatchTime.now().uptimeNanoseconds
            )
            let metrics = Metrics(
                serverWasCold: serverWasCold,
                serverInitializationMilliseconds: initializationMilliseconds,
                threadStartMilliseconds: run.threadStartMilliseconds,
                turnStartResponseMilliseconds: run.turnStartResponseMilliseconds,
                callToFirstAgentDeltaMilliseconds: Self.optionalMilliseconds(
                    from: callStarted,
                    to: run.firstAgentDeltaUptimeNanoseconds
                ),
                callToAgentMessageCompletedMilliseconds: Self.optionalMilliseconds(
                    from: callStarted,
                    to: run.agentMessageCompletedUptimeNanoseconds
                ),
                callToTurnCompletedMilliseconds: Self.milliseconds(
                    from: callStarted,
                    to: run.turnCompletedUptimeNanoseconds
                ),
                turnToFirstAgentDeltaMilliseconds: run.turnToFirstAgentDeltaMilliseconds,
                turnToAgentMessageCompletedMilliseconds: run.turnToAgentMessageCompletedMilliseconds,
                turnToCompletedMilliseconds: run.turnToCompletedMilliseconds,
                totalMilliseconds: totalMilliseconds,
                tokenUsage: run.tokenUsage,
                unexpectedNotificationMethods: run.unexpectedNotificationMethods,
                serverCanBeReused: run.serverCanBeReused
            )

            successfulRewriteCount += 1
            if !run.serverCanBeReused
                || !activeSession.isRunning
                || successfulRewriteCount >= Self.maxRewritesPerServer
            {
                activeSession.shutdown()
                session = nil
                successfulRewriteCount = 0
            }

            Self.logger.info(
                "Codex App Server rewrite: \(text.count, privacy: .public) chars in \(totalMilliseconds, format: .fixed(precision: 0), privacy: .public)ms cold=\(serverWasCold, privacy: .public) fast=\(self.useFastTier, privacy: .public)"
            )
            return EvaluationResult(
                text: run.output,
                wasRewritten: true,
                metrics: metrics,
                failureDescription: nil
            )

        case let .failure(failure):
            Self.logger.error(
                "Codex App Server rewrite failed: \(failure.description, privacy: .public)"
            )
            activeSession.shutdown()
            session = nil
            successfulRewriteCount = 0
            return EvaluationResult(
                text: text,
                wasRewritten: false,
                metrics: nil,
                failureDescription: failure.description
            )
        }
    }

    func shutdown() {
        session?.shutdown()
        session = nil
        successfulRewriteCount = 0
    }

    private static func startSession(
        binaryURL: URL,
        authenticationURL: URL,
        model: String
    ) -> Result<StartedSession, SessionFailure> {
        do {
            let started = try Session.start(
                binaryURL: binaryURL,
                authenticationURL: authenticationURL,
                model: model
            )
            return .success(
                StartedSession(
                    session: started.session,
                    initializationMilliseconds: started.initializationMilliseconds
                )
            )
        } catch let failure as SessionFailure {
            return .failure(failure)
        } catch {
            return .failure(.io(error.localizedDescription))
        }
    }

    private static func findCodexAuthenticationFile() -> URL? {
        let fileManager = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        let codexHome: URL
        if let configuredHome = environment["CODEX_HOME"], !configuredHome.isEmpty {
            codexHome = URL(fileURLWithPath: configuredHome, isDirectory: true)
        } else {
            codexHome = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
        }
        let authURL = codexHome.appendingPathComponent("auth.json", isDirectory: false)
        guard fileManager.isReadableFile(atPath: authURL.path) else { return nil }
        return authURL
    }

    private static func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000
    }

    private static func optionalMilliseconds(from start: UInt64, to end: UInt64?) -> Double? {
        guard let end, end >= start else { return nil }
        return Double(end - start) / 1_000_000
    }
}

private enum SessionFailure: Error, Sendable, CustomStringConvertible {
    case cancelled
    case io(String)
    case malformedProtocol(String)
    case responseError(String)
    case timeout(String)
    case unsafeConfiguration(String)
    case unexpectedServerRequest(String)
    case unexpectedToolItem(String)
    case turnFailed(String)

    var description: String {
        switch self {
        case .cancelled:
            "Codex App Server request was cancelled."
        case let .io(message):
            "I/O failure: \(message)"
        case let .malformedProtocol(message):
            "Malformed App Server protocol: \(message)"
        case let .responseError(message):
            "App Server response error: \(message)"
        case let .timeout(stage):
            "App Server timed out while waiting for \(stage)."
        case let .unsafeConfiguration(message):
            "App Server isolation check failed: \(message)"
        case let .unexpectedServerRequest(method):
            "App Server requested unsupported client action \(method)."
        case let .unexpectedToolItem(type):
            "Speech rewrite attempted unexpected tool item \(type)."
        case let .turnFailed(message):
            "App Server turn failed: \(message)"
        }
    }
}

private final class AppServerJSONLineQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var pendingBytes = Data()
    private var lines: [Data] = []
    private var isClosed = false

    func append(_ data: Data) {
        condition.lock()
        defer { condition.unlock() }

        if data.isEmpty {
            finishLocked()
            return
        }
        guard !isClosed else { return }
        pendingBytes.append(data)
        while let newlineIndex = pendingBytes.firstIndex(of: 0x0A) {
            lines.append(Data(pendingBytes[..<newlineIndex]))
            pendingBytes.removeSubrange(...newlineIndex)
        }
        condition.broadcast()
    }

    func close() {
        condition.lock()
        finishLocked()
        condition.unlock()
    }

    func nextLine(deadline: Date) -> Data? {
        condition.lock()
        defer { condition.unlock() }

        while lines.isEmpty && !isClosed {
            guard condition.wait(until: deadline) else { return nil }
        }
        guard !lines.isEmpty else { return nil }
        return lines.removeFirst()
    }

    private func finishLocked() {
        guard !isClosed else { return }
        if !pendingBytes.isEmpty {
            lines.append(pendingBytes)
            pendingBytes.removeAll(keepingCapacity: false)
        }
        isClosed = true
        condition.broadcast()
    }
}

private final class AppServerDataBuffer: Sendable {
    private let data = Mutex(Data())

    func append(_ newData: Data) {
        guard !newData.isEmpty else { return }
        data.withLock { $0.append(newData) }
    }

    func string() -> String {
        String(data: data.withLock { $0 }, encoding: .utf8) ?? ""
    }
}

private final class AppServerProcessIO: @unchecked Sendable {
    let lineQueue: AppServerJSONLineQueue
    let stderrBuffer: AppServerDataBuffer

    private let stdoutPipe: Pipe
    private let stderrPipe: Pipe
    private let stdoutReadLock = NSLock()
    private let stderrReadLock = NSLock()
    private let finished = Mutex(false)

    init(
        stdoutPipe: Pipe,
        stderrPipe: Pipe,
        lineQueue: AppServerJSONLineQueue,
        stderrBuffer: AppServerDataBuffer
    ) {
        self.stdoutPipe = stdoutPipe
        self.stderrPipe = stderrPipe
        self.lineQueue = lineQueue
        self.stderrBuffer = stderrBuffer
    }

    func attachReaders() {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            stdoutReadLock.lock()
            defer { stdoutReadLock.unlock() }
            guard !finished.withLock({ $0 }) else { return }
            lineQueue.append(handle.availableData)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            guard let self else { return }
            stderrReadLock.lock()
            defer { stderrReadLock.unlock() }
            guard !finished.withLock({ $0 }) else { return }
            stderrBuffer.append(handle.availableData)
        }
    }

    func closeQueue() {
        lineQueue.close()
    }

    // Process.terminationHandler can race the final readability callback.
    // Serialize with both callbacks and drain before closing the queue so a
    // fast child exit cannot discard the final protocol line.
    func finishReadingAfterExit() {
        let shouldFinish = finished.withLock { finished -> Bool in
            guard !finished else { return false }
            finished = true
            return true
        }
        guard shouldFinish else { return }

        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        stdoutReadLock.lock()
        lineQueue.append(Self.drainNonblocking(stdoutPipe.fileHandleForReading))
        try? stdoutPipe.fileHandleForReading.close()
        stdoutReadLock.unlock()

        stderrReadLock.lock()
        stderrBuffer.append(Self.drainNonblocking(stderrPipe.fileHandleForReading))
        try? stderrPipe.fileHandleForReading.close()
        stderrReadLock.unlock()

        lineQueue.close()
    }

    private static func drainNonblocking(_ handle: FileHandle) -> Data {
        let descriptor = handle.fileDescriptor
        guard descriptor >= 0 else { return Data() }
        let originalFlags = Darwin.fcntl(descriptor, F_GETFL)
        guard originalFlags >= 0 else { return Data() }
        _ = Darwin.fcntl(descriptor, F_SETFL, originalFlags | O_NONBLOCK)
        defer { _ = Darwin.fcntl(descriptor, F_SETFL, originalFlags) }

        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let byteCount = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(descriptor, bytes.baseAddress, bytes.count)
            }
            if byteCount > 0 {
                result.append(contentsOf: buffer.prefix(byteCount))
                continue
            }
            if byteCount < 0 && errno == EINTR { continue }
            break
        }
        return result
    }
}

private final class Session: @unchecked Sendable {
    struct RewriteConfiguration: Sendable {
        let instructions: String
        let model: String
        let effort: String
        let verbosity: String
        let useFastTier: Bool
    }

    struct RewriteRun: Sendable {
        let output: String
        let threadStartMilliseconds: Double
        let turnStartResponseMilliseconds: Double
        let turnToFirstAgentDeltaMilliseconds: Double?
        let turnToAgentMessageCompletedMilliseconds: Double?
        let turnToCompletedMilliseconds: Double
        let firstAgentDeltaUptimeNanoseconds: UInt64?
        let agentMessageCompletedUptimeNanoseconds: UInt64?
        let turnCompletedUptimeNanoseconds: UInt64
        let tokenUsage: CodexAppServerSpeechProcessor.TokenUsage?
        let unexpectedNotificationMethods: [String]
        let serverCanBeReused: Bool
    }

    struct StartResult: Sendable {
        let session: Session
        let initializationMilliseconds: Double
    }

    private struct State {
        var nextRequestID = 1
        var cancelled = false
        var shutDown = false
    }

    private static let initializationTimeout: TimeInterval = 15
    private static let rewriteTimeout: TimeInterval = 60
    private static let unsubscribeTimeout: TimeInterval = 5

    private let process: Process
    private let stdinHandle: FileHandle
    private let processIO: AppServerProcessIO
    private let temporaryRootURL: URL
    private let workspaceURL: URL
    private let state = Mutex(State())
    private let writeLock = Mutex(())
    private let deferredObjectsLock = NSLock()
    private var deferredObjects: [[String: Any]] = []

    private init(
        process: Process,
        stdinHandle: FileHandle,
        processIO: AppServerProcessIO,
        temporaryRootURL: URL,
        workspaceURL: URL
    ) {
        self.process = process
        self.stdinHandle = stdinHandle
        self.processIO = processIO
        self.temporaryRootURL = temporaryRootURL
        self.workspaceURL = workspaceURL
    }

    deinit {
        shutdown()
    }

    var isRunning: Bool {
        process.isRunning && !state.withLock { $0.cancelled || $0.shutDown }
    }

    static func start(
        binaryURL: URL,
        authenticationURL: URL,
        model: String
    ) throws -> StartResult {
        let fileManager = FileManager.default
        let temporaryRootURL = fileManager.temporaryDirectory
            .appendingPathComponent("agents-aloud-app-server-\(UUID().uuidString)", isDirectory: true)
        let codexHomeURL = temporaryRootURL.appendingPathComponent("codex-home", isDirectory: true)
        let workspaceURL = temporaryRootURL.appendingPathComponent("workspace", isDirectory: true)

        do {
            try fileManager.createDirectory(
                at: codexHomeURL,
                withIntermediateDirectories: true
            )
            try fileManager.createDirectory(
                at: workspaceURL,
                withIntermediateDirectories: true
            )
            try fileManager.createSymbolicLink(
                at: codexHomeURL.appendingPathComponent("auth.json", isDirectory: false),
                withDestinationURL: authenticationURL
            )
        } catch {
            try? fileManager.removeItem(at: temporaryRootURL)
            throw SessionFailure.io("Could not create isolated Codex home: \(error.localizedDescription)")
        }

        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = codexHomeURL.path
        let modelCatalogURL: URL
        do {
            modelCatalogURL = try CodexLeanModelCatalog.write(
                binaryURL: binaryURL,
                model: model,
                directoryURL: temporaryRootURL,
                environment: environment
            )
        } catch let failure as CodexLeanModelCatalog.CatalogFailure {
            try? fileManager.removeItem(at: temporaryRootURL)
            if case .cancelled = failure {
                throw SessionFailure.cancelled
            }
            throw SessionFailure.io(failure.description)
        }

        let process = Process()
        process.executableURL = binaryURL
        process.arguments = appServerArguments + [
            "-c",
            "model_catalog_json=\(String(reflecting: modelCatalogURL.path))",
        ]
        process.currentDirectoryURL = workspaceURL
        process.environment = environment

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lineQueue = AppServerJSONLineQueue()
        let stderrBuffer = AppServerDataBuffer()
        let processIO = AppServerProcessIO(
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe,
            lineQueue: lineQueue,
            stderrBuffer: stderrBuffer
        )
        processIO.attachReaders()
        process.terminationHandler = { _ in
            processIO.finishReadingAfterExit()
        }

        let session = Session(
            process: process,
            stdinHandle: stdinPipe.fileHandleForWriting,
            processIO: processIO,
            temporaryRootURL: temporaryRootURL,
            workspaceURL: workspaceURL
        )

        let launchStarted = DispatchTime.now().uptimeNanoseconds
        do {
            try process.run()
            let initializeID = try session.sendRequest(
                method: "initialize",
                params: [
                    "clientInfo": [
                        "name": "agents_aloud_speech_rewriter",
                        "title": "Agents Aloud Speech Rewriter",
                        "version": "0.1",
                    ],
                    "capabilities": [
                        "experimentalApi": false,
                        "requestAttestation": false,
                    ],
                ]
            )
            let initializeEnvelope = try session.waitForResponse(
                id: initializeID,
                deadline: Date().addingTimeInterval(initializationTimeout),
                stage: "initialize response"
            )
            let initializeResult = try resultObject(from: initializeEnvelope)
            try validateInitialize(
                initializeResult,
                expectedCodexHomeURL: codexHomeURL
            )
            try session.sendNotification(method: "initialized")
            let preflightDeadline = Date().addingTimeInterval(initializationTimeout)
            try session.validateStaticIsolation(
                expectedModelCatalogURL: modelCatalogURL,
                deadline: preflightDeadline
            )
            try session.validateSubscription(deadline: preflightDeadline)
            try session.validateNoMCPServers(threadID: nil, deadline: preflightDeadline)
        } catch let failure as SessionFailure {
            session.shutdown()
            throw failure
        } catch {
            session.shutdown()
            throw SessionFailure.io(error.localizedDescription)
        }

        let initializedAt = DispatchTime.now().uptimeNanoseconds
        return StartResult(
            session: session,
            initializationMilliseconds: milliseconds(from: launchStarted, to: initializedAt)
        )
    }

    func rewrite(
        input: String,
        configuration: RewriteConfiguration
    ) -> Result<RewriteRun, SessionFailure> {
        do {
            return .success(try rewriteBody(input: input, configuration: configuration))
        } catch let failure as SessionFailure {
            return .failure(failure)
        } catch {
            return .failure(.io(error.localizedDescription))
        }
    }

    func cancelAndTerminate() {
        state.withLock { $0.cancelled = true }
        Self.terminateThenKillIfNeeded(process)
        processIO.closeQueue()
    }

    func shutdown() {
        let shouldShutDown = state.withLock { state -> Bool in
            guard !state.shutDown else { return false }
            state.shutDown = true
            return true
        }
        guard shouldShutDown else { return }

        // Signal first: a writer blocked on a full/broken stdin pipe must not
        // prevent shutdown from reaching the bounded SIGKILL fallback.
        Self.terminateThenKillIfNeeded(process)
        writeLock.withLock { _ in
            try? stdinHandle.close()
        }
        if process.isRunning {
            process.waitUntilExit()
        }
        process.terminationHandler = nil
        processIO.finishReadingAfterExit()
        try? FileManager.default.removeItem(at: temporaryRootURL)
    }

    private func rewriteBody(
        input: String,
        configuration: RewriteConfiguration
    ) throws -> RewriteRun {
        guard isRunning else { throw SessionFailure.cancelled }

        let rewriteDeadline = Date().addingTimeInterval(Self.rewriteTimeout)
        try validateSubscription(deadline: rewriteDeadline)
        let threadStartSentAt = DispatchTime.now().uptimeNanoseconds
        let threadParams: [String: Any] = [
            "model": configuration.model,
            "modelProvider": "openai",
            "cwd": workspaceURL.path,
            "approvalPolicy": "never",
            "approvalsReviewer": "user",
            "sandbox": "read-only",
            "config": [
                "model_reasoning_effort": configuration.effort,
                "model_verbosity": configuration.verbosity,
                "hide_agent_reasoning": true,
                "web_search": "disabled",
                "approval_policy": "never",
                "personality": "none",
            ],
            "serviceName": "agents-aloud-speech-rewriter",
            // Unlike a user prompt, this replaces Codex's generic coding-agent
            // base instructions for the thread.
            "baseInstructions": configuration.instructions,
            "developerInstructions": "",
            "personality": "none",
            "ephemeral": true,
            "serviceTier": configuration.useFastTier ? "fast" : NSNull(),
        ]
        let threadRequestID = try sendRequest(method: "thread/start", params: threadParams)
        let threadEnvelope = try waitForResponse(
            id: threadRequestID,
            deadline: rewriteDeadline,
            stage: "thread/start response"
        )
        let threadStartedAt = DispatchTime.now().uptimeNanoseconds
        let threadResult = try Self.resultObject(from: threadEnvelope)
        let threadID = try Self.validateThreadStart(
            result: threadResult,
            configuration: configuration,
            workspaceURL: workspaceURL
        )
        try validateNoMCPServers(threadID: threadID, deadline: rewriteDeadline)

        let turnStartSentAt = DispatchTime.now().uptimeNanoseconds
        var turnParams: [String: Any] = [
            "threadId": threadID,
            "input": [[
                "type": "text",
                "text": input,
                "text_elements": [],
            ]],
            "effort": configuration.effort,
            "summary": "none",
            "personality": "none",
            "approvalPolicy": "never",
            "approvalsReviewer": "user",
        ]
        if configuration.useFastTier {
            turnParams["serviceTier"] = "fast"
        }
        let turnRequestID = try sendRequest(method: "turn/start", params: turnParams)
        let turnEnvelope = try waitForResponse(
            id: turnRequestID,
            deadline: rewriteDeadline,
            stage: "turn/start response"
        )
        let turnStartedAt = DispatchTime.now().uptimeNanoseconds
        let turnResult = try Self.resultObject(from: turnEnvelope)
        guard let turn = turnResult["turn"] as? [String: Any],
              let turnID = turn["id"] as? String,
              !turnID.isEmpty else {
            throw SessionFailure.malformedProtocol("turn/start response omitted turn.id")
        }

        var firstDeltaAt: UInt64?
        var agentMessageCompletedAt: UInt64?
        var latestAgentMessage: String?
        var tokenUsage: CodexAppServerSpeechProcessor.TokenUsage?
        var unexpectedMethods = Set<String>()
        var completedAt: UInt64?

        while completedAt == nil {
            try throwIfCancelled()
            guard let event = try nextEventObject(deadline: rewriteDeadline) else {
                try throwIfCancelled()
                throw SessionFailure.timeout("turn/completed")
            }

            if event["id"] != nil, event["method"] != nil {
                throw SessionFailure.unexpectedServerRequest(
                    event["method"] as? String ?? "unknown"
                )
            }
            guard let method = event["method"] as? String else { continue }
            guard let params = event["params"] as? [String: Any] else {
                unexpectedMethods.insert(method)
                continue
            }

            switch method {
            case "item/agentMessage/delta":
                guard Self.matches(params: params, threadID: threadID, turnID: turnID) else {
                    continue
                }
                if firstDeltaAt == nil,
                   let delta = params["delta"] as? String,
                   !delta.isEmpty {
                    firstDeltaAt = DispatchTime.now().uptimeNanoseconds
                }

            case "item/started", "item/completed":
                guard Self.matches(params: params, threadID: threadID, turnID: turnID) else {
                    continue
                }
                guard let item = params["item"] as? [String: Any],
                      let type = item["type"] as? String else {
                    throw SessionFailure.malformedProtocol("\(method) omitted item.type")
                }
                guard Self.allowedItemTypes.contains(type) else {
                    throw SessionFailure.unexpectedToolItem(type)
                }
                if method == "item/completed", type == "agentMessage",
                   Self.isFinalOrLegacyPhase(item["phase"]),
                   let text = item["text"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        latestAgentMessage = trimmed
                        agentMessageCompletedAt = DispatchTime.now().uptimeNanoseconds
                    }
                }

            case "thread/tokenUsage/updated":
                guard Self.matches(params: params, threadID: threadID, turnID: turnID) else {
                    continue
                }
                tokenUsage = Self.parseTokenUsage(params)

            case "error":
                guard Self.matches(params: params, threadID: threadID, turnID: turnID) else {
                    continue
                }
                if params["willRetry"] as? Bool != true {
                    throw SessionFailure.turnFailed(Self.errorMessage(from: params))
                }

            case "turn/completed":
                guard params["threadId"] as? String == threadID,
                      let completedTurn = params["turn"] as? [String: Any],
                      completedTurn["id"] as? String == turnID else {
                    continue
                }
                guard completedTurn["status"] as? String == "completed" else {
                    throw SessionFailure.turnFailed(Self.turnFailureMessage(completedTurn))
                }
                latestAgentMessage = try Self.finalAgentMessage(from: completedTurn)
                if agentMessageCompletedAt == nil {
                    agentMessageCompletedAt = DispatchTime.now().uptimeNanoseconds
                }
                completedAt = DispatchTime.now().uptimeNanoseconds

            case "account/updated":
                guard let authMode = params["authMode"] as? String,
                      authMode == "chatgpt" || authMode == "chatgptAuthTokens" else {
                    throw SessionFailure.unsafeConfiguration(
                        "authentication changed away from ChatGPT during a rewrite"
                    )
                }

            case "turn/started", "thread/started", "thread/status/changed",
                 "account/rateLimits/updated",
                 "remoteControl/status/changed", "model/verification",
                 "warning", "configWarning":
                // Benign lifecycle/account notifications. Preserve any new
                // methods in metrics so protocol drift is visible in evals.
                break

            default:
                unexpectedMethods.insert(method)
            }
        }

        guard let output = latestAgentMessage else {
            throw SessionFailure.malformedProtocol(
                "turn completed without a completed agentMessage item"
            )
        }

        var serverCanBeReused = true
        do {
            let unsubscribeID = try sendRequest(
                method: "thread/unsubscribe",
                params: ["threadId": threadID]
            )
            let unsubscribeEnvelope = try waitForResponse(
                id: unsubscribeID,
                deadline: Date().addingTimeInterval(Self.unsubscribeTimeout),
                stage: "thread/unsubscribe response"
            )
            let unsubscribeResult = try Self.resultObject(from: unsubscribeEnvelope)
            let status = unsubscribeResult["status"] as? String
            serverCanBeReused = status == "unsubscribed"
                || status == "notSubscribed"
                || status == "notLoaded"
        } catch {
            serverCanBeReused = false
        }

        // Usage is a notification rather than part of turn/completed. If it
        // races just behind the terminal event, waitForResponse queues it while
        // waiting for unsubscribe; fold those events into this same turn.
        for event in takeDeferredObjects() {
            guard let method = event["method"] as? String,
                  let params = event["params"] as? [String: Any] else {
                continue
            }
            switch method {
            case "thread/tokenUsage/updated"
                where Self.matches(params: params, threadID: threadID, turnID: turnID):
                tokenUsage = Self.parseTokenUsage(params)
            case "account/updated":
                guard let authMode = params["authMode"] as? String,
                      authMode == "chatgpt" || authMode == "chatgptAuthTokens" else {
                    throw SessionFailure.unsafeConfiguration(
                        "authentication changed away from ChatGPT during cleanup"
                    )
                }
            case "thread/status/changed", "account/rateLimits/updated",
                 "remoteControl/status/changed", "warning", "configWarning":
                break
            default:
                unexpectedMethods.insert(method)
            }
        }

        let actualCompletedAt = completedAt ?? DispatchTime.now().uptimeNanoseconds
        return RewriteRun(
            output: output,
            threadStartMilliseconds: Self.milliseconds(
                from: threadStartSentAt,
                to: threadStartedAt
            ),
            turnStartResponseMilliseconds: Self.milliseconds(
                from: turnStartSentAt,
                to: turnStartedAt
            ),
            turnToFirstAgentDeltaMilliseconds: Self.optionalMilliseconds(
                from: turnStartSentAt,
                to: firstDeltaAt
            ),
            turnToAgentMessageCompletedMilliseconds: Self.optionalMilliseconds(
                from: turnStartSentAt,
                to: agentMessageCompletedAt
            ),
            turnToCompletedMilliseconds: Self.milliseconds(
                from: turnStartSentAt,
                to: actualCompletedAt
            ),
            firstAgentDeltaUptimeNanoseconds: firstDeltaAt,
            agentMessageCompletedUptimeNanoseconds: agentMessageCompletedAt,
            turnCompletedUptimeNanoseconds: actualCompletedAt,
            tokenUsage: tokenUsage,
            unexpectedNotificationMethods: unexpectedMethods.sorted(),
            serverCanBeReused: serverCanBeReused
        )
    }

    private static func validateInitialize(
        _ result: [String: Any],
        expectedCodexHomeURL: URL
    ) throws {
        guard let codexHome = result["codexHome"] as? String,
              canonicalURL(codexHome).path == expectedCodexHomeURL
                .resolvingSymlinksInPath().standardizedFileURL.path else {
            throw SessionFailure.unsafeConfiguration(
                "server did not use the private Codex home"
            )
        }
        guard let userAgent = result["userAgent"] as? String,
              !userAgent.isEmpty,
              result["platformFamily"] as? String != nil,
              result["platformOs"] as? String != nil else {
            throw SessionFailure.malformedProtocol(
                "initialize response omitted server identity fields"
            )
        }
    }

    private func validateStaticIsolation(
        expectedModelCatalogURL: URL,
        deadline: Date
    ) throws {
        let configID = try sendRequest(
            method: "config/read",
            params: ["includeLayers": true, "cwd": workspaceURL.path]
        )
        let configEnvelope = try waitForResponse(
            id: configID,
            deadline: deadline,
            stage: "config/read response"
        )
        let configResult = try Self.resultObject(from: configEnvelope)
        guard let config = configResult["config"] as? [String: Any] else {
            throw SessionFailure.malformedProtocol("config/read omitted config")
        }

        try Self.requireNil(config["openai_base_url"], label: "openai_base_url")
        guard config["chatgpt_base_url"] as? String == "https://chatgpt.com/backend-api/" else {
            throw SessionFailure.unsafeConfiguration("ChatGPT base URL was overridden")
        }
        try Self.requireEmptyDictionary(config["model_providers"], label: "model_providers")
        try Self.requireEmptyDictionary(config["mcp_servers"], label: "mcp_servers")
        guard let catalogPath = config["model_catalog_json"] as? String,
              Self.canonicalURL(catalogPath).path
                == expectedModelCatalogURL.resolvingSymlinksInPath().standardizedFileURL.path else {
            throw SessionFailure.unsafeConfiguration("lean model catalog was not applied")
        }

        if let layers = configResult["layers"] as? [[String: Any]] {
            for layer in layers {
                guard let name = layer["name"] as? [String: Any],
                      let type = name["type"] as? String else {
                    throw SessionFailure.malformedProtocol("config layer omitted source type")
                }
                if type != "sessionFlags",
                   !Self.isEmptyJSONObject(layer["config"]) {
                    throw SessionFailure.unsafeConfiguration(
                        "non-session Codex configuration layer \(type) was not empty"
                    )
                }
            }
        } else {
            throw SessionFailure.malformedProtocol("config/read omitted layers")
        }

        let requirementsID = try sendRequest(
            method: "configRequirements/read",
            params: [:]
        )
        let requirementsEnvelope = try waitForResponse(
            id: requirementsID,
            deadline: deadline,
            stage: "configRequirements/read response"
        )
        let requirementsResult = try Self.resultObject(from: requirementsEnvelope)
        try Self.requireNil(
            requirementsResult["requirements"],
            label: "managed configuration requirements"
        )

        let skillsID = try sendRequest(
            method: "skills/list",
            params: ["cwds": [workspaceURL.path], "forceReload": true]
        )
        let skillsEnvelope = try waitForResponse(
            id: skillsID,
            deadline: deadline,
            stage: "skills/list response"
        )
        let skillsResult = try Self.resultObject(from: skillsEnvelope)
        guard let skillEntries = skillsResult["data"] as? [[String: Any]],
              !skillEntries.isEmpty,
              skillEntries.allSatisfy({ entry in
                  (entry["skills"] as? [Any])?.isEmpty == true
                      && (entry["errors"] as? [Any])?.isEmpty == true
              }) else {
            throw SessionFailure.unsafeConfiguration("speech thread discovered skills")
        }

        let hooksID = try sendRequest(
            method: "hooks/list",
            params: ["cwds": [workspaceURL.path]]
        )
        let hooksEnvelope = try waitForResponse(
            id: hooksID,
            deadline: deadline,
            stage: "hooks/list response"
        )
        let hooksResult = try Self.resultObject(from: hooksEnvelope)
        guard let hookEntries = hooksResult["data"] as? [[String: Any]],
              !hookEntries.isEmpty,
              hookEntries.allSatisfy({ entry in
                  (entry["hooks"] as? [Any])?.isEmpty == true
                      && (entry["warnings"] as? [Any])?.isEmpty == true
                      && (entry["errors"] as? [Any])?.isEmpty == true
              }) else {
            throw SessionFailure.unsafeConfiguration("speech thread discovered hooks")
        }
    }

    private func validateSubscription(deadline: Date) throws {
        let accountID = try sendRequest(
            method: "account/read",
            params: ["refreshToken": false]
        )
        let accountEnvelope = try waitForResponse(
            id: accountID,
            deadline: deadline,
            stage: "account/read response"
        )
        let accountResult = try Self.resultObject(from: accountEnvelope)
        guard accountResult["requiresOpenaiAuth"] as? Bool == true,
              let account = accountResult["account"] as? [String: Any],
              account["type"] as? String == "chatgpt" else {
            throw SessionFailure.unsafeConfiguration(
                "authentication is not a ChatGPT subscription"
            )
        }
    }

    private func validateNoMCPServers(
        threadID: String?,
        deadline: Date
    ) throws {
        var cursor: String?
        for _ in 0..<10 {
            var params: [String: Any] = ["detail": "toolsAndAuthOnly"]
            if let threadID { params["threadId"] = threadID }
            if let cursor { params["cursor"] = cursor }
            let requestID = try sendRequest(method: "mcpServerStatus/list", params: params)
            let envelope = try waitForResponse(
                id: requestID,
                deadline: deadline,
                stage: "mcpServerStatus/list response"
            )
            let result = try Self.resultObject(from: envelope)
            guard let data = result["data"] as? [Any] else {
                throw SessionFailure.malformedProtocol(
                    "mcpServerStatus/list omitted data"
                )
            }
            guard data.isEmpty else {
                throw SessionFailure.unsafeConfiguration("speech thread discovered MCP servers")
            }
            guard let next = result["nextCursor"] else { return }
            if next is NSNull { return }
            guard let nextCursor = next as? String, !nextCursor.isEmpty else {
                throw SessionFailure.malformedProtocol(
                    "mcpServerStatus/list returned an invalid cursor"
                )
            }
            cursor = nextCursor
        }
        throw SessionFailure.malformedProtocol("mcpServerStatus/list pagination did not terminate")
    }

    private func sendRequest(method: String, params: [String: Any]) throws -> Int {
        let id = state.withLock { state -> Int in
            let id = state.nextRequestID
            state.nextRequestID += 1
            return id
        }
        try sendJSONObject(["id": id, "method": method, "params": params])
        return id
    }

    private func sendNotification(method: String) throws {
        try sendJSONObject(["method": method])
    }

    private func sendJSONObject(_ object: [String: Any]) throws {
        try throwIfCancelled()
        let data: Data
        do {
            var encoded = try JSONSerialization.data(
                withJSONObject: object,
                options: [.withoutEscapingSlashes]
            )
            encoded.append(0x0A)
            data = encoded
        } catch {
            throw SessionFailure.io("Could not encode \(object["method"] ?? "request"): \(error.localizedDescription)")
        }

        do {
            try writeLock.withLock { _ in
                try stdinHandle.write(contentsOf: data)
            }
        } catch {
            throw SessionFailure.io("Could not write App Server request: \(error.localizedDescription)")
        }
    }

    private func waitForResponse(
        id: Int,
        deadline: Date,
        stage: String
    ) throws -> [String: Any] {
        while true {
            try throwIfCancelled()
            let pollDeadline = min(deadline, Date().addingTimeInterval(0.1))
            guard let object = try nextObject(deadline: pollDeadline) else {
                try throwIfCancelled()
                if !process.isRunning {
                    let stderr = processIO.stderrBuffer.string()
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    throw SessionFailure.io(
                        stderr.isEmpty
                            ? "App Server exited while waiting for \(stage)."
                            : "App Server exited while waiting for \(stage): \(stderr)"
                    )
                }
                if Date() < deadline { continue }
                throw SessionFailure.timeout(stage)
            }

            if object["method"] != nil, object["id"] != nil {
                throw SessionFailure.unexpectedServerRequest(
                    object["method"] as? String ?? "unknown"
                )
            }
            guard Self.integer(object["id"]) == id else {
                if object["method"] != nil {
                    deferredObjectsLock.lock()
                    deferredObjects.append(object)
                    deferredObjectsLock.unlock()
                }
                continue
            }
            if let error = object["error"] as? [String: Any] {
                throw SessionFailure.responseError(Self.errorMessage(from: error))
            }
            return object
        }
    }

    private func nextObject(deadline: Date) throws -> [String: Any]? {
        while let line = processIO.lineQueue.nextLine(deadline: deadline) {
            let trimmed = line.drop(while: {
                $0 == 0x0D || $0 == 0x20 || $0 == 0x09
            })
            guard !trimmed.isEmpty else { continue }
            do {
                let json = try JSONSerialization.jsonObject(with: Data(trimmed))
                guard let object = json as? [String: Any] else {
                    throw SessionFailure.malformedProtocol("JSONL line was not an object")
                }
                return object
            } catch let failure as SessionFailure {
                throw failure
            } catch {
                throw SessionFailure.malformedProtocol(error.localizedDescription)
            }
        }
        return nil
    }

    private func nextEventObject(deadline: Date) throws -> [String: Any]? {
        deferredObjectsLock.lock()
        if !deferredObjects.isEmpty {
            let object = deferredObjects.removeFirst()
            deferredObjectsLock.unlock()
            return object
        }
        deferredObjectsLock.unlock()
        return try nextObject(deadline: deadline)
    }

    private func takeDeferredObjects() -> [[String: Any]] {
        deferredObjectsLock.lock()
        defer { deferredObjectsLock.unlock() }
        let objects = deferredObjects
        deferredObjects.removeAll(keepingCapacity: true)
        return objects
    }

    private func throwIfCancelled() throws {
        if Task.isCancelled || state.withLock({ $0.cancelled || $0.shutDown }) {
            throw SessionFailure.cancelled
        }
    }

    private static func resultObject(from envelope: [String: Any]) throws -> [String: Any] {
        guard let result = envelope["result"] as? [String: Any] else {
            throw SessionFailure.malformedProtocol("response omitted result object")
        }
        return result
    }

    private static func validateThreadStart(
        result: [String: Any],
        configuration: RewriteConfiguration,
        workspaceURL: URL
    ) throws -> String {
        guard let instructionSources = result["instructionSources"] as? [Any],
              instructionSources.isEmpty else {
            throw SessionFailure.unsafeConfiguration(
                "thread loaded user or project instruction files"
            )
        }
        guard result["approvalPolicy"] as? String == "never" else {
            throw SessionFailure.unsafeConfiguration("approval policy was not never")
        }
        guard result["approvalsReviewer"] as? String == "user" else {
            throw SessionFailure.unsafeConfiguration("approval reviewer was not user")
        }
        guard let sandbox = result["sandbox"] as? [String: Any],
              sandbox["type"] as? String == "readOnly",
              sandbox["networkAccess"] as? Bool == false else {
            throw SessionFailure.unsafeConfiguration("sandbox was not read-only")
        }
        guard let responseCWD = result["cwd"] as? String,
              URL(fileURLWithPath: responseCWD, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
                == workspaceURL.resolvingSymlinksInPath().standardizedFileURL else {
            throw SessionFailure.unsafeConfiguration("working directory was not isolated")
        }
        guard result["model"] as? String == configuration.model else {
            throw SessionFailure.unsafeConfiguration("server changed the requested model")
        }
        guard result["modelProvider"] as? String == "openai" else {
            throw SessionFailure.unsafeConfiguration("model provider was not OpenAI")
        }
        guard result["reasoningEffort"] as? String == configuration.effort else {
            throw SessionFailure.unsafeConfiguration("reasoning effort was not applied")
        }
        if configuration.useFastTier,
           result["serviceTier"] as? String != "fast" {
            throw SessionFailure.unsafeConfiguration("fast service tier was not applied")
        }
        if !configuration.useFastTier,
           let serviceTier = result["serviceTier"],
           !(serviceTier is NSNull),
           serviceTier as? String != "default" {
            throw SessionFailure.unsafeConfiguration(
                "unexpected service tier was applied: \(String(describing: serviceTier))"
            )
        }
        guard let thread = result["thread"] as? [String: Any],
              let threadID = thread["id"] as? String,
              !threadID.isEmpty else {
            throw SessionFailure.malformedProtocol("thread/start response omitted thread.id")
        }
        guard thread["ephemeral"] as? Bool == true,
              thread["path"] == nil || thread["path"] is NSNull else {
            throw SessionFailure.unsafeConfiguration("thread was persisted to disk")
        }
        if let threadCWD = thread["cwd"] as? String {
            guard URL(fileURLWithPath: threadCWD, isDirectory: true)
                .resolvingSymlinksInPath().standardizedFileURL
                    == workspaceURL.resolvingSymlinksInPath().standardizedFileURL else {
                throw SessionFailure.unsafeConfiguration("thread cwd was not isolated")
            }
        }
        return threadID
    }

    private static let allowedItemTypes: Set<String> = [
        "userMessage",
        "reasoning",
        "agentMessage",
    ]

    private static func isFinalOrLegacyPhase(_ value: Any?) -> Bool {
        value == nil || value is NSNull || value as? String == "final_answer"
    }

    private static func finalAgentMessage(from turn: [String: Any]) throws -> String {
        guard let items = turn["items"] as? [[String: Any]] else {
            throw SessionFailure.malformedProtocol("turn/completed omitted turn.items")
        }
        let candidates = items.compactMap { item -> String? in
            guard item["type"] as? String == "agentMessage",
                  isFinalOrLegacyPhase(item["phase"]),
                  let text = item["text"] as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        guard let final = candidates.last else {
            throw SessionFailure.malformedProtocol(
                "turn completed without a final agentMessage summary"
            )
        }
        return final
    }

    private static func matches(
        params: [String: Any],
        threadID: String,
        turnID: String
    ) -> Bool {
        params["threadId"] as? String == threadID
            && params["turnId"] as? String == turnID
    }

    private static func parseTokenUsage(
        _ params: [String: Any]
    ) -> CodexAppServerSpeechProcessor.TokenUsage? {
        guard let tokenUsage = params["tokenUsage"] as? [String: Any],
              let total = (tokenUsage["total"] ?? tokenUsage["totalTokenUsage"])
                as? [String: Any],
              let inputTokens = integer(total["inputTokens"]),
              let cachedInputTokens = integer(total["cachedInputTokens"]),
              let outputTokens = integer(total["outputTokens"]),
              let reasoningOutputTokens = integer(total["reasoningOutputTokens"]),
              let totalTokens = integer(total["totalTokens"]) else {
            return nil
        }
        return CodexAppServerSpeechProcessor.TokenUsage(
            inputTokens: inputTokens,
            cachedInputTokens: cachedInputTokens,
            cacheWriteInputTokens: integer(total["cacheWriteInputTokens"]) ?? 0,
            outputTokens: outputTokens,
            reasoningOutputTokens: reasoningOutputTokens,
            totalTokens: totalTokens
        )
    }

    private static func turnFailureMessage(_ turn: [String: Any]) -> String {
        if let error = turn["error"] as? [String: Any] {
            return errorMessage(from: error)
        }
        return turn["status"] as? String ?? "unknown failure"
    }

    private static func errorMessage(from object: [String: Any]) -> String {
        if let message = object["message"] as? String { return message }
        if let error = object["error"] as? [String: Any] {
            return errorMessage(from: error)
        }
        if let code = object["code"] as? String { return code }
        return "unknown error"
    }

    private static func integer(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        return (value as? NSNumber)?.intValue
    }

    private static func canonicalURL(_ path: String) -> URL {
        URL(fileURLWithPath: path, isDirectory: false)
            .resolvingSymlinksInPath().standardizedFileURL
    }

    private static func requireNil(_ value: Any?, label: String) throws {
        guard value == nil || value is NSNull else {
            throw SessionFailure.unsafeConfiguration("\(label) was configured")
        }
    }

    private static func requireEmptyDictionary(_ value: Any?, label: String) throws {
        guard value == nil
                || value is NSNull
                || (value as? [String: Any])?.isEmpty == true else {
            throw SessionFailure.unsafeConfiguration("\(label) was not empty")
        }
    }

    private static func isEmptyJSONObject(_ value: Any?) -> Bool {
        value == nil
            || value is NSNull
            || (value as? [String: Any])?.isEmpty == true
    }

    private static func optionalMilliseconds(from start: UInt64, to end: UInt64?) -> Double? {
        guard let end, end >= start else { return nil }
        return Double(end - start) / 1_000_000
    }

    private static func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000
    }

    private static func terminateThenKillIfNeeded(
        _ process: Process,
        gracePeriod: TimeInterval = 1
    ) {
        guard process.isRunning else { return }
        let processIdentifier = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + gracePeriod
        ) {
            guard process.isRunning,
                  process.processIdentifier == processIdentifier else { return }
            _ = Darwin.kill(processIdentifier, SIGKILL)
        }
    }

    private static let appServerArguments: [String] = [
        "app-server",
        "--stdio",
        "--strict-config",
        "--disable", "apps",
        "--disable", "plugins",
        "--disable", "remote_plugin",
        "--disable", "skill_search",
        "--disable", "multi_agent",
        "--disable", "in_app_browser",
        "--disable", "shell_tool",
        "--disable", "unified_exec",
        "--disable", "hooks",
        "--disable", "memories",
        "--disable", "skill_mcp_dependency_install",
        "--disable", "image_generation",
        "--disable", "view_image",
        "--disable", "goals",
        "--disable", "default_mode_request_user_input",
        "--disable", "request_permissions_tool",
        "--disable", "workspace_dependencies",
        "--disable", "tool_suggest",
        "--disable", "code_mode",
        "--disable", "code_mode_only",
        "--disable", "browser_use",
        "--disable", "computer_use",
        "--disable", "auth_elicitation",
        "--disable", "tool_call_mcp_elicitation",
        "-c", "include_permissions_instructions=false",
        "-c", "include_apps_instructions=false",
        "-c", "include_collaboration_mode_instructions=false",
        "-c", "include_environment_context=false",
        "-c", "agents.enabled=false",
        "-c", "skills.bundled.enabled=false",
        "-c", "skills.include_instructions=false",
        "-c", "orchestrator.skills.enabled=false",
        "-c", "orchestrator.mcp.enabled=false",
        "-c", "tools.experimental_request_user_input.enabled=false",
        "-c", "tools.update_plan.enabled=false",
        "-c", "tools.web_search=false",
    ]
}
