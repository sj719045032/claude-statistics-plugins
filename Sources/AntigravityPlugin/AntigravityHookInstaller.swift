import ClaudeStatisticsKit
import Foundation

/// Installs / removes Claude Statistics lifecycle hooks in Antigravity's global
/// `~/.gemini/config/hooks.json`.
///
/// Antigravity reads `~/.gemini/config/hooks.json` across Desktop (2.0), IDE,
/// and `agy` CLI. Each top-level key is a named hook block, so managing a
/// dedicated `"claude-statistics"` key leaves all other user hooks untouched.
///
/// We only subscribe to non-gating observation events (`SessionStart`,
/// `PreInvocation`, `PostInvocation`, `PostToolUse`, `Stop`) so we never alter
/// Antigravity's tool execution / sandbox approval policy. Every command ends
/// with `; printf '{}\n'` so Antigravity always receives a valid JSON stdout
/// response even if Claude Statistics is temporarily closed or restarting.
struct AntigravityHookInstaller: HookInstalling {
    let providerId: String = "antigravity"

    static let hookEntryName = "claude-statistics"

    private let hooksConfigPath: String
    private let baseCommandOverride: String?

    private static let flatEvents = [
        "SessionStart",
        "PreInvocation",
        "PostInvocation",
        "Stop",
    ]
    private static let groupedEvents = [
        "PostToolUse",
    ]

    init(
        hooksConfigPath: String = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/config/hooks.json"),
        baseCommandOverride: String? = nil
    ) {
        self.hooksConfigPath = hooksConfigPath
        self.baseCommandOverride = baseCommandOverride
    }

    private var hookCommand: String {
        let base = baseCommandOverride ?? HookInstallerUtils.currentHookCommand(providerId: providerId)
        return "\(base); printf '{}\\n'"
    }

    var isInstalled: Bool {
        guard let root = try? readHooksJSON(),
              let entry = root[Self.hookEntryName] as? [String: Any] else {
            return false
        }
        if let enabled = entry["enabled"] as? Bool, !enabled {
            return false
        }
        let expected = hookCommand

        for event in Self.flatEvents {
            guard let handlers = entry[event] as? [[String: Any]],
                  handlers.contains(where: { ($0["command"] as? String) == expected }) else {
                return false
            }
        }
        for event in Self.groupedEvents {
            guard let groups = entry[event] as? [[String: Any]],
                  groups.contains(where: { group in
                      guard let inner = group["hooks"] as? [[String: Any]] else { return false }
                      return inner.contains(where: { ($0["command"] as? String) == expected })
                  }) else {
                return false
            }
        }
        return true
    }

    func install() async throws -> HookInstallResult {
        let snapshot = FileSnapshot.capture(at: hooksConfigPath)
        do {
            var root = try readHooksJSON() ?? [:]
            let handler: [String: Any] = [
                "type": "command",
                "command": hookCommand,
                "timeout": 5,
            ]
            var entry: [String: Any] = [
                "enabled": true,
            ]
            for event in Self.flatEvents {
                entry[event] = [handler]
            }
            for event in Self.groupedEvents {
                entry[event] = [[
                    "matcher": "*",
                    "hooks": [handler],
                ]]
            }
            root[Self.hookEntryName] = entry
            try writeHooksJSON(root)
        } catch {
            try? snapshot.restore()
            throw error
        }
        return .success
    }

    func uninstall() async throws -> HookInstallResult {
        guard FileManager.default.fileExists(atPath: hooksConfigPath) else {
            return .success
        }
        let snapshot = FileSnapshot.capture(at: hooksConfigPath)
        do {
            guard var root = try readHooksJSON() else {
                return .success
            }
            root.removeValue(forKey: Self.hookEntryName)
            try writeHooksJSON(root)
        } catch {
            try? snapshot.restore()
            throw error
        }
        return .success
    }

    private func readHooksJSON() throws -> [String: Any]? {
        guard FileManager.default.fileExists(atPath: hooksConfigPath) else {
            return nil
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: hooksConfigPath))
        guard !data.isEmpty else { return [:] }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw HookError.jsonParseError
        }
        return root
    }

    private func writeHooksJSON(_ root: [String: Any]) throws {
        let fm = FileManager.default
        let directory = (hooksConfigPath as NSString).deletingLastPathComponent
        try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        try data.write(to: URL(fileURLWithPath: hooksConfigPath), options: .atomic)
    }
}
