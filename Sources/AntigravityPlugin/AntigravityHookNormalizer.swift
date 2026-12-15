import ClaudeStatisticsKit
import Darwin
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

        // Suppress delegated subagents from spawning standalone Notch cards or
        // firing spurious completion notifications. Subagent transcripts are
        // still scanned and aggregated under their parent session in Sessions/Stats.
        if isSubagentPayload(payload) {
            return nil
        }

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

        // Antigravity invokes hooks through an ephemeral shell wrapper (`sh -c`).
        // `HookCLI` records `getppid()` which exits immediately, causing the host's
        // 10s liveness check to evict active Antigravity cards. Walk past wrapper
        // shells to the long-lived Antigravity / language_server / agy ancestor.
        if let hostPID = Self.resolveLongLivedHostPID() {
            message["pid"] = Int(hostPID)
        }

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

    private func isSubagentPayload(_ payload: [String: Any]) -> Bool {
        if let parent = stringValue(payload["parentConversationId"])
            ?? stringValue(payload["parent_conversation_id"]),
           !parent.isEmpty {
            return true
        }
        let conversationId = stringValue(payload["conversationId"])
            ?? stringValue(payload["session_id"])
            ?? (stringValue(payload["transcriptPath"]) ?? stringValue(payload["transcript_path"]))
                .flatMap(AntigravitySessionScanner.sessionId(fromTranscriptPath:))
        if let root = stringValue(payload["rootConversationId"])
            ?? stringValue(payload["root_conversation_id"]),
           let conversationId,
           !root.isEmpty,
           root != conversationId {
            return true
        }
        if let depth = intValue(payload["nestingDepth"]) ?? intValue(payload["nesting_depth"]),
           depth > 0 {
            return true
        }
        if let flag = payload["isSubagent"] as? Bool, flag {
            return true
        }
        if let flag = payload["is_subagent"] as? Bool, flag {
            return true
        }
        if let conversationId {
            let transcriptPath = stringValue(payload["transcriptPath"]) ?? stringValue(payload["transcript_path"])
            if AntigravitySessionScanner.isSubagentConversation(id: conversationId, transcriptPath: transcriptPath) {
                return true
            }
        }
        return false
    }

    private func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private func resolvedCWD(payload: [String: Any], helper: any HookHelperContext) -> String? {
        if let workspaces = payload["workspacePaths"] as? [String],
           let first = workspaces.first(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
            return first
        }
        if let cwd = stringValue(payload["cwd"]) {
            return Self.isInternalAntigravityConfigPath(cwd) ? "Antigravity" : cwd
        }
        if let fallback = helper.resolvedHookCWD(payload: payload) {
            return Self.isInternalAntigravityConfigPath(fallback) ? "Antigravity" : fallback
        }
        return nil
    }

    private static let ephemeralWrapperNames: Set<String> = [
        "sh", "bash", "zsh", "dash", "fish", "csh", "tcsh", "ksh", "env", "osascript",
    ]

    /// Walks ancestor PIDs from `startingAt` (default `getppid()`) past ephemeral
    /// shell wrappers so Notch liveness checks track the long-lived Antigravity
    /// / `language_server` / `agy` host process instead of a short-lived `sh -c`.
    static func resolveLongLivedHostPID(startingAt startPID: pid_t = getppid()) -> pid_t? {
        var current = startPID
        for _ in 0..<8 {
            guard current > 1 else { return nil }
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.stride)
            guard proc_pidinfo(current, 13 /* PROC_PIDT_SHORTBSDINFO */, 0, &info, size) > 0 else {
                return current > 1 ? current : nil
            }
            let comm = withUnsafeBytes(of: info.pbsi_comm) { raw -> String in
                let bytes = raw.prefix { $0 != 0 }
                return String(decoding: bytes, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            }
            if !ephemeralWrapperNames.contains(comm) {
                return current
            }
            let next = pid_t(info.pbsi_ppid)
            if next == current || next <= 1 {
                return nil
            }
            current = next
        }
        return nil
    }

    private static func isInternalAntigravityConfigPath(_ path: String) -> Bool {
        let normalized = (path as NSString).expandingTildeInPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return normalized.hasSuffix(".gemini/config")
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
