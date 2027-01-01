import Foundation
import Darwin
@testable import AgentsAloud

// Derives a one-model catalog from the exact Codex binary that will serve the
// request. Preserving the installed entry avoids freezing model capabilities
// in this app; the two mutations only remove model-metadata overrides that
// otherwise force code mode and the apply_patch schema back on.
enum CodexLeanModelCatalog {
    enum CatalogFailure: Error, CustomStringConvertible {
        case io(String)
        case timedOut
        case cancelled
        case commandFailed(Int32, String)
        case malformed(String)

        var description: String {
            switch self {
            case let .io(message): message
            case .timedOut: "codex debug models --bundled timed out"
            case .cancelled: "model catalog extraction was cancelled"
            case let .commandFailed(status, stderr):
                "codex debug models --bundled exited \(status): \(stderr)"
            case let .malformed(message): "invalid bundled model catalog: \(message)"
            }
        }
    }

    static func write(
        binaryURL: URL,
        model: String,
        directoryURL: URL,
        environment: [String: String]
    ) throws -> URL {
        let fileManager = FileManager.default
        let stdoutURL = directoryURL.appendingPathComponent("bundled-models.stdout")
        let stderrURL = directoryURL.appendingPathComponent("bundled-models.stderr")
        guard fileManager.createFile(atPath: stdoutURL.path, contents: nil),
              fileManager.createFile(atPath: stderrURL.path, contents: nil) else {
            throw CatalogFailure.io("could not create model-catalog capture files")
        }
        defer {
            try? fileManager.removeItem(at: stdoutURL)
            try? fileManager.removeItem(at: stderrURL)
        }

        let stdoutHandle: FileHandle
        let stderrHandle: FileHandle
        do {
            stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
            stderrHandle = try FileHandle(forWritingTo: stderrURL)
        } catch {
            throw CatalogFailure.io("could not open model-catalog capture files: \(error.localizedDescription)")
        }

        let process = Process()
        process.executableURL = binaryURL
        process.arguments = ["debug", "models", "--bundled"]
        process.currentDirectoryURL = directoryURL
        process.environment = environment
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle

        do {
            try process.run()
        } catch {
            try? stdoutHandle.close()
            try? stderrHandle.close()
            throw CatalogFailure.io("could not launch bundled model lookup: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(10)
        while process.isRunning {
            if Task.isCancelled {
                terminateThenKillIfNeeded(process)
                process.waitUntilExit()
                try? stdoutHandle.close()
                try? stderrHandle.close()
                throw CatalogFailure.cancelled
            }
            if Date() >= deadline {
                terminateThenKillIfNeeded(process)
                process.waitUntilExit()
                try? stdoutHandle.close()
                try? stderrHandle.close()
                throw CatalogFailure.timedOut
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        process.waitUntilExit()
        try? stdoutHandle.close()
        try? stderrHandle.close()

        let stderr = (try? String(contentsOf: stderrURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            throw CatalogFailure.commandFailed(process.terminationStatus, stderr)
        }

        let rootObject: [String: Any]
        do {
            let data = try Data(contentsOf: stdoutURL)
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CatalogFailure.malformed("root was not an object")
            }
            rootObject = root
        } catch let failure as CatalogFailure {
            throw failure
        } catch {
            throw CatalogFailure.malformed(error.localizedDescription)
        }

        guard let models = rootObject["models"] as? [[String: Any]] else {
            throw CatalogFailure.malformed("root.models was not an array")
        }
        let matchingModels = models.filter { $0["slug"] as? String == model }
        guard matchingModels.count == 1 else {
            throw CatalogFailure.malformed(
                "expected exactly one \(model) entry, found \(matchingModels.count)"
            )
        }

        var entry = matchingModels[0]
        guard let baseInstructions = entry["base_instructions"] as? String,
              !baseInstructions.isEmpty,
              entry["model_messages"] is [String: Any] else {
            throw CatalogFailure.malformed("selected entry omitted instruction metadata")
        }
        entry["tool_mode"] = "direct"
        entry["apply_patch_tool_type"] = NSNull()
        guard entry["slug"] as? String == model,
              entry["tool_mode"] as? String == "direct",
              entry["apply_patch_tool_type"] is NSNull else {
            throw CatalogFailure.malformed("lean catalog mutation did not apply")
        }

        let catalogURL = directoryURL.appendingPathComponent("lean-model-catalog.json")
        do {
            let data = try JSONSerialization.data(withJSONObject: ["models": [entry]])
            try data.write(to: catalogURL, options: .atomic)
            try fileManager.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: catalogURL.path
            )
        } catch {
            throw CatalogFailure.io("could not write lean model catalog: \(error.localizedDescription)")
        }
        return catalogURL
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
}
