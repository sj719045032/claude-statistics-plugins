import ClaudeStatisticsKit
import Foundation

/// Normalizes Antigravity camelCase lifecycle hook payloads (`hooks.json`)
/// into Claude Statistics `HookActionEnvelope` messages for AttentionBridge.
final class AntigravityHookNormalizer {
    static let shared = AntigravityHookNormalizer()

    private init() {}

    func normalize(
        payload: [String: Any],
        helper: any HookHelperContext
    ) -> HookActionEnvelope? {
        guard let event = stringValue(payload["hookEventName"])
            ?? stringValue(payload["hook_event_name"]) else {
            return nil
        }
        let relayedEvents: Set<String> = [
            "SessionStart",
            "PreInvocation",
            "PostInvocation",
            "PreToolUse",
            "PostToolUse",
            "Stop",
        ]
        guard relayedEvents.contains(event) else { return nil }

        let terminalName = helper.canonicalTerminalName(
            ProcessInfo.processInfo.environment["TERM_PROGRAM"]
                ?? ProcessInfo.processInfo.environment["TERM"]
        )
        let cwd = resolvedCWD(payload: payload, helper: helper)
        let terminalContext = helper.detectTerminalContext(
            event: event,
            terminalName: terminalName,
            cwd: cwd,
            ghosttyFrontmostEvents: ["SessionStart", "PreInvocation", "PreToolUse"]
        )

        let wireEvent: String
        let status: String
        switch event {
        case "SessionStart":
            wireEvent = "SessionStart"
            status = "waiting_for_input"
        case "PreInvocation":
            wireEvent = "UserPromptSubmit"
            status = "processing"
        case "PreToolUse":
            wireEvent = "PreToolUse"
            status = "running_tool"
        case "PostToolUse":
            wireEvent = "PostToolUse"
            status = "processing"
        case "PostInvocation":
            wireEvent = "PostInvocation"
            status = "processing"
        case "Stop":
            let reason = stringValue(payload["terminationReason"])
            wireEvent = reason == "ERROR" ? "StopFailure" : "Stop"
            status = reason == "ERROR" ? "failed" : "waiting_for_input"
        default:
            wireEvent = event
            status = "processing"
        }

        var message = helper.baseMessage(
            providerId: "antigravity",
            event: wireEvent,
            status: status,
            notificationType: nil,
            payload: payload,
            cwd: cwd,
            terminalName: terminalName,
            terminalContext: terminalContext
        )

        // Antigravity payloads use camelCase `conversationId` / `transcriptPath`.
        if message["session_id"] == nil {
            set(&message, "session_id", stringValue(payload["conversationId"]))
        }
        if message["transcript_path"] == nil {
            set(&message, "transcript_path", stringValue(payload["transcriptPath"]))
        }

        if let toolCall = payload["toolCall"] as? [String: Any] {
            let toolName = canonicalToolName(stringValue(toolCall["name"]))
            let toolInput = toolCall["args"] as? [String: Any]
            let toolUseId = stringValue(toolCall["id"])
            set(&message, "tool_name", toolName)
            set(&message, "tool_input", toolInput)
            set(&message, "tool_use_id", toolUseId)
        }

        switch event {
        case "PreInvocation":
            if let rawInput = stringValue(payload["lastUserInput"]) {
                let prompt = AntigravityTranscriptParser.extractUserRequestTag(from: rawInput)
                set(&message, "prompt_text", prompt.isEmpty ? rawInput : prompt)
            }

        case "PostToolUse":
            if let errorText = stringValue(payload["error"]) {
                set(&message, "tool_response", String(errorText.prefix(1200)))
            }
            if let extracted = lastAssistantFromTranscript(payload: payload) {
                set(&message, "commentary_text", extracted.text)
                set(&message, "commentary_timestamp", extracted.timestamp)
            }

        case "PostInvocation", "Stop":
            if let extracted = lastAssistantFromTranscript(payload: payload) {
                set(&message, "commentary_text", extracted.text)
                set(&message, "commentary_timestamp", extracted.timestamp)
            } else if let errorText = stringValue(payload["error"]) {
                set(&message, "commentary_text", errorText)
            }

        default:
            break
        }

        return HookActionEnvelope(message: message)
    }

    private func resolvedCWD(payload: [String: Any], helper: any HookHelperContext) -> String? {
        if let cwd = stringValue(payload["cwd"]) {
            return cwd
        }
        if let workspaces = payload["workspacePaths"] as? [String],
           let first = workspaces.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return first
        }
        return helper.resolvedHookCWD(payload: payload)
    }

    private func canonicalToolName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        guard !normalized.isEmpty else { return nil }
        return AntigravityToolNames.canonical(normalized) ?? normalized
    }

    /// Tail-scans the last 64 KB of Antigravity's `transcript.jsonl` to extract
    /// the most recent `PLANNER_RESPONSE` assistant text without loading the whole file.
    private func lastAssistantFromTranscript(payload: [String: Any]) -> (text: String, timestamp: String?)? {
        guard let rawPath = stringValue(payload["transcriptPath"]) ?? stringValue(payload["transcript_path"]),
              !rawPath.isEmpty else {
            return nil
        }
        let path = (rawPath as NSString).expandingTildeInPath
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard fileSize > 0 else { return nil }
        let tailWindow: UInt64 = 65_536
        let startOffset = fileSize > tailWindow ? fileSize - tailWindow : 0
        try? handle.seek(toOffset: startOffset)
        guard let tailData = try? handle.readToEnd(), !tailData.isEmpty else { return nil }

        let lines = tailData.split(separator: 0x0A, omittingEmptySubsequences: true)
        for line in lines.reversed() {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  (json["type"] as? String) == "PLANNER_RESPONSE",
                  let content = json["content"] as? String else {
                continue
            }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            return (trimmed, json["created_at"] as? String)
        }
        return nil
    }
}
