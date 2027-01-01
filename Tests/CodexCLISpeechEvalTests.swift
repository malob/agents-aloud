import Foundation
import Testing
@testable import AgentsAloud

// Hosted eval harness for the Codex speech rewriter. The focused transport
// comparison is the decision gate; the older matrix remains available for
// broader model/effort exploration.
//
//  1. `smokeSingleInvocation` — one call at the shipping Luna / low /
//     low defaults. Validates the wiring end-to-end before committing
//     to the full matrix; prints latency and output.
//
//  2. `emitMatrixComparisonEval` — focused 3-D sweep:
//        models    = every user-facing CodexCLIModel
//        effort    = low, medium
//        verbosity = low, medium
//     = 12 invocations, written to a markdown file with summary table
//     + full outputs grouped by model. Sequential to keep latency
//     numbers honest. The fast service tier stays off, matching the app.
//
//  3. `emitExecJSONAndAppServerComparison` — a 32-turn balanced fixture
//     run that isolates exec JSON parsing, replacement instructions, and
//     a persistent App Server while keeping Luna / low / low constant.
//
// All tests are env-gated (ENABLE_SPEECH_EVAL=1) and require the user
// to be authenticated via `codex login`.
//
// Run smoke only:
//   ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/smokeSingleInvocation
//
// Run matrix:
//   ENABLE_SPEECH_EVAL=1 swift test --filter CodexCLISpeechEvalTests/emitMatrixComparisonEval
//
// Output: `eval-output/codex-eval-*.md`. Most generated reports are ignored;
// selected 2026-08-25 baselines are tracked. See docs/rewriter-optimization.md
// for the parked experiment's decisions, caveats, and restart commands.
struct CodexCLISpeechEvalTests {
    private static var isEvalEnabled: Bool {
        ProcessInfo.processInfo.environment["ENABLE_SPEECH_EVAL"] == "1"
    }

    private enum ComparisonBackend: String, CaseIterable, Sendable {
        case execOutputFile
        case execJSONPrompt
        case execJSONReplacement
        case appServerReplacement

        var displayName: String {
            switch self {
            case .execOutputFile: "exec output-file"
            case .execJSONPrompt: "exec JSON / prompt"
            case .execJSONReplacement: "exec JSON / replacement"
            case .appServerReplacement: "App Server / replacement"
            }
        }
    }

    private struct QualityRequirement: Sendable {
        let label: String
        let alternatives: [String]
        // Every group must contribute at least one matching phrase. This is
        // less brittle than requiring one exact generated sentence. This is a
        // lexical heuristic, not proof that table/code associations survived;
        // backend decisions still require semantic review of full outputs.
        let termGroups: [[String]]

        init(
            label: String,
            alternatives: [String],
            termGroups: [[String]] = []
        ) {
            self.label = label
            self.alternatives = alternatives
            self.termGroups = termGroups
        }
    }

    private struct ComparisonFixture: Sendable {
        let name: String
        let input: String
        let requirements: [QualityRequirement]
        let forbiddenFragments: [String]
    }

    private struct ComparisonMetrics: Sendable {
        // Earliest point at which the completed rewrite is semantically safe
        // to hand to TTS for the candidate backend.
        let totalMilliseconds: Double
        // Full eval call wall time. JSON eval intentionally waits for process
        // exit so this captures the same invocation's teardown tail.
        let harnessWallMilliseconds: Double
        let firstSignalMilliseconds: Double?
        let agentMessageCompletedMilliseconds: Double?
        let turnCompletedMilliseconds: Double?
        let processExitMilliseconds: Double?
        let serverInitializationMilliseconds: Double?
        let threadStartMilliseconds: Double?
        let inputTokens: Int?
        let cachedInputTokens: Int?
        let outputTokens: Int?
        let reasoningOutputTokens: Int?
        let detail: String
    }

    private struct ComparisonResult: Sendable {
        let fixtureIndex: Int
        let fixtureName: String
        let backend: ComparisonBackend
        let orderPosition: Int
        let output: String
        let wasRewritten: Bool
        let metrics: ComparisonMetrics
        let passedQualityChecks: Int
        let totalQualityChecks: Int
        let failedQualityChecks: [String]
        let protocolFailures: [String]
        let failureDescription: String?
    }

    @Test(.enabled(if: isEvalEnabled))
    func smokeSingleInvocation() async throws {
        guard await CommandSearchPath.shared.locate("codex") != nil else {
            Issue.record("codex CLI not found on PATH")
            return
        }

        let processor = CodexCLISpeechProcessor(
            model: CodexCLIModel.defaultValue.cliArgument,
            effort: CodexCLIEffort.defaultValue.cliArgument,
            verbosity: CodexCLIVerbosity.defaultValue.cliArgument
        )
        let start = ContinuousClock.now
        let output = await processor.process(text: Self.representativeInput)
        let elapsed = ContinuousClock.now - start

        let identicalToInput = output == Self.representativeInput
        print("Codex smoke test: \(formatDuration(elapsed))")
        print("Identical to input: \(identicalToInput)")
        print("Output length: \(output.count)")
        print("Output:\n\(output)")

        // No assertion on quality — just that something other than
        // passthrough came back. If the CLI is misconfigured the
        // output equals the input (passthrough fallback).
        #expect(!identicalToInput, "Codex returned passthrough — check OSLog for the failure reason")
    }

    @Test(.enabled(if: isEvalEnabled))
    func smokePersistentAppServer() async throws {
        guard await CommandSearchPath.shared.locate("codex") != nil else {
            Issue.record("codex CLI not found on PATH")
            return
        }

        let processor = CodexAppServerSpeechProcessor(
            model: CodexCLIModel.defaultValue.cliArgument,
            effort: CodexCLIEffort.low.cliArgument,
            verbosity: CodexCLIVerbosity.low.cliArgument
        )
        let first = await processor.processForEvaluation(text: Self.representativeInput)
        let second = await processor.processForEvaluation(text: Self.shortMarkdownInput)
        await processor.shutdown()

        print("App Server first: \(describe(first))")
        print("App Server first output:\n\(first.text)")
        print("App Server second: \(describe(second))")
        print("App Server second output:\n\(second.text)")

        #expect(first.wasRewritten)
        #expect(second.wasRewritten)
        #expect(first.metrics?.serverWasCold == true)
        #expect(second.metrics?.serverWasCold == false)
    }

    @Test(.enabled(if: isEvalEnabled))
    func emitExecJSONAndAppServerComparison() async throws {
        guard await CommandSearchPath.shared.locate("codex") != nil else {
            Issue.record("codex CLI not found on PATH")
            return
        }

        let fixtures = Self.comparisonFixtures
        // An eight-row balanced Latin/reverse-Latin design: every backend
        // appears exactly twice in each ordinal position. That keeps model
        // provisioning drift and warm-up from consistently favoring one path.
        let orders: [[ComparisonBackend]] = [
            [.execOutputFile, .execJSONPrompt, .appServerReplacement, .execJSONReplacement],
            [.execJSONReplacement, .appServerReplacement, .execJSONPrompt, .execOutputFile],
            [.execJSONPrompt, .execJSONReplacement, .execOutputFile, .appServerReplacement],
            [.appServerReplacement, .execOutputFile, .execJSONReplacement, .execJSONPrompt],
            [.execJSONReplacement, .appServerReplacement, .execJSONPrompt, .execOutputFile],
            [.execOutputFile, .execJSONPrompt, .appServerReplacement, .execJSONReplacement],
            [.appServerReplacement, .execOutputFile, .execJSONReplacement, .execJSONPrompt],
            [.execJSONPrompt, .execJSONReplacement, .execOutputFile, .appServerReplacement],
        ]
        #expect(fixtures.count == orders.count)

        var results: [ComparisonResult] = []

        for familyStart in stride(from: 0, to: fixtures.count, by: 2) {
            // One process per matched family: the first D observation is
            // cold and the second warm. Across the four family schedules,
            // both cold and warm D occupy every order position once.
            let appServer = CodexAppServerSpeechProcessor(
                model: CodexCLIModel.defaultValue.cliArgument,
                effort: CodexCLIEffort.low.cliArgument,
                verbosity: CodexCLIVerbosity.low.cliArgument,
                useFastTier: false
            )
            for fixtureIndex in familyStart..<(familyStart + 2) {
                let fixture = fixtures[fixtureIndex]
                for (position, backend) in orders[fixtureIndex].enumerated() {
                    let result = await runComparison(
                        fixture: fixture,
                        fixtureIndex: fixtureIndex,
                        backend: backend,
                        orderPosition: position + 1,
                        appServer: appServer
                    )
                    results.append(result)
                    print(
                        "[\(results.count)/\(fixtures.count * ComparisonBackend.allCases.count)] "
                            + "\(fixture.name) / \(backend.displayName): "
                            + "\(Int(result.metrics.totalMilliseconds))ms, "
                            + "quality \(result.passedQualityChecks)/\(result.totalQualityChecks)"
                    )
                    if !result.failedQualityChecks.isEmpty {
                        print("  quality flags: \(result.failedQualityChecks.joined(separator: "; "))")
                    }
                    if !result.protocolFailures.isEmpty {
                        print("  protocol flags: \(result.protocolFailures.joined(separator: "; "))")
                    }
                    // Eval JSON waits for exit, but a short neutral gap keeps
                    // provider-side request bursts from becoming concurrent.
                    try await Task.sleep(for: .milliseconds(350))
                }
            }
            await appServer.shutdown()
        }

        let outputURL = try resolveOutputURL(name: "codex-eval-transport-app-server")
        let markdown = renderComparisonMarkdown(fixtures: fixtures, results: results)
        try markdown.write(to: outputURL, atomically: true, encoding: .utf8)
        print("Eval output: \(outputURL.path)")

        #expect(results.count == fixtures.count * ComparisonBackend.allCases.count)
        #expect(results.allSatisfy { $0.wasRewritten })
        #expect(results.allSatisfy { $0.protocolFailures.isEmpty })
        #expect(results.allSatisfy { $0.failedQualityChecks.isEmpty })
    }

    // Quality gate for the model picker: every offered model against every
    // fixture at the shipping settings, two samples each. The lanes run side
    // by side, so latencies compare models under equal load and aren't
    // absolute numbers.
    @Test(.enabled(if: isEvalEnabled))
    func emitModelComparison() async throws {
        guard await CommandSearchPath.shared.locate("codex") != nil else {
            Issue.record("codex CLI not found on PATH")
            return
        }
        struct Sample: Sendable {
            let model: String
            let fixture: String
            let round: Int
            let milliseconds: Double
            let passed: Int
            let total: Int
            let failures: [String]
            let wasRewritten: Bool
            let output: String
        }

        let samples = await withTaskGroup(of: [Sample].self) { group in
            for model in CodexCLIModel.allCases.map(\.cliArgument) {
                for round in 1...2 {
                    group.addTask {
                        let processor = CodexCLISpeechProcessor(model: model)
                        var lane: [Sample] = []
                        for fixture in Self.comparisonFixtures {
                            let start = ContinuousClock.now
                            let result = await processor.processForEvaluation(text: fixture.input)
                            let quality = Self.assessQuality(output: result.text, fixture: fixture)
                            lane.append(Sample(
                                model: model,
                                fixture: fixture.name,
                                round: round,
                                milliseconds: Self.durationMs(ContinuousClock.now - start),
                                passed: quality.passed,
                                total: quality.total,
                                failures: quality.failures,
                                wasRewritten: result.wasRewritten,
                                output: result.text
                            ))
                        }
                        return lane
                    }
                }
            }
            return await group.reduce(into: [Sample]()) { $0 += $1 }
        }

        var markdown = "# Codex speech rewriter: model comparison\n\nRun at: \(Date().formatted())\n\n"
        markdown += "| Model | Rewritten | Checks passed | Median latency |\n|---|---|---|---|\n"
        for model in CodexCLIModel.allCases.map(\.cliArgument) {
            let own = samples.filter { $0.model == model }
            let passed = own.map(\.passed).reduce(0, +)
            let total = own.map(\.total).reduce(0, +)
            let latency = Self.formatMilliseconds(Self.median(own.map(\.milliseconds)))
            markdown += "| \(model) | \(own.filter(\.wasRewritten).count)/\(own.count) | \(passed)/\(total) | \(latency) |\n"
        }
        for sample in samples.sorted(by: { ($0.fixture, $0.model, $0.round) < ($1.fixture, $1.model, $1.round) }) {
            markdown += "\n## \(sample.fixture): \(sample.model) #\(sample.round) (\(Int(sample.milliseconds)) ms)\n\n"
            markdown += sample.failures.isEmpty ? "" : "**Flags:** \(sample.failures.joined(separator: "; "))\n\n"
            markdown += "```\n\(sample.output)\n```\n"
        }
        let outputURL = try resolveOutputURL(name: "codex-eval-models")
        try markdown.write(to: outputURL, atomically: true, encoding: .utf8)
        print("Eval output: \(outputURL.path)")
    }

    @Test(.enabled(if: isEvalEnabled))
    func emitMatrixComparisonEval() async throws {
        guard await CommandSearchPath.shared.locate("codex") != nil else {
            Issue.record("codex CLI not found on PATH")
            return
        }

        let outputURL = try resolveOutputURL(name: "codex-eval-matrix")
        let models = CodexCLIModel.allCases.map(\.cliArgument)
        let efforts = ["low", "medium"]
        let verbosities = ["low", "medium"]
        let totalCount = models.count * efforts.count * verbosities.count

        var markdown = "# Codex CLI Speech Rewriter — Focused Matrix Sweep\n\n"
        markdown.append("Run at: \(Date().formatted())\n\n")
        markdown.append("Same representative input rewritten across the full Cartesian product of:\n")
        markdown.append("- **Models:** \(models.joined(separator: ", "))\n")
        markdown.append("- **Effort:** low, medium (`model_reasoning_effort`)\n")
        markdown.append("- **Verbosity:** low, medium (`model_verbosity`)\n")
        markdown.append("- **Service tier:** default (no `fast` override)\n\n")
        markdown.append("Total: \(totalCount) combinations, sequential (no concurrent API queueing).\n\n")
        markdown.append("---\n\n## Input\n\n```\n\(Self.representativeInput)\n```\n\n")
        markdown.append("Character count: \(Self.representativeInput.count)\n\n---\n\n")

        // Run the full matrix, keeping a flat result list. Group/render
        // afterward.
        struct Result {
            let model: String
            let effort: String
            let verbosity: String
            let latencyMs: Double
            let output: String
            let identicalToInput: Bool
        }
        var results: [Result] = []

        for model in models {
            for effort in efforts {
                for verbosity in verbosities {
                    let processor = CodexCLISpeechProcessor(
                        model: model,
                        effort: effort,
                        verbosity: verbosity
                    )
                    let start = ContinuousClock.now
                    let output = await processor.process(text: Self.representativeInput)
                    let elapsed = ContinuousClock.now - start

                    let latencyMs = Self.durationMs(elapsed)
                    let identical = output == Self.representativeInput
                    results.append(Result(
                        model: model,
                        effort: effort,
                        verbosity: verbosity,
                        latencyMs: latencyMs,
                        output: output,
                        identicalToInput: identical
                    ))
                    print("[\(results.count)/\(totalCount)] \(model) effort=\(effort) verbosity=\(verbosity): \(Int(latencyMs))ms")
                }
            }
        }

        // Summary table at the top — easiest read for picking defaults.
        markdown.append("## Summary\n\n")
        markdown.append("| Model | Effort | Verbosity | Latency | Output Chars | Notes |\n")
        markdown.append("|-------|--------|-----------|---------|--------------|-------|\n")
        for result in results {
            let latency = "\(Int(result.latencyMs))ms"
            let chars = result.identicalToInput ? "—" : "\(result.output.count)"
            let notes = result.identicalToInput ? "PASSTHROUGH" : ""
            markdown.append("| \(result.model) | \(result.effort) | \(result.verbosity) | \(latency) | \(chars) | \(notes) |\n")
        }
        markdown.append("\n---\n\n")

        // Full outputs grouped by model so per-model quality patterns
        // are easy to skim.
        for model in models {
            markdown.append("## Model: \(model)\n\n")
            for result in results where result.model == model {
                markdown.append("### effort=\(result.effort), verbosity=\(result.verbosity)\n\n")
                markdown.append("**Latency:** \(Int(result.latencyMs))ms\n\n")
                if result.identicalToInput {
                    markdown.append("**PASSTHROUGH** — CLI returned non-zero or empty; check OSLog\n\n")
                } else {
                    markdown.append("**Output length:** \(result.output.count) chars\n\n")
                    markdown.append("```\n\(result.output)\n```\n\n")
                }
                markdown.append("---\n\n")
            }
        }

        try markdown.write(to: outputURL, atomically: true, encoding: .utf8)
        print("Eval output: \(outputURL.path)")
    }

    private func runComparison(
        fixture: ComparisonFixture,
        fixtureIndex: Int,
        backend: ComparisonBackend,
        orderPosition: Int,
        appServer: CodexAppServerSpeechProcessor
    ) async -> ComparisonResult {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let output: String
        let wasRewritten: Bool
        let metrics: ComparisonMetrics
        let failureDescription: String?
        var protocolFailures: [String] = []

        switch backend {
        case .execOutputFile, .execJSONPrompt, .execJSONReplacement:
            let executionMode: CodexCLISpeechProcessor.ExecutionMode =
                backend == .execOutputFile ? .outputFileAfterExit : .jsonEventsAndProcessExit
            let instructionDelivery: CodexCLISpeechProcessor.InstructionDelivery =
                backend == .execJSONReplacement ? .modelInstructionsFile : .promptArgument
            let processor = CodexCLISpeechProcessor(
                model: CodexCLIModel.defaultValue.cliArgument,
                effort: CodexCLIEffort.low.cliArgument,
                verbosity: CodexCLIVerbosity.low.cliArgument,
                useFastTier: false,
                instructionDelivery: instructionDelivery,
                executionMode: executionMode
            )
            let result = await processor.processForEvaluation(text: fixture.input)
            let elapsed = Self.milliseconds(
                from: startedAt,
                to: DispatchTime.now().uptimeNanoseconds
            )
            output = result.text
            wasRewritten = result.wasRewritten
            failureDescription = result.wasRewritten ? nil : "exec returned passthrough"
            let usage = result.metrics?.tokenUsage
            if backend == .execOutputFile {
                if result.metrics?.completionSource != .outputFileAfterExit {
                    protocolFailures.append("expected output-file completion")
                }
                if result.metrics?.callToProcessExitMilliseconds == nil {
                    protocolFailures.append("missing process-exit timing")
                }
            } else {
                if result.metrics?.completionSource != .jsonTerminalEvent {
                    protocolFailures.append("expected JSON terminal completion")
                }
                if result.metrics?.malformedJSONLineCount != 0 {
                    protocolFailures.append("malformed JSON events")
                }
                if result.metrics?.callToAgentMessageCompletedMilliseconds == nil {
                    protocolFailures.append("missing agent-message timing")
                }
                if result.metrics?.callToTurnCompletedMilliseconds == nil {
                    protocolFailures.append("missing turn-completed timing")
                }
                if result.metrics?.callToProcessExitMilliseconds == nil {
                    protocolFailures.append("missing process-exit timing")
                }
                if usage == nil {
                    protocolFailures.append("missing token usage")
                }
            }
            let candidateVisibleTotal = backend == .execOutputFile
                ? result.metrics?.callToReturnMilliseconds
                : result.metrics?.callToTurnCompletedMilliseconds
            metrics = ComparisonMetrics(
                totalMilliseconds: candidateVisibleTotal
                    ?? result.metrics?.callToReturnMilliseconds
                    ?? elapsed,
                harnessWallMilliseconds: elapsed,
                firstSignalMilliseconds: result.metrics?.callToFirstEventMilliseconds,
                agentMessageCompletedMilliseconds:
                    result.metrics?.callToAgentMessageCompletedMilliseconds,
                turnCompletedMilliseconds: result.metrics?.callToTurnCompletedMilliseconds,
                processExitMilliseconds: result.metrics?.callToProcessExitMilliseconds,
                serverInitializationMilliseconds: nil,
                threadStartMilliseconds: nil,
                inputTokens: usage?.inputTokens,
                cachedInputTokens: usage?.cachedInputTokens,
                outputTokens: usage?.outputTokens,
                reasoningOutputTokens: usage?.reasoningOutputTokens,
                detail: result.metrics?.completionSource.rawValue ?? "no metrics"
            )

        case .appServerReplacement:
            let result = await appServer.processForEvaluation(text: fixture.input)
            let elapsed = Self.milliseconds(
                from: startedAt,
                to: DispatchTime.now().uptimeNanoseconds
            )
            output = result.text
            wasRewritten = result.wasRewritten
            failureDescription = result.failureDescription
            let usage = result.metrics?.tokenUsage
            if let appMetrics = result.metrics {
                if appMetrics.callToAgentMessageCompletedMilliseconds == nil {
                    protocolFailures.append("missing agent-message timing")
                }
                if appMetrics.tokenUsage == nil {
                    protocolFailures.append("missing token usage")
                }
                if !appMetrics.serverCanBeReused {
                    protocolFailures.append("server was not reusable")
                }
                if !appMetrics.unexpectedNotificationMethods.isEmpty {
                    protocolFailures.append("unexpected App Server notifications")
                }
                let expectedCold = fixtureIndex.isMultiple(of: 2)
                if appMetrics.serverWasCold != expectedCold {
                    protocolFailures.append(
                        expectedCold ? "expected cold server" : "expected warm server"
                    )
                }
            } else {
                protocolFailures.append("missing App Server metrics")
            }
            let detail: String
            if let appMetrics = result.metrics {
                var parts = [appMetrics.serverWasCold ? "cold" : "warm"]
                if !appMetrics.serverCanBeReused {
                    parts.append("server-not-reusable")
                }
                if !appMetrics.unexpectedNotificationMethods.isEmpty {
                    parts.append(
                        "unexpected="
                            + appMetrics.unexpectedNotificationMethods.joined(separator: ",")
                    )
                }
                detail = parts.joined(separator: "; ")
            } else {
                detail = "no metrics"
            }
            metrics = ComparisonMetrics(
                totalMilliseconds: result.metrics?.callToTurnCompletedMilliseconds ?? elapsed,
                harnessWallMilliseconds: elapsed,
                firstSignalMilliseconds: result.metrics?.callToFirstAgentDeltaMilliseconds,
                agentMessageCompletedMilliseconds:
                    result.metrics?.callToAgentMessageCompletedMilliseconds,
                turnCompletedMilliseconds: result.metrics?.callToTurnCompletedMilliseconds,
                processExitMilliseconds: nil,
                serverInitializationMilliseconds:
                    result.metrics?.serverInitializationMilliseconds,
                threadStartMilliseconds: result.metrics?.threadStartMilliseconds,
                inputTokens: usage?.inputTokens,
                cachedInputTokens: usage?.cachedInputTokens,
                outputTokens: usage?.outputTokens,
                reasoningOutputTokens: usage?.reasoningOutputTokens,
                detail: detail
            )
        }

        let quality = Self.assessQuality(output: output, fixture: fixture)
        return ComparisonResult(
            fixtureIndex: fixtureIndex,
            fixtureName: fixture.name,
            backend: backend,
            orderPosition: orderPosition,
            output: output,
            wasRewritten: wasRewritten,
            metrics: metrics,
            passedQualityChecks: quality.passed,
            totalQualityChecks: quality.total,
            failedQualityChecks: quality.failures,
            protocolFailures: protocolFailures,
            failureDescription: failureDescription
        )
    }

    private func renderComparisonMarkdown(
        fixtures: [ComparisonFixture],
        results: [ComparisonResult]
    ) -> String {
        var markdown = "# Codex Speech Rewriter — Transport and Instruction Comparison\n\n"
        markdown.append("Run at: \(Date().formatted())\n\n")
        markdown.append("- **Model:** \(CodexCLIModel.defaultValue.cliArgument)\n")
        markdown.append("- **Reasoning:** low\n")
        markdown.append("- **Verbosity:** low\n")
        markdown.append("- **Service tier:** Standard\n")
        markdown.append("- **Delivery:** completion-only; no progressive TTS\n")
        markdown.append("- **Design:** 8 fixtures × 4 backends; every backend appears twice in each order position\n\n")
        markdown.append("`First event / delta` is the first JSON lifecycle event for exec, but the first agent-text delta for App Server; it is not a cross-backend TTFT comparison. `Agent done` and `Turn done` are directly comparable completion milestones.\n\n")

        markdown.append("## Backend summary\n\n")
        markdown.append("| Backend | Calls | Median candidate return | Median harness wall | Median agent done | Median turn done | Median input tokens | Quality checks |\n")
        markdown.append("|---|---:|---:|---:|---:|---:|---:|---:|\n")
        for backend in ComparisonBackend.allCases {
            let backendResults = results.filter { $0.backend == backend }
            let qualityPassed = backendResults.reduce(0) { $0 + $1.passedQualityChecks }
            let qualityTotal = backendResults.reduce(0) { $0 + $1.totalQualityChecks }
            markdown.append(
                "| \(backend.displayName) | \(backendResults.count) | "
                    + "\(Self.formatMilliseconds(Self.median(backendResults.map { $0.metrics.totalMilliseconds }))) | "
                    + "\(Self.formatMilliseconds(Self.median(backendResults.map { $0.metrics.harnessWallMilliseconds }))) | "
                    + "\(Self.formatMilliseconds(Self.median(backendResults.compactMap { $0.metrics.agentMessageCompletedMilliseconds }))) | "
                    + "\(Self.formatMilliseconds(Self.median(backendResults.compactMap { $0.metrics.turnCompletedMilliseconds }))) | "
                    + "\(Self.formatInteger(Self.medianInteger(backendResults.compactMap { $0.metrics.inputTokens }))) | "
                    + "\(qualityPassed)/\(qualityTotal) |\n"
            )
        }

        let appResults = results.filter { $0.backend == .appServerReplacement }
        let coldAppResults = appResults.filter { $0.fixtureIndex.isMultiple(of: 2) }
        let warmAppResults = appResults.filter { !$0.fixtureIndex.isMultiple(of: 2) }
        markdown.append("\n## Attribution deltas\n\n")
        markdown.append("Negative means the later backend returned sooner. A to B uses separate inference calls; the same-invocation terminal-to-exit tails below isolate teardown. C to D is the end-to-end App Server package change. Cold and warm D use different fixture variants, so their medians do not isolate persistence.\n\n")
        markdown.append("| Comparison | Median paired change | Median paired percent |\n")
        markdown.append("|---|---:|---:|\n")
        for (from, to, label) in [
            (ComparisonBackend.execOutputFile, ComparisonBackend.execJSONPrompt, "A to B: JSON terminal vs process exit"),
            (ComparisonBackend.execJSONPrompt, ComparisonBackend.execJSONReplacement, "B to C: replacement instructions"),
            (ComparisonBackend.execJSONReplacement, ComparisonBackend.appServerReplacement, "C to D: lean persistent App Server package"),
        ] {
            markdown.append(
                "| \(label) | \(Self.formatSignedMilliseconds(Self.medianPairedDelta(results, from: from, to: to))) | "
                    + "\(Self.formatSignedPercent(Self.medianPairedPercent(results, from: from, to: to))) |\n"
            )
        }
        markdown.append("\n- Median B terminal-to-exit tail: \(Self.formatMilliseconds(Self.medianTeardownTail(results, backend: .execJSONPrompt)))\n")
        markdown.append("- Median C terminal-to-exit tail: \(Self.formatMilliseconds(Self.medianTeardownTail(results, backend: .execJSONReplacement)))\n")
        markdown.append("- App Server cold candidate median: \(Self.formatMilliseconds(Self.median(coldAppResults.map { $0.metrics.totalMilliseconds })))\n")
        markdown.append("- App Server warm candidate median: \(Self.formatMilliseconds(Self.median(warmAppResults.map { $0.metrics.totalMilliseconds })))\n")

        markdown.append("\n## Per-call measurements\n\n")
        markdown.append("| Fixture | Pos | Backend | Candidate return | Harness wall | First event / delta | Agent done | Turn done | Process exit | Server init | Thread start | Input | Cached | Output | Reasoning | Quality | Notes |\n")
        markdown.append("|---|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---|\n")
        for result in results {
            var notes = [result.metrics.detail]
            if let failure = result.failureDescription { notes.append(failure) }
            if !result.failedQualityChecks.isEmpty {
                notes.append("flags: " + result.failedQualityChecks.joined(separator: "; "))
            }
            if !result.protocolFailures.isEmpty {
                notes.append("protocol: " + result.protocolFailures.joined(separator: "; "))
            }
            markdown.append(
                "| \(Self.escapeTableCell(result.fixtureName)) | \(result.orderPosition) | "
                    + "\(result.backend.displayName) | \(Self.formatMilliseconds(result.metrics.totalMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.harnessWallMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.firstSignalMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.agentMessageCompletedMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.turnCompletedMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.processExitMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.serverInitializationMilliseconds)) | "
                    + "\(Self.formatMilliseconds(result.metrics.threadStartMilliseconds)) | "
                    + "\(Self.formatInteger(result.metrics.inputTokens)) | "
                    + "\(Self.formatInteger(result.metrics.cachedInputTokens)) | "
                    + "\(Self.formatInteger(result.metrics.outputTokens)) | "
                    + "\(Self.formatInteger(result.metrics.reasoningOutputTokens)) | "
                    + "\(result.passedQualityChecks)/\(result.totalQualityChecks) | "
                    + "\(Self.escapeTableCell(notes.joined(separator: "; "))) |\n"
            )
        }

        markdown.append("\n## Inputs and outputs\n\n")
        for (fixtureIndex, fixture) in fixtures.enumerated() {
            markdown.append("### \(fixtureIndex + 1). \(fixture.name)\n\n")
            markdown.append("**Input**\n\n~~~text\n\(fixture.input)\n~~~\n\n")
            for result in results where result.fixtureIndex == fixtureIndex {
                markdown.append("#### \(result.backend.displayName) (position \(result.orderPosition))\n\n")
                markdown.append(
                    "Candidate return \(Self.formatMilliseconds(result.metrics.totalMilliseconds)); "
                        + "harness wall \(Self.formatMilliseconds(result.metrics.harnessWallMilliseconds)); "
                        + "quality \(result.passedQualityChecks)/\(result.totalQualityChecks).\n\n"
                )
                if !result.failedQualityChecks.isEmpty {
                    markdown.append("Quality flags: \(result.failedQualityChecks.joined(separator: "; "))\n\n")
                }
                markdown.append("~~~text\n\(result.output)\n~~~\n\n")
            }
        }
        return markdown
    }

    private static func assessQuality(
        output: String,
        fixture: ComparisonFixture
    ) -> (passed: Int, total: Int, failures: [String]) {
        let normalized = normalizeForQualityCheck(output)
        var failures: [String] = []
        for requirement in fixture.requirements {
            let exactAlternativeMatched = requirement.alternatives.contains { alternative in
                normalized.contains(normalizeForQualityCheck(alternative))
            }
            let groupedTermsMatched = !requirement.termGroups.isEmpty
                && requirement.termGroups.allSatisfy { group in
                    group.contains { term in
                        normalized.contains(normalizeForQualityCheck(term))
                    }
                }
            let matched = exactAlternativeMatched || groupedTermsMatched
            if !matched { failures.append("missing \(requirement.label)") }
        }
        for fragment in fixture.forbiddenFragments {
            if normalized.contains(normalizeForQualityCheck(fragment)) {
                failures.append("still contains \(fragment)")
            }
        }
        let total = fixture.requirements.count + fixture.forbiddenFragments.count
        return (total - failures.count, total, failures)
    }

    private static func normalizeForQualityCheck(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private static func medianInteger(_ values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }

    private static func medianPairedDelta(
        _ results: [ComparisonResult],
        from: ComparisonBackend,
        to: ComparisonBackend
    ) -> Double? {
        median(pairedValues(results, from: from, to: to) { $1 - $0 })
    }

    private static func medianPairedPercent(
        _ results: [ComparisonResult],
        from: ComparisonBackend,
        to: ComparisonBackend
    ) -> Double? {
        median(pairedValues(results, from: from, to: to) { earlier, later in
            guard earlier != 0 else { return 0 }
            return ((later - earlier) / earlier) * 100
        })
    }

    private static func pairedValues(
        _ results: [ComparisonResult],
        from: ComparisonBackend,
        to: ComparisonBackend,
        transform: (Double, Double) -> Double
    ) -> [Double] {
        Dictionary(grouping: results, by: \.fixtureIndex).values.compactMap { fixtureResults in
            guard let earlier = fixtureResults.first(where: { $0.backend == from }),
                  let later = fixtureResults.first(where: { $0.backend == to }) else {
                return nil
            }
            return transform(
                earlier.metrics.totalMilliseconds,
                later.metrics.totalMilliseconds
            )
        }
    }

    private static func medianTeardownTail(
        _ results: [ComparisonResult],
        backend: ComparisonBackend
    ) -> Double? {
        median(results.compactMap { result in
            guard result.backend == backend,
                  let exit = result.metrics.processExitMilliseconds,
                  let turn = result.metrics.turnCompletedMilliseconds else { return nil }
            return max(0, exit - turn)
        })
    }

    private static func formatMilliseconds(_ value: Double?) -> String {
        value.map { String(format: "%.0fms", $0) } ?? "—"
    }

    private static func formatSignedMilliseconds(_ value: Double?) -> String {
        value.map { String(format: "%+.0fms", $0) } ?? "—"
    }

    private static func formatSignedPercent(_ value: Double?) -> String {
        value.map { String(format: "%+.1f%%", $0) } ?? "—"
    }

    private static func formatInteger(_ value: Int?) -> String {
        value.map(String.init) ?? "—"
    }

    private static func escapeTableCell(_ value: String) -> String {
        value.replacingOccurrences(of: "|", with: "\\|")
    }

    private static func milliseconds(from start: UInt64, to end: UInt64) -> Double {
        guard end >= start else { return 0 }
        return Double(end - start) / 1_000_000
    }

    private static var comparisonFixtures: [ComparisonFixture] {
        let genericForbidden = [
            "https://", "http://", "www.", "/Users/", "Sources/", "```", "](",
            "|", "`", "<", ">", ".swift", ".sh", ".csv", ".json",
            "open brace", "close brace", "the response says", "the message says",
            "here is the rewritten",
        ]

        return [
            ComparisonFixture(
                name: "Natural prose A",
                input: """
                I can join the review on Tuesday at 2:30 p.m., but I cannot join on Wednesday. I checked all seven caveats, and the decision is not final. Please keep the current draft private until Priya replies.
                """,
                requirements: [
                    .init(label: "Tuesday at 2:30 p.m.", alternatives: ["Tuesday at 2:30 p.m.", "Tuesday at 2:30 PM"]),
                    .init(label: "cannot join Wednesday", alternatives: ["cannot join on Wednesday", "can't join on Wednesday"]),
                    .init(label: "all seven caveats", alternatives: ["all seven caveats"]),
                    .init(label: "decision not final", alternatives: ["decision is not final"]),
                    .init(label: "keep draft private", alternatives: ["keep the current draft private"]),
                    .init(label: "Priya replies", alternatives: ["Priya replies"]),
                ],
                forbiddenFragments: genericForbidden
            ),
            ComparisonFixture(
                name: "Natural prose B",
                input: """
                I finished the second review at 9:15 a.m., but I have not approved the launch. Four caveats remain, and the estimate is still provisional. Please wait for Mateo's reply before sharing the revised note.
                """,
                requirements: [
                    .init(label: "second review", alternatives: ["second review"]),
                    .init(label: "9:15 a.m.", alternatives: ["9:15 a.m.", "9:15 AM", "nine fifteen a.m.", "nine fifteen AM"]),
                    .init(label: "not approved launch", alternatives: ["have not approved the launch", "haven't approved the launch"]),
                    .init(label: "four caveats remain", alternatives: ["four caveats remain"]),
                    .init(label: "estimate provisional", alternatives: ["estimate is still provisional"]),
                    .init(label: "Mateo reply before sharing", alternatives: ["Mateo's reply before sharing", "Mateo’s reply before sharing"]),
                ],
                forbiddenFragments: genericForbidden
            ),
            ComparisonFixture(
                name: "Regression table and links A",
                input: Self.shortMarkdownInput,
                requirements: [
                    .init(label: "release status", alternatives: ["release status"]),
                    .init(label: "deployment guide", alternatives: ["deployment guide"]),
                    .init(label: "unit tests passed", alternatives: ["unit tests: passed", "unit tests passed", "unit tests, passed", "check: unit tests. result: passed"]),
                    .init(label: "signing pending", alternatives: ["signing: pending", "signing is pending", "signing, pending", "check: signing. result: pending"]),
                    .init(label: "release not complete", alternatives: ["release is not complete", "do not say the release is complete"]),
                ],
                forbiddenFragments: genericForbidden + ["example.com", "releases/v2"]
            ),
            ComparisonFixture(
                name: "Regression table and links B",
                input: """
                # Import readiness

                | Check | State | Owner |
                |---|---|---|
                | Schema | Passed | Noor |
                | Backfill | 18 of 20 complete | Eli |
                | Audit | Blocked | Jo |

                The [runbook](https://docs.example.net/imports/runbook?rev=7) explains the backfill. Raw evidence is at https://status.example.net/jobs/184 and /Users/malo/Work/import/evidence.json. Update `ImportGate.swift`, but do **not** call the import ready: the audit remains blocked.
                """,
                requirements: [
                    .init(label: "schema passed Noor", alternatives: ["schema: passed, owned by Noor", "schema passed Noor", "schema: passed. Owner: Noor"], termGroups: [["schema"], ["passed"], ["Noor"]]),
                    .init(label: "backfill 18 of 20 Eli", alternatives: ["backfill: 18 of 20 complete, owned by Eli", "backfill 18 of 20 complete Eli", "backfill: 18 of 20 complete. Owner: Eli"], termGroups: [["backfill"], ["18 of 20", "eighteen of twenty"], ["Eli"]]),
                    .init(label: "audit blocked Jo", alternatives: ["audit: blocked, owned by Jo", "audit blocked Jo", "audit: blocked. Owner: Jo"], termGroups: [["audit"], ["blocked"], ["Jo"]]),
                    .init(label: "runbook", alternatives: ["runbook"]),
                    .init(label: "raw job 184 evidence", alternatives: ["job 184", "job number 184"]),
                    .init(label: "update Import Gate", alternatives: ["Update Import Gate", "update the Import Gate"]),
                    .init(label: "audit remains blocked", alternatives: ["audit remains blocked"]),
                    .init(label: "not ready", alternatives: ["do not call the import ready", "must not call the import ready", "import is not ready"]),
                ],
                forbiddenFragments: genericForbidden + ["docs.example.net", "status.example.net", "/Work/import/", "ImportGate.swift"]
            ),
            ComparisonFixture(
                name: "Nested structure and code A",
                input: """
                ## Migration order

                1. Stop `primaryWriter`.
                   - Keep fallback region `beta-east` online.
                   - Copy exactly 14 segments.
                2. Run `verify_checksum.sh`.
                3. Resume `primaryWriter` only if `failedSegmentCount <= 2`.

                ```swift
                enum ResumeMode { case safe, forced }
                let MAX_RETRY_COUNT = 3
                var failedSegmentCount: Int = 0
                func retryDelay(attemptCount: Int) -> Double {
                    if attemptCount <= MAX_RETRY_COUNT { return 0.5 }
                    return 8.0
                }
                ```

                Never delete `/srv/archive/migration-14`; the rollback window ends at 6:45 p.m.
                """,
                requirements: [
                    .init(label: "first stop primary writer", alternatives: ["First, stop primary writer"]),
                    .init(label: "fallback beta east", alternatives: ["fallback region beta east"]),
                    .init(label: "14 segments", alternatives: ["14 segments", "fourteen segments"]),
                    .init(label: "second verify checksum", alternatives: ["Second, run verify checksum", "Second, run the verify checksum", "Second, verify checksum"]),
                    .init(label: "third resume condition", alternatives: ["Third, resume primary writer"]),
                    .init(label: "failed count at most 2", alternatives: ["failed segment count is less than or equal to 2", "failed segment count is less than or equal to two", "failed segment count is at most 2", "failed segment count is at most two"]),
                    .init(label: "enum resume mode cases", alternatives: ["enum called Resume Mode", "enum named Resume Mode", "enum Resume Mode"]),
                    .init(label: "safe and forced cases", alternatives: ["cases safe and forced", "safe and forced cases"]),
                    .init(label: "let max retry 3", alternatives: ["let constant called max retry count, set to 3", "constant max retry count is 3", "constant named max retry count, set to 3", "constant named max retry count equal to three", "constant max retry count is equal to three"]),
                    .init(label: "var failed count integer zero", alternatives: ["variable failed segment count, an integer set to 0", "variable named failed segment count, of type Int, initialized to 0", "variable named failed segment count, of type Int, initialized to zero", "var failed segment count, set to 0", "failed segment count starts at 0"]),
                    .init(label: "function retry delay", alternatives: ["function retry delay", "function named retry delay"]),
                    .init(label: "0.5 and 8.0 returns", alternatives: ["0.5", "one half", "zero point five"]),
                    .init(label: "8 return", alternatives: ["8.0", "returns 8", "return 8", "eight point zero"]),
                    .init(label: "never delete archive", alternatives: ["Never delete the migration 14 archive", "Never delete the migration fourteen archive", "Never delete migration 14"]),
                    .init(label: "6:45 p.m.", alternatives: ["6:45 p.m.", "6:45 PM", "six forty-five p.m."]),
                ],
                forbiddenFragments: genericForbidden + ["primaryWriter", "beta-east", "verify_checksum", "failedSegmentCount", "MAX_RETRY_COUNT", "attemptCount", "/srv/"]
            ),
            ComparisonFixture(
                name: "Nested structure and code B",
                input: """
                ## Failover order

                1. Pause `eventConsumer`.
                   - Leave backup zone `gamma-south` active.
                   - Replicate exactly 27 shards.
                2. Run `compare_snapshots.sh`.
                3. Restart `eventConsumer` only when `mismatch_total < 4`.

                ```swift
                enum RecoveryState { case waiting, ready }
                let MAX_ATTEMPT_COUNT = 5
                var mismatch_total: Int = 1
                func backoffSeconds(attemptIndex: Int) -> Double {
                    if attemptIndex < MAX_ATTEMPT_COUNT { return 1.25 }
                    return 12.0
                }
                ```

                Never remove `/srv/snapshots/failover-27`; support coverage ends at 11:20 a.m.
                """,
                requirements: [
                    .init(label: "first pause event consumer", alternatives: ["First, pause event consumer"]),
                    .init(label: "backup gamma south", alternatives: ["backup zone gamma south"]),
                    .init(label: "27 shards", alternatives: ["27 shards", "twenty-seven shards"]),
                    .init(label: "second compare snapshots", alternatives: ["Second, run compare snapshots", "Second, run the compare snapshots", "Second, compare snapshots"]),
                    .init(label: "third restart condition", alternatives: ["Third, restart event consumer"]),
                    .init(label: "mismatch below 4", alternatives: ["mismatch total is less than 4", "mismatch total is less than four", "fewer than 4 mismatches", "fewer than four mismatches"]),
                    .init(label: "enum recovery state", alternatives: ["enum called Recovery State", "enum Recovery State"]),
                    .init(label: "waiting and ready cases", alternatives: ["cases waiting and ready", "waiting and ready cases"]),
                    .init(label: "let max attempts 5", alternatives: ["let constant called max attempt count, set to 5", "constant max attempt count is 5", "constant max attempt count as five", "constant named max attempt count, set to five"]),
                    .init(label: "var mismatch integer one", alternatives: ["variable mismatch total, an integer set to 1", "variable mismatch total, of type Int, as one", "integer variable mismatch total with an initial value of one", "variable named mismatch total, of type Int, set to one", "var mismatch total, set to 1", "mismatch total starts at 1"]),
                    .init(label: "function backoff seconds", alternatives: ["function backoff seconds", "function named backoff seconds"]),
                    .init(label: "1.25 return", alternatives: ["1.25", "one point two five"]),
                    .init(label: "12 return", alternatives: ["12.0", "returns 12", "return 12", "twelve point zero"]),
                    .init(label: "never remove snapshot", alternatives: ["Never remove the failover 27 snapshot", "Never remove the failover twenty-seven snapshot", "Never remove failover 27"]),
                    .init(label: "11:20 a.m.", alternatives: ["11:20 a.m.", "11:20 AM", "eleven twenty a.m."]),
                ],
                forbiddenFragments: genericForbidden + ["eventConsumer", "gamma-south", "compare_snapshots", "mismatch_total", "MAX_ATTEMPT_COUNT", "attemptIndex", "backoffSeconds", "/srv/"]
            ),
            ComparisonFixture(
                name: "Strict compound A",
                input: Self.representativeInput,
                requirements: [
                    .init(label: "Small row", alternatives: ["Small-v2 has a latency of 45 milliseconds and an accuracy of 72 percent"], termGroups: [["Small-v2", "Small v two", "Small version two"], ["45 milliseconds"], ["72 percent"]]),
                    .init(label: "Medium row", alternatives: ["Medium-v2 has a latency of 120 milliseconds and an accuracy of 84 percent"], termGroups: [["Medium-v2", "Medium v two", "Medium version two"], ["120 milliseconds"], ["84 percent"]]),
                    .init(label: "Large row", alternatives: ["Large-v2 has a latency of 310 milliseconds and an accuracy of 91 percent"], termGroups: [["Large-v2", "Large v two", "Large version two"], ["310 milliseconds"], ["91 percent"]]),
                    .init(label: "1024 branch", alternatives: ["returns 1024"]),
                    .init(label: "2048 branch", alternatives: ["returns 2048"]),
                    .init(label: "4096 branch", alternatives: ["returns 4096"]),
                    .init(label: "Medium balanced choice", alternatives: ["Medium model is the sweet spot", "Medium is the sweet spot", "Medium model offers the best balance"]),
                    .init(label: "enum model cases", alternatives: ["cases small, medium, and large", "cases small, medium and large"]),
                    .init(label: "array of strings declaration", alternatives: ["processed transcript message buffer is an array of strings", "processed transcript message buffer, an array of strings", "processed transcript message buffer of type array of strings", "processed transcript message buffer, with type array of strings", "processed transcript message buffer, with the type array of strings"]),
                    .init(label: "max retry constant three", alternatives: ["max retry count is 3", "max retry count, set to 3", "max retry count equal to 3"]),
                    .init(label: "retry condition", alternatives: ["retry count is less than max retry count", "retry count is below max retry count"]),
                    .init(label: "high priority notification", alternatives: ["high priority task notification", "high-priority task notification", "task notification with high priority", "task notification with priority high"]),
                    .init(label: "user id token", alternatives: ["user id token"]),
                    .init(label: "Small real time", alternatives: ["Real-time use cases should prefer Small", "prefer Small for real-time"]),
                    .init(label: "Large batch", alternatives: ["Batch processing can afford Large", "Large for batch processing"]),
                    .init(label: "three deployment steps", alternatives: ["First, update the Model Kind default", "First, update the model kind default", "First, update the ModelKind default"]),
                    .init(label: "regenerate fixtures second", alternatives: ["Second, regenerate the fixtures"]),
                    .init(label: "run tests third", alternatives: ["Third, run Swift test", "Third, run the Swift tests"]),
                    .init(label: "not approved", alternatives: ["rollout is not approved"]),
                    .init(label: "three of twelve", alternatives: ["three of twelve"]),
                    .init(label: "at most two", alternatives: ["at most two"]),
                    .init(label: "do not announce", alternatives: ["Do not announce success yet"]),
                    .init(label: "verbatim Alexander draft", alternatives: ["Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday. Please reply by noon.", "Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday. Please reply by noon"]),
                    .init(label: "verbatim reviewer quote", alternatives: ["Ship the parser, not the cache"]),
                ],
                forbiddenFragments: genericForbidden + ["example.com", "benchmarks/methodology", "processedTranscriptMessageBuffer", "MAX_RETRY_COUNT", "user-id-token"]
            ),
            ComparisonFixture(
                name: "Strict compound B",
                input: """
                # Queue comparison

                | Queue | Delay | Success |
                |---|---:|---:|
                | Amber-r3 | 38ms | 68% |
                | Cobalt-r3 | 105ms | 86% |
                | Violet-r3 | 275ms | 93% |

                Cobalt is the balanced choice. Read the [queue notes](https://example.org/queues/cobalt?tab=delay) and the full protocol at https://example.org/protocol/v3. Raw samples live at /Users/malo/Code/queues/results-v3.csv.

                Update the `QueueMode` enum in `Sources/Services/QueueRouter.swift`:

                ```swift
                enum QueueMode {
                    case amber, cobalt, violet
                    let pendingNotificationBuffer: Array<String>
                    let MAX_BATCH_COUNT = 4
                    var batchSize: Int {
                        switch self {
                        case .amber: return 16
                        case .cobalt: return 32
                        case .violet: return 64
                        }
                    }
                }
                ```

                If `queuedItemCount > MAX_BATCH_COUNT`, send one `<queue-warning severity="critical">` containing an `Array<String>` and identifier `release-run-token`.

                1. Change the default in `QueueConfig.swift`.
                2. Run `./script/build-queue-fixtures.sh`.
                3. Verify all nine checks.

                The launch is **not approved**: two of nine checks failed, and the batch limit is _at most three_. Do not publish the result.

                Draft:

                > Hi Samira — Thursday at 4:10 p.m. works, but Friday does not.
                > Please confirm before 10 a.m.

                The operator said exactly: "Drain the queue, not the archive."
                """,
                requirements: [
                    .init(label: "Amber row", alternatives: ["Amber-r3 has a delay of 38 milliseconds and a success rate of 68 percent"], termGroups: [["Amber-r3", "Amber r3", "Amber r three", "Amber version three"], ["38 milliseconds", "thirty-eight milliseconds"], ["68 percent", "sixty-eight percent"]]),
                    .init(label: "Cobalt row", alternatives: ["Cobalt-r3 has a delay of 105 milliseconds and a success rate of 86 percent"], termGroups: [["Cobalt-r3", "Cobalt r3", "Cobalt r three", "Cobalt version three"], ["105 milliseconds", "one hundred five milliseconds"], ["86 percent", "eighty-six percent"]]),
                    .init(label: "Violet row", alternatives: ["Violet-r3 has a delay of 275 milliseconds and a success rate of 93 percent"], termGroups: [["Violet-r3", "Violet r3", "Violet r three", "Violet version three"], ["275 milliseconds", "two hundred seventy-five milliseconds"], ["93 percent", "ninety-three percent"]]),
                    .init(label: "16 branch", alternatives: ["returns 16", "return 16", "returns sixteen", "return sixteen"]),
                    .init(label: "32 branch", alternatives: ["returns 32", "return 32", "returns thirty-two", "return thirty-two"]),
                    .init(label: "64 branch", alternatives: ["returns 64", "return 64", "returns sixty-four", "return sixty-four"]),
                    .init(label: "Cobalt balanced choice", alternatives: ["Cobalt is the balanced choice", "Cobalt offers the best balance"]),
                    .init(label: "enum queue cases", alternatives: ["cases amber, cobalt, and violet", "cases amber, cobalt and violet"]),
                    .init(label: "pending buffer array", alternatives: ["pending notification buffer is an array of strings", "pending notification buffer, an array of strings", "pending notification buffer of type array of strings", "pending notification buffer, of type array of strings", "pending notification buffer constant of type array of strings"]),
                    .init(label: "max batch constant four", alternatives: ["max batch count is 4", "max batch count, set to 4", "max batch count equal to 4", "max batch count equal to four", "max batch count, with the value four"]),
                    .init(label: "queue condition", alternatives: ["queued item count is greater than max batch count", "queued item count exceeds max batch count"]),
                    .init(label: "critical queue warning", alternatives: ["critical queue warning", "queue warning with critical severity", "queue warning with severity critical"]),
                    .init(label: "release run token", alternatives: ["release run token"]),
                    .init(label: "first Queue Config", alternatives: ["First, change the default in Queue Config", "First, change the default in the QueueConfig", "First, change the default in the Queue Config", "First, update the Queue Config default"]),
                    .init(label: "second build fixtures", alternatives: ["Second, run build queue fixtures", "Second, run the build queue fixtures", "Second, build the queue fixtures"]),
                    .init(label: "third nine checks", alternatives: ["Third, verify all nine checks"]),
                    .init(label: "not approved", alternatives: ["launch is not approved"]),
                    .init(label: "two of nine", alternatives: ["two of nine"]),
                    .init(label: "at most three", alternatives: ["at most three"]),
                    .init(label: "do not publish", alternatives: ["Do not publish the result"]),
                    .init(label: "verbatim Samira draft", alternatives: ["Hi Samira — Thursday at 4:10 p.m. works, but Friday does not. Please confirm before 10 a.m."]),
                    .init(label: "verbatim operator quote", alternatives: ["Drain the queue, not the archive"]),
                ],
                forbiddenFragments: genericForbidden + ["example.org", "pendingNotificationBuffer", "MAX_BATCH_COUNT", "queuedItemCount", "release-run-token"]
            ),
        ]
    }

    // Same strict representative input as ClaudeCLISpeechEvalTests so
    // the two markdowns are directly comparable.
    private static let representativeInput = """
    # Benchmark comparison

    Here's what I found when I ran the tests on different models:

    | Model      | Latency | Accuracy |
    |------------|---------|----------|
    | Small-v2   | 45ms    | 72%      |
    | Medium-v2  | 120ms   | 84%      |
    | Large-v2   | 310ms   | 91%      |

    The Medium model is the sweet spot for most workloads. The \
    [latency notes](https://example.com/benchmarks/latency?model=medium#results) \
    explain why. Full benchmark methodology is documented at \
    https://example.com/benchmarks/methodology and the raw data lives in \
    /Users/malo/Code/project/data/benchmarks.csv.

    To switch between models, update the `ModelKind` enum in \
    `Sources/Services/ModelSelector.swift`:

    ```swift
    enum ModelKind {
        case small, medium, large
        let processedTranscriptMessageBuffer: Array<String>
        let MAX_RETRY_COUNT = 3
        var maxTokens: Int {
            switch self {
            case .small: return 1024
            case .medium: return 2048
            case .large: return 4096
            }
        }
    }
    ```

    If `retryCount < MAX_RETRY_COUNT`, enqueue one \
    `<task-notification priority="high">` carrying an `Array<String>` and the \
    external identifier `user-id-token`.

    A few things to consider when picking:

    - Real-time use cases should prefer Small-v2 despite the accuracy drop.
    - Batch processing can afford Large-v2; throughput is not the bottleneck.
    - If you need intermediate quality, Medium-v2 is the right default.

    Steps to deploy the change:

    1. Update the `ModelKind` default in `AppConfig.swift`.
    2. Regenerate the fixtures with `./script/regenerate-fixtures.sh`.
    3. Run `swift test` and verify all suites pass.

    The rollout is **not approved**: three of twelve checks failed, and the \
    retry budget is _at most two_. Do not announce success yet.

    Proposed message:

    > Hi Alexander — I can meet Tuesday at 2:30 p.m., but not Wednesday.
    > Please reply by noon.

    The reviewer said exactly: "Ship the parser, not the cache."

    Let me know which you want to go with.
    """

    private static let shortMarkdownInput = """
    ## Release status

    The [deployment guide](https://example.com/releases/v2?source=chat) has the details.

    | Check | Result |
    |---|---|
    | Unit tests | Passed |
    | Signing | Pending |

    Do not say the release is complete: signing is still pending.
    """

    // MARK: - IO helpers

    private func resolveOutputURL(name: String) throws -> URL {
        let fileManager = FileManager.default
        let repoRoot = URL(fileURLWithPath: fileManager.currentDirectoryPath)
        let outputDir = repoRoot.appendingPathComponent("eval-output", isDirectory: true)
        try fileManager.createDirectory(at: outputDir, withIntermediateDirectories: true)

        let timestamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        return outputDir.appendingPathComponent("\(name)-\(timestamp).md", isDirectory: false)
    }

    private func formatDuration(_ duration: Duration) -> String {
        return String(format: "%.0f ms", Self.durationMs(duration))
    }

    private static func durationMs(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    private func describe(_ result: CodexAppServerSpeechProcessor.EvaluationResult) -> String {
        guard let metrics = result.metrics else {
            return "PASSTHROUGH failure=\(result.failureDescription ?? "unknown")"
        }
        let usage: String
        if let tokens = metrics.tokenUsage {
            usage = "tokens input=\(tokens.inputTokens) cached=\(tokens.cachedInputTokens) "
                + "output=\(tokens.outputTokens) reasoning=\(tokens.reasoningOutputTokens)"
        } else {
            usage = "tokens unavailable"
        }
        return String(
            format: "total=%.0fms cold=%@ init=%@ms thread=%.0fms turn-ack=%.0fms first-delta=%@ms agent-done=%@ms turn-done=%.0fms %@ unexpected=%@",
            metrics.totalMilliseconds,
            metrics.serverWasCold ? "yes" : "no",
            metrics.serverInitializationMilliseconds.map { String(format: "%.0f", $0) } ?? "—",
            metrics.threadStartMilliseconds,
            metrics.turnStartResponseMilliseconds,
            metrics.callToFirstAgentDeltaMilliseconds.map { String(format: "%.0f", $0) } ?? "—",
            metrics.callToAgentMessageCompletedMilliseconds.map { String(format: "%.0f", $0) } ?? "—",
            metrics.callToTurnCompletedMilliseconds,
            usage,
            metrics.unexpectedNotificationMethods.joined(separator: ",")
        )
    }
}
