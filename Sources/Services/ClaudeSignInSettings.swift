import Foundation

// The part of the user's Claude Code settings that a rewrite can't do without:
// how to sign in, and how to reach the service.
//
// The rest must stay out. Claude Code looks at every folder in
// `permissions.additionalDirectories` when it starts, and macOS puts that down
// to this app: with one in Documents, people were asked to let Agents Aloud into
// their Documents folder. There is no option to skip only those, so rewrites
// start with no settings (`--setting-sources ""`) and get these back.
struct ClaudeSignInSettings {
    private static let keys = [
        "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh", "customHeadersHelper",
        "inferenceIdpOidc", "forceLoginMethod", "forceLoginGatewayUrl", "forceLoginOrgUUID", "modelOverrides",
    ]

    // For `--settings`. nil when there is nothing to pass on.
    let json: String?
    // Proxies, certificates, providers and sometimes keys. They go into the
    // environment because arguments can be seen by everyone on the computer.
    let environment: [String: String]

    init(contentsOf url: URL) {
        let settings = (try? Data(contentsOf: url))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let kept = settings.filter { Self.keys.contains($0.key) }
        json = kept.isEmpty ? nil : (try? JSONSerialization.data(withJSONObject: kept, options: .sortedKeys))
            .map { String(decoding: $0, as: UTF8.self) }
        // The CLI, often a script, still has to find its interpreter.
        environment = (settings["env"] as? [String: Any] ?? [:])
            .compactMapValues { $0 as? String }
            .filter { $0.key != "PATH" }
    }

    static var userFile: URL {
        let folder = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]?.trimmedNonEmpty
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude", isDirectory: true)
        return folder.appendingPathComponent("settings.json")
    }
}
