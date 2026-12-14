import ClaudeStatisticsKit
import Foundation

final class AntigravityUsageService: ProviderUsageSource, @unchecked Sendable {
    static let shared = AntigravityUsageService()

    private let cacheFileName = "antigravity-usage-cache.json"
    private let cliPathOverride: String?
    private let commandTimeoutSeconds: TimeInterval

    init(cliPathOverride: String? = nil, commandTimeoutSeconds: TimeInterval = 20) {
        self.cliPathOverride = cliPathOverride
        self.commandTimeoutSeconds = commandTimeoutSeconds
    }

    var isCLIAvailable: Bool {
        resolveCLIPath() != nil
    }

    // MARK: - ProviderUsageSource

    var dashboardURL: URL? { nil }
    var usageCacheFilePath: String? { cacheFilePath() }

    func loadCachedSnapshot() -> ProviderUsageSnapshot? {
        guard let data = FileManager.default.contents(atPath: cacheFilePath()),
              let cache = try? JSONDecoder().decode(UsageCacheFile.self, from: data),
              let timestamp = TimeInterval(cache.fetchedAt) else {
            return nil
        }
        return ProviderUsageSnapshot(data: cache.data, fetchedAt: Date(timeIntervalSince1970: timestamp))
    }

    func refreshSnapshot() async throws -> ProviderUsageSnapshot {
        guard let cliPath = resolveCLIPath() else {
            throw AntigravityUsageError.cliNotFound
        }

        let output = try await runCLI(at: cliPath, arguments: ["usage", "--json"])
        let usageData = try Self.parseUsageResponse(output)
        saveToCache(usageData)
        return ProviderUsageSnapshot(data: usageData, fetchedAt: Date())
    }

    // MARK: - CLI Resolution & Execution

    func resolveCLIPath() -> String? {
        let fm = FileManager.default
        if let cliPathOverride, !cliPathOverride.isEmpty {
            return fm.isExecutableFile(atPath: cliPathOverride) ? cliPathOverride : nil
        }

        let home = NSHomeDirectory()
        let candidates = [
            (home as NSString).appendingPathComponent(".local/bin/agy"),
            (home as NSString).appendingPathComponent(".antigravity/bin/agy"),
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/usr/bin/agy",
        ]
        for path in candidates where fm.isExecutableFile(atPath: path) {
            return path
        }

        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("agy")
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    private func runCLI(at path: String, arguments: [String]) async throws -> Data {
        let timeout = commandTimeoutSeconds
        return try await withCheckedThrowingContinuation { continuation in
            let queue = DispatchQueue(label: "com.tinystone.antigravity.usage-cli", qos: .utility)
            queue.async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = arguments

                var env = ProcessInfo.processInfo.environment
                let home = NSHomeDirectory()
                let extraPaths = [
                    (home as NSString).appendingPathComponent(".local/bin"),
                    (home as NSString).appendingPathComponent(".antigravity/bin"),
                    "/opt/homebrew/bin",
                    "/usr/local/bin",
                ]
                let existingPath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
                env["PATH"] = (extraPaths + [existingPath]).joined(separator: ":")
                env["NO_COLOR"] = "1"
                process.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe
                process.standardInput = FileHandle.nullDevice

                let lock = NSLock()
                var stdoutData = Data()
                var stderrData = Data()
                var finished = false
                var timedOut = false

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else { return }
                    lock.lock()
                    stdoutData.append(chunk)
                    lock.unlock()
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else { return }
                    lock.lock()
                    stderrData.append(chunk)
                    lock.unlock()
                }

                let timeoutWork = DispatchWorkItem {
                    lock.lock()
                    let alreadyFinished = finished
                    if !alreadyFinished { timedOut = true }
                    lock.unlock()
                    if !alreadyFinished, process.isRunning {
                        process.terminate()
                    }
                }

                process.terminationHandler = { proc in
                    timeoutWork.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let tailOut = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    let tailErr = stderrPipe.fileHandleForReading.readDataToEndOfFile()

                    lock.lock()
                    if !tailOut.isEmpty { stdoutData.append(tailOut) }
                    if !tailErr.isEmpty { stderrData.append(tailErr) }
                    finished = true
                    let didTimeout = timedOut
                    let out = stdoutData
                    let err = stderrData
                    lock.unlock()

                    if didTimeout {
                        continuation.resume(throwing: AntigravityUsageError.timedOut)
                        return
                    }

                    if proc.terminationStatus != 0 {
                        let errText = String(data: err, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let outText = String(data: out, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        let detail = !errText.isEmpty ? errText : outText
                        if Self.looksLikeAuthError(detail) {
                            continuation.resume(throwing: AntigravityUsageError.notLoggedIn)
                        } else {
                            continuation.resume(throwing: AntigravityUsageError.cliFailed(
                                status: proc.terminationStatus,
                                detail: detail
                            ))
                        }
                        return
                    }

                    continuation.resume(returning: out)
                }

                do {
                    try process.run()
                    queue.asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
                } catch {
                    timeoutWork.cancel()
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: AntigravityUsageError.launchFailed(error.localizedDescription))
                }
            }
        }
    }

    // MARK: - Response Parsing

    static func parseUsageResponse(_ data: Data) throws -> UsageData {
        let jsonData = extractJSONPayload(from: data)
        let decoded: AgyUsageCLIResponse
        do {
            decoded = try JSONDecoder().decode(AgyUsageCLIResponse.self, from: jsonData)
        } catch {
            let raw = String(data: data, encoding: .utf8) ?? "<binary>"
            if looksLikeAuthError(raw) {
                throw AntigravityUsageError.notLoggedIn
            }
            throw UsageError.decodingFailed(detail: error.localizedDescription, raw: raw)
        }

        if let status = decoded.status, status.uppercased() != "SUCCESS" {
            let msg = decoded.error ?? decoded.response ?? "status=\(status)"
            if looksLikeAuthError(msg) {
                throw AntigravityUsageError.notLoggedIn
            }
            throw AntigravityUsageError.responseError(msg)
        }

        guard let groups = decoded.command?.data?.groups, !groups.isEmpty else {
            throw UsageError.invalidResponse
        }

        var providerBuckets: [ProviderUsageBucket] = []
        var primaryFiveHour: UsageWindow?
        var primarySevenDay: UsageWindow?

        for group in groups {
            let shortGroupName = Self.compactGroupName(group.name)
            let isPrimaryGroup = group.name.lowercased().contains("gemini")
            let orderedBuckets = group.buckets.sorted { lhs, rhs in
                Self.windowSortRank(lhs.window) < Self.windowSortRank(rhs.window)
            }

            for bucket in orderedBuckets {
                let remainingFraction = min(max(bucket.remainingFraction, 0.0), 1.0)
                let remainingPercent = remainingFraction * 100.0
                let utilization = (1.0 - remainingFraction) * 100.0
                let resetAt = bucket.resetTime?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedReset = (resetAt?.isEmpty == false) ? resetAt : nil
                let windowLabel = Self.compactWindowLabel(bucket.window, fallbackName: bucket.name)

                providerBuckets.append(ProviderUsageBucket(
                    id: bucket.id,
                    title: "\(shortGroupName) \(windowLabel)",
                    subtitle: nil,
                    remainingPercentage: remainingPercent,
                    resetsAt: normalizedReset
                ))

                let lowerWindow = bucket.window.lowercased()
                if isPrimaryGroup || primaryFiveHour == nil || primarySevenDay == nil {
                    if lowerWindow == "5h" || lowerWindow.contains("5") {
                        if isPrimaryGroup || primaryFiveHour == nil {
                            primaryFiveHour = UsageWindow(utilization: utilization, resetsAt: normalizedReset)
                        }
                    } else if lowerWindow == "weekly" || lowerWindow.contains("week") || lowerWindow == "7d" {
                        if isPrimaryGroup || primarySevenDay == nil {
                            primarySevenDay = UsageWindow(utilization: utilization, resetsAt: normalizedReset)
                        }
                    }
                }
            }
        }

        guard !providerBuckets.isEmpty else {
            throw UsageError.invalidResponse
        }

        return UsageData(
            fiveHour: primaryFiveHour,
            sevenDay: primarySevenDay,
            providerBuckets: providerBuckets
        )
    }

    /// Strips any leading spinner/log text before the outer JSON object if present.
    private static func extractJSONPayload(from data: Data) -> Data {
        guard let str = String(data: data, encoding: .utf8) else { return data }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") { return Data(trimmed.utf8) }
        if let start = trimmed.firstIndex(of: "{"),
           let end = trimmed.lastIndex(of: "}"),
           start <= end {
            return Data(trimmed[start...end].utf8)
        }
        return data
    }

    private static func compactGroupName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("gemini") { return "Gemini" }
        if lower.contains("claude") && lower.contains("gpt") { return "Claude & GPT" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compactWindowLabel(_ window: String, fallbackName: String) -> String {
        let lower = window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "5h", "5-hour", "5hour":
            return "5h"
        case "weekly", "week", "7d", "7-day":
            return "7d"
        case "daily", "day", "24h":
            return "24h"
        default:
            return lower.isEmpty ? fallbackName : window
        }
    }

    private static func windowSortRank(_ window: String) -> Int {
        switch window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "5h", "5-hour", "5hour": return 0
        case "daily", "day", "24h": return 1
        case "weekly", "week", "7d", "7-day": return 2
        default: return 3
        }
    }

    private static func looksLikeAuthError(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("not logged in")
            || lower.contains("agy login")
            || lower.contains("unauthenticated")
            || lower.contains("unauthorized")
            || lower.contains("sign in")
    }

    // MARK: - Cache

    private func saveToCache(_ usageData: UsageData) {
        let cache = UsageCacheFile(
            fetchedAt: String(Int(Date().timeIntervalSince1970)),
            data: usageData
        )
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: URL(fileURLWithPath: cacheFilePath()), options: .atomic)
    }

    private func cacheFilePath() -> String {
        let dir = AppRuntimePaths.ensureRootDirectory() ?? AppRuntimePaths.rootDirectory
        return (dir as NSString).appendingPathComponent(cacheFileName)
    }
}

// MARK: - CLI JSON Models

private struct AgyUsageCLIResponse: Decodable {
    let status: String?
    let response: String?
    let error: String?
    let command: CommandEnvelope?

    struct CommandEnvelope: Decodable {
        let name: String?
        let data: UsagePayload?
    }

    struct UsagePayload: Decodable {
        let groups: [QuotaGroup]
    }

    struct QuotaGroup: Decodable {
        let name: String
        let description: String?
        let buckets: [QuotaBucket]
    }

    struct QuotaBucket: Decodable {
        let id: String
        let name: String
        let window: String
        let remainingFraction: Double
        let resetTime: String?

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case window
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
}

enum AntigravityUsageError: LocalizedError, Equatable {
    case cliNotFound
    case notLoggedIn
    case timedOut
    case launchFailed(String)
    case cliFailed(status: Int32, detail: String)
    case responseError(String)

    private static var prefersChinese: Bool {
        let appLang = UserDefaults.standard.string(forKey: "appLanguage") ?? "auto"
        if appLang.hasPrefix("zh") { return true }
        if appLang.hasPrefix("en") { return false }
        return Locale.preferredLanguages.first?.hasPrefix("zh") == true
    }

    var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return Self.prefersChinese
                ? "安装官方 agy CLI 以查看实时配额"
                : "Install Antigravity CLI (agy) to view live quota"
        case .notLoggedIn:
            return Self.prefersChinese
                ? "登录 agy CLI 以查看实时配额"
                : "Sign in to agy CLI to view live quota"
        case .timedOut:
            return Self.prefersChinese
                ? "等待 `agy usage` 返回超时"
                : "Timed out waiting for `agy usage`."
        case .launchFailed(let message):
            return "Failed to launch `agy usage`: \(message)"
        case .cliFailed(let status, let detail):
            return detail.isEmpty ? "`agy usage` exited with status \(status)." : detail
        case .responseError(let detail):
            return detail
        }
    }

    var recoverySuggestion: String? {
        switch self {
        case .cliNotFound:
            return Self.prefersChinese
                ? "安装官方 agy CLI 并运行 `agy login` 后点击重试，即可同步 5h / 7d 剩余配额；下方的本地 Token 与费用趋势统计不受影响。"
                : "Install the official agy CLI, run `agy login`, then click Retry to sync 5h / 7d remaining quota. Local token and cost trends below continue to work without it."
        case .notLoggedIn:
            return Self.prefersChinese
                ? "在终端运行 `agy login` 完成登录后点击重试即可同步剩余配额；下方的本地 Token 与费用趋势统计不受影响。"
                : "Run `agy login` in a terminal, then click Retry to sync remaining quota. Local token and cost trends below continue to work without it."
        default:
            return nil
        }
    }
}
