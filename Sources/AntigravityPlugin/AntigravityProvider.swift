import AppKit
import ClaudeStatisticsKit
import Foundation

final class AntigravityProvider: PagedTranscriptProvider, SessionDataProvider, CheckpointedSessionDataProvider, UsageProvider, AccountProvider, HookProvider, SessionLauncher, @unchecked Sendable {
    static let shared = AntigravityProvider()

    var providerId: String { "antigravity" }
    let displayName = "Antigravity"
    let capabilities = ProviderCapabilities(
        supportsCost: true,
        supportsUsage: true,
        supportsProfile: false,
        supportsStatusLine: false,
        supportsExactPricing: false,
        supportsResume: true,
        supportsNewSession: true
    )
    let usageSource: (any ProviderUsageSource)? = AntigravityUsageService.shared
    let configDirectory = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/antigravity")
    let builtinPricingModels = AntigravityPricingCatalog.builtinModels
    let usagePresentation = ProviderUsagePresentation(
        displayMode: .quotaBuckets,
        shortWindow: nil,
        longWindow: nil,
        localTrendWindows: [
            ProviderUsageTrendPresentation(
                id: "antigravity-5h",
                titleLocalizationKey: "usage.5hour",
                tabLabel: "5h",
                durationValue: -5,
                durationComponent: .hour,
                granularity: .fiveMinute,
                anchor: .now,
                modelFamily: nil
            ),
            ProviderUsageTrendPresentation(
                id: "antigravity-7d",
                titleLocalizationKey: "usage.7day",
                tabLabel: "7d",
                durationValue: -7,
                durationComponent: .day,
                granularity: .hour,
                anchor: .now,
                modelFamily: nil
            ),
        ],
        preferredWindow: .short,
        menuBarMetric: .preferredWindow
    )
    var credentialStatus: Bool? { AntigravityUsageService.shared.isCLIAvailable }
    var statusLineInstaller: (any StatusLineInstalling)? { nil }
    var notchHookInstaller: (any HookInstalling)? { AntigravityHookInstaller() }
    var supportedNotchEvents: Set<NotchEventKind> { [.taskDone] }
    var pricingFetcher: (any ProviderPricingFetching)? { nil }
    var pricingSourceLocalizationKey: String? { nil }
    var pricingSourceURL: URL? { URL(string: "https://ai.google.dev/gemini-api/docs/pricing") }
    var pricingUpdatedLocalizationKey: String? { nil }
    var credentialHintLocalizationKey: String? { nil }

    var isInstalled: Bool {
        let fm = FileManager.default
        if AntigravitySessionScanner.defaultRoots.contains(where: { fm.fileExists(atPath: $0) }) {
            return true
        }
        if AntigravityUsageService.shared.isCLIAvailable {
            return true
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity") != nil
    }

    func menuBarStripSegments(from usage: UsageData?) -> [MenuBarStripSegment] {
        guard let usage else { return [] }
        var segments: [MenuBarStripSegment] = []
        if let short = usage.fiveHour {
            let used = max(0, min(100, short.utilization))
            segments.append(MenuBarStripSegment(
                prefix: "5h",
                value: "\(Int(used.rounded()))%",
                usedPercent: used
            ))
        }
        if let long = usage.sevenDay {
            let used = max(0, min(100, long.utilization))
            segments.append(MenuBarStripSegment(
                prefix: "7d",
                value: "\(Int(used.rounded()))%",
                usedPercent: used
            ))
        }
        if let thirdPartyPeak = usage.providerBuckets?
            .filter({ $0.id.lowercased().hasPrefix("3p-") })
            .map({ max(0, min(100, 100 - $0.remainingPercentage)) })
            .max(),
           thirdPartyPeak > 0 {
            segments.append(MenuBarStripSegment(
                prefix: "3P",
                value: "\(Int(thirdPartyPeak.rounded()))%",
                usedPercent: thirdPartyPeak
            ))
        }
        return segments
    }

    private init() {}

    func fetchProfile() async -> UserProfile? { nil }

    func resolvedProjectPath(for session: Session) -> String {
        if let cwd = session.cwd, !cwd.isEmpty { return cwd }
        if !session.projectPath.isEmpty { return session.projectPath }
        return "Antigravity"
    }

    func scanSessions() -> [Session] {
        AntigravitySessionScanner.shared.scanSessions()
    }

    func makeWatcher(onChange: @escaping (Set<String>) -> Void) -> (any SessionWatcher)? {
        let geminiRoot = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini")
        guard FileManager.default.fileExists(atPath: geminiRoot) else { return nil }
        return FSEventsWatcher(
            path: geminiRoot,
            debounceSeconds: 2.0,
            fileFilter: { AntigravitySessionScanner.isWatchedPath($0) },
            onChange: onChange
        )
    }

    func changedSessionIds(for changedPaths: Set<String>) -> Set<String> {
        var ids: Set<String> = []
        for path in changedPaths {
            if let sid = AntigravitySessionScanner.sessionId(fromTranscriptPath: path) {
                ids.insert(sid)
            }
        }
        return ids
    }

    func shouldRescanSessions(for changedPaths: Set<String>) -> Bool {
        AntigravitySessionScanner.shared.shouldRescan(for: changedPaths)
    }

    func parseQuickStats(at path: String) -> SessionQuickStats {
        AntigravityTranscriptParser.shared.parseSessionQuick(at: path)
    }

    func parseSession(at path: String) -> SessionStats {
        AntigravityTranscriptParser.shared.parseSession(at: path)
    }

    var checkpointParserRevision: String { AntigravityTranscriptParser.checkpointRevision }

    func parseSessionUpdate(at path: String, checkpoint: SessionParseCheckpoint?) throws -> CheckpointedSessionUpdate? {
        try AntigravityTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: checkpoint)
    }

    func parseMessages(at path: String) -> [TranscriptDisplayMessage] {
        AntigravityTranscriptParser.shared.parseMessages(at: path)
    }

    func loadTranscriptOutline(at path: String) throws -> TranscriptOutline {
        try AntigravityTranscriptParser.shared.loadTranscriptOutline(at: path)
    }

    func loadTranscriptPage(at path: String, entries: [TranscriptOutlineEntry]) throws -> [TranscriptDisplayMessage] {
        try AntigravityTranscriptParser.shared.loadTranscriptPage(at: path, entries: entries)
    }

    func parseSearchIndexMessages(at path: String) -> [SearchIndexMessage] {
        AntigravityTranscriptParser.shared.parseSearchIndexMessages(at: path)
    }

    func parseTrendData(from filePath: String, granularity: TrendGranularity) -> [TrendDataPoint] {
        AntigravityTranscriptParser.shared.parseTrendData(from: filePath, granularity: granularity)
    }

    func openNewSession(_ session: Session) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "agy",
                arguments: [],
                cwd: resolvedProjectPath(for: session),
                intent: .newSession(metadata: session.metadata)
            )
        )
    }

    func resumeSession(_ session: Session) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "agy",
                arguments: ["--conversation", session.externalID],
                cwd: resolvedProjectPath(for: session),
                intent: .resumeSession(sessionID: session.externalID, metadata: session.metadata)
            )
        )
    }

    func resumeCommand(for session: Session) -> String {
        TerminalLaunchRequest(
            executable: "agy",
            arguments: ["--conversation", session.externalID],
            cwd: resolvedProjectPath(for: session)
        ).commandInWorkingDirectory
    }

    func openNewSession(inDirectory path: String) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "agy",
                arguments: [],
                cwd: path,
                intent: .newSession()
            )
        )
    }
}

// MARK: - Tool name canonicalization

enum AntigravityToolNames {
    static let table: [String: String] = [
        "run_command":                 "bash",
        "command_status":              "bash",
        "send_command_input":          "bash",
        "read_terminal":               "bash",
        "read_file":                   "read",
        "view_file":                   "read",
        "view_file_outline":           "read",
        "view_code_item":              "read",
        "write_file":                  "write",
        "write_to_file":               "write",
        "edit_file":                   "edit",
        "replace_file_content":        "edit",
        "multi_replace_file_content":  "edit",
        "grep_search":                 "grep",
        "find_by_name":                "glob",
        "list_dir":                    "ls",
        "search_web":                  "websearch",
        "read_url_content":            "webfetch",
        "webview_browser":             "browser",
        "browser_subagent":            "browser",
        "invoke_subagent":             "agent",
        "send_message":                "agent",
        "run_workflow":                "agent",
        "ask_question":                "ask",
        "call_mcp_tool":               "mcp",
        "read_resource":               "mcp",
        "list_resources":              "mcp",
    ]

    static func canonical(_ normalized: String) -> String? {
        table[normalized]
    }
}

// MARK: - Pricing catalog

enum AntigravityPricingCatalog {
    static let builtinModels: [String: ModelPricingRates] = [
        // Gemini 4 / Antigravity models (estimated API-equivalent rates)
        "gemini-4-neon-high":             ModelPricingRates(input: 2.0, output: 12.0, cacheWrite5m: 0.20, cacheWrite1h: 0.40, cacheRead: 0.20),
        "gemini-4-neon":                  ModelPricingRates(input: 2.0, output: 12.0, cacheWrite5m: 0.20, cacheWrite1h: 0.40, cacheRead: 0.20),
        "gemini-4-hydrogen-tiered-high":  ModelPricingRates(input: 0.50, output: 3.00, cacheWrite5m: 0.05, cacheWrite1h: 0.05, cacheRead: 0.05),
        "gemini-4-hydrogen":              ModelPricingRates(input: 0.50, output: 3.00, cacheWrite5m: 0.05, cacheWrite1h: 0.05, cacheRead: 0.05),
        // Gemini 3.x
        "gemini-3.1-pro-preview":         ModelPricingRates(input: 2.0, output: 12.0, cacheWrite5m: 0.20, cacheWrite1h: 0.40, cacheRead: 0.20),
        "gemini-3-pro-preview":           ModelPricingRates(input: 2.0, output: 12.0, cacheWrite5m: 0.20, cacheWrite1h: 0.40, cacheRead: 0.20),
        "gemini-3-flash-preview":         ModelPricingRates(input: 0.50, output: 3.00, cacheWrite5m: 0.05, cacheWrite1h: 0.05, cacheRead: 0.05),
        "gemini-3.1-flash-lite-preview":  ModelPricingRates(input: 0.25, output: 1.50, cacheWrite5m: 0.025, cacheWrite1h: 0.025, cacheRead: 0.025),
        // Gemini 2.5
        "gemini-2.5-pro":                 ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 0.125, cacheWrite1h: 0.25, cacheRead: 0.125),
        "gemini-2.5-flash":               ModelPricingRates(input: 0.30, output: 2.50, cacheWrite5m: 0.03, cacheWrite1h: 0.03, cacheRead: 0.03),
        "gemini-2.5-flash-lite":          ModelPricingRates(input: 0.10, output: 0.40, cacheWrite5m: 0.01, cacheWrite1h: 0.01, cacheRead: 0.01),
    ]

    static func rate(for model: String) -> ModelPricingRates? {
        if let exact = builtinModels[model] { return exact }
        let lower = model.lowercased()
        if lower.contains("neon") || lower.contains("3.1-pro") || lower.contains("3-pro") {
            return builtinModels["gemini-4-neon"]
        }
        if lower.contains("hydrogen") || lower.contains("3-flash") {
            return builtinModels["gemini-4-hydrogen"]
        }
        if lower.contains("flash-lite") {
            return builtinModels["gemini-3.1-flash-lite-preview"]
        }
        if lower.contains("flash") {
            return builtinModels["gemini-2.5-flash"]
        }
        if lower.contains("pro") {
            return builtinModels["gemini-2.5-pro"]
        }
        return nil
    }
}
