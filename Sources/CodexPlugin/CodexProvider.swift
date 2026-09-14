import Foundation
import ClaudeStatisticsKit

final class CodexProvider: SessionDataProvider, CheckpointedSessionDataProvider, PagedTranscriptProvider, UsageProvider, AccountProvider, HookProvider, SessionLauncher, @unchecked Sendable {
    static let shared = CodexProvider()

    var providerId: String { "codex" }
    let displayName = "Codex"
    let capabilities = ProviderCapabilities(
        supportsCost: true,
        supportsUsage: true,
        supportsProfile: true,
        supportsStatusLine: true,
        supportsExactPricing: false,
        supportsResume: true,
        supportsNewSession: true
    )
    let usageSource: (any ProviderUsageSource)? = CodexUsageService.shared
    let configDirectory = (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
    let builtinPricingModels = CodexPricingCatalog.builtinModels

    // credentialStatus: nil — Codex profile is decoded locally, no explicit credential check needed
    var statusLineInstaller: (any StatusLineInstalling)? { CodexStatusLineAdapter() }
    var notchHookInstaller: (any HookInstalling)? { CodexHookInstaller() }
    // Current local Codex traces still mostly show the core 6 events, but we
    // register the broader lifecycle set so waiting/failed paths can surface
    // automatically as the runtime exposes them.
    var supportedNotchEvents: Set<NotchEventKind> { [.permission, .waitingInput, .taskDone, .taskFailed] }
    var pricingFetcher: (any ProviderPricingFetching)? { CodexPricingFetchService.shared }
    var pricingSourceLocalizationKey: String? { "pricing.source.codex" }
    var pricingSourceURL: URL? { URL(string: "https://developers.openai.com/api/docs/pricing") }
    var pricingUpdatedLocalizationKey: String? { "pricing.updated.codex" }
    var credentialHintLocalizationKey: String? { "settings.credentialHint.codex" }

    private init() {}

    func fetchProfile() async -> UserProfile? {
        CodexUsageService.shared.decodeProfile()
    }

    func resolvedProjectPath(for session: Session) -> String {
        session.cwd ?? session.projectPath
    }

    func scanSessions() -> [Session] {
        CodexSessionScanner.shared.scanSessions()
    }

    func makeWatcher(onChange: @escaping (Set<String>) -> Void) -> (any SessionWatcher)? {
        let rootPath = CodexSessionScanner.codexRootPath
        guard FileManager.default.fileExists(atPath: rootPath) else { return nil }
        return FSEventsWatcher(
            path: rootPath,
            debounceSeconds: 2.0,
            fileFilter: { path in
                CodexSessionScanner.isRolloutPath(path) || CodexSessionScanner.isStateDatabasePath(path)
            },
            onChange: onChange
        )
    }

    func changedSessionIds(for changedPaths: Set<String>) -> Set<String> {
        Set(changedPaths.compactMap { path in
            guard CodexSessionScanner.isRolloutPath(path) else { return nil }
            return CodexSessionScanner.sessionId(forRolloutPath: path)
        })
    }

    /// Transcript changes arrive as rollout paths and take the host's
    /// per-session path; only a change to what a scan consumes rebuilds the
    /// session list. See `CodexSessionScanner.needsRescan(for:)`.
    func shouldRescanSessions(for changedPaths: Set<String>) -> Bool {
        CodexSessionScanner.shared.needsRescan(for: changedPaths)
    }

    func parseQuickStats(at path: String) -> SessionQuickStats {
        CodexTranscriptParser.shared.parseSessionQuick(at: path)
    }

    func parseSession(at path: String) -> SessionStats {
        CodexTranscriptParser.shared.parseSession(at: path)
    }

    var checkpointParserRevision: String { CodexTranscriptParser.checkpointRevision }

    func parseSessionUpdate(at path: String, checkpoint: SessionParseCheckpoint?) throws -> CheckpointedSessionUpdate? {
        try CodexTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: checkpoint)
    }

    func parseSessionIncremental(
        fromData data: Data, fromOffset: Int64,
        existingStats: SessionStats, path: String
    ) -> IncrementalParseResult? {
        CodexTranscriptParser.shared.parseSessionIncremental(
            fromData: data, fromOffset: fromOffset,
            existingStats: existingStats, path: path
        )
    }

    func parseMessages(at path: String) -> [TranscriptDisplayMessage] {
        CodexTranscriptParser.shared.parseMessages(at: path)
    }

    func loadTranscriptOutline(at path: String) throws -> TranscriptOutline {
        try CodexTranscriptParser.shared.loadTranscriptOutline(at: path)
    }

    func loadTranscriptPage(at path: String, entries: [TranscriptOutlineEntry]) throws -> [TranscriptDisplayMessage] {
        try CodexTranscriptParser.shared.loadTranscriptPage(at: path, entries: entries)
    }

    func parseSearchIndexMessages(at path: String) -> [SearchIndexMessage] {
        CodexTranscriptParser.shared.parseSearchIndexMessages(at: path)
    }

    func parseTrendData(from filePath: String, granularity: TrendGranularity) -> [TrendDataPoint] {
        CodexTranscriptParser.shared.parseTrendData(from: filePath, granularity: granularity)
    }

    func openNewSession(_ session: Session) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "codex",
                arguments: [],
                cwd: resolvedProjectPath(for: session),
                intent: .newSession(metadata: session.metadata)
            )
        )
    }

    func resumeSession(_ session: Session) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "codex",
                arguments: ["resume", session.externalID],
                cwd: resolvedProjectPath(for: session),
                intent: .resumeSession(sessionID: session.externalID, metadata: session.metadata)
            )
        )
    }

    func resumeCommand(for session: Session) -> String {
        TerminalLaunchRequest(
            executable: "codex",
            arguments: ["resume", session.externalID],
            cwd: resolvedProjectPath(for: session)
        ).commandInWorkingDirectory
    }

    func openNewSession(inDirectory path: String) {
        TerminalDispatch.launch(
            TerminalLaunchRequest(
                executable: "codex",
                arguments: [],
                cwd: path,
                intent: .newSession()
            )
        )
    }
}

// MARK: - Tool name canonicalization

/// Maps Codex's raw tool names (`apply_patch`, `exec_command`, …) onto
/// the shared canonical vocabulary (`edit`, `bash`, …). Input is
/// expected to be the lower-cased/underscore-normalized form that
/// `ProviderDescriptor.canonicalToolName(_:)` produces; returns `nil`
/// when no alias applies so the caller can keep the original name.
///
/// `table` is the source of truth; `CodexPlugin.init()` registers it
/// into `PluginToolAliasStore` so the host descriptor's alias closure
/// resolves through this same data without holding a duplicate copy.
enum CodexToolNames {
    static let table: [String: String] = [
        "exec_command":      "bash",
        "write_stdin":       "bash",
        "local_shell":       "bash",
        "apply_patch":       "edit",
        "read_mcp_resource": "read",
    ]

    static func canonical(_ normalized: String) -> String? {
        table[normalized]
    }
}

// MARK: - StatusLine adapter

struct CodexStatusLineAdapter: StatusLineInstalling {
    var isInstalled: Bool { CodexStatusLineInstaller.isInstalled }
    var hasRestoreOption: Bool { CodexStatusLineInstaller.hasBackup }
    var titleLocalizationKey: String { "statusLine.codex.title" }
    var descriptionLocalizationKey: String { "statusLine.codex.description" }
    var legendSections: [StatusLineLegendSection] {
        [
            StatusLineLegendSection(
                titleLocalizationKey: "statusLine.legend.section.codex",
                items: [
                    StatusLineLegendItem(example: "5h 42%", descriptionLocalizationKey: "statusLine.legend.codex.fiveHour"),
                    StatusLineLegendItem(example: "7d 36%", descriptionLocalizationKey: "statusLine.legend.codex.sevenDay"),
                    StatusLineLegendItem(example: "ctx 68%", descriptionLocalizationKey: "statusLine.legend.codex.context"),
                    StatusLineLegendItem(example: "↑ 128k  ↓ 24k", descriptionLocalizationKey: "statusLine.legend.codex.tokens")
                ]
            )
        ]
    }
    func install() throws { try CodexStatusLineInstaller.install() }
    func restore() throws { try CodexStatusLineInstaller.restore() }
}

/// Plugin-local cost estimator. Mirrors what `ModelPricing.estimateCost`
/// would do against the shared catalog, but uses the plugin's own
/// `CodexPricingCatalog.builtinModels` so the parser doesn't need to
/// reach into the host. Host-side `SessionStats+Pricing` recomputes
/// against the live `ModelPricing` catalog (which merges per-plugin
/// `builtinPricingModels` + user overrides) — this is just the seed
/// value the parser carries until host fix-up.
enum CodexCostEstimator {
    static func estimate(
        model: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheCreation5mTokens: Int,
        cacheCreation1hTokens: Int,
        cacheCreationTotalTokens: Int,
        cacheReadTokens: Int
    ) -> Double {
        guard let p = CodexPricingCatalog.builtinModels[model] else { return 0 }
        let perM = 1_000_000.0
        var cost = Double(inputTokens) / perM * p.input
            + Double(outputTokens) / perM * p.output
            + Double(cacheReadTokens) / perM * p.cacheRead
        if cacheCreation5mTokens > 0 || cacheCreation1hTokens > 0 {
            cost += Double(cacheCreation5mTokens) / perM * p.cacheWrite5m
            cost += Double(cacheCreation1hTokens) / perM * p.cacheWrite1h
        } else if cacheCreationTotalTokens > 0 {
            cost += Double(cacheCreationTotalTokens) / perM * p.cacheWrite1h
        }
        return cost
    }
}

enum CodexPricingCatalog {
    // Source: OpenAI pricing pages verified on 2026-07-10
    static let builtinModels: [String: ModelPricingRates] = [
        "gpt-5":              ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.125),
        "gpt-5.1":            ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.125),
        "gpt-5.6-sol":        ModelPricingRates(input: 5.00, output: 30.0, cacheWrite5m: 6.25, cacheWrite1h: 6.25, cacheRead: 0.50),
        "gpt-5.6-terra":      ModelPricingRates(input: 2.50, output: 15.0, cacheWrite5m: 3.125, cacheWrite1h: 3.125, cacheRead: 0.25),
        "gpt-5.6-luna":       ModelPricingRates(input: 1.00, output: 6.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.10),
        "gpt-5.5":            ModelPricingRates(input: 5.00, output: 30.0, cacheWrite5m: 5.00, cacheWrite1h: 5.00, cacheRead: 0.50),
        "gpt-5.5-pro":        ModelPricingRates(input: 30.0, output: 180.0, cacheWrite5m: 30.0, cacheWrite1h: 30.0, cacheRead: 0.0),
        "gpt-5.4":            ModelPricingRates(input: 2.50, output: 15.0, cacheWrite5m: 2.50, cacheWrite1h: 2.50, cacheRead: 0.25),
        "gpt-5.4-mini":       ModelPricingRates(input: 0.75, output: 4.50, cacheWrite5m: 0.75, cacheWrite1h: 0.75, cacheRead: 0.075),
        "gpt-5.4-nano":       ModelPricingRates(input: 0.20, output: 1.25, cacheWrite5m: 0.20, cacheWrite1h: 0.20, cacheRead: 0.02),
        "gpt-5.4-pro":        ModelPricingRates(input: 30.0, output: 180.0, cacheWrite5m: 30.0, cacheWrite1h: 30.0, cacheRead: 0.0),
        "gpt-5-codex":        ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.125),
        "gpt-5.1-codex":      ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.125),
        "gpt-5.1-codex-max":  ModelPricingRates(input: 1.25, output: 10.0, cacheWrite5m: 1.25, cacheWrite1h: 1.25, cacheRead: 0.125),
        "gpt-5.1-codex-mini": ModelPricingRates(input: 0.25, output: 2.0, cacheWrite5m: 0.25, cacheWrite1h: 0.25, cacheRead: 0.025),
        "gpt-5.2-codex":      ModelPricingRates(input: 1.75, output: 14.0, cacheWrite5m: 1.75, cacheWrite1h: 1.75, cacheRead: 0.175),
        "gpt-5.3-codex":      ModelPricingRates(input: 1.75, output: 14.0, cacheWrite5m: 1.75, cacheWrite1h: 1.75, cacheRead: 0.175),
    ]
}
