import ClaudeStatisticsKit
import Foundation

struct AntigravityToolCall: Sendable {
    let id: String
    let name: String
    let args: [String: String]
}

struct AntigravityRecord: Sendable {
    let id: String
    let stepIndex: Int?
    let source: String
    let type: String
    let timestamp: Date?
    let model: String?
    let inputTokens: Int
    let cacheReadTokens: Int
    let outputTokens: Int
    let content: String?
    let thinking: String?
    let error: String?
    let hasMedia: Bool
    let toolCalls: [AntigravityToolCall]

    var hasTokens: Bool {
        inputTokens > 0 || cacheReadTokens > 0 || outputTokens > 0
    }

    var totalTokens: Int {
        inputTokens + cacheReadTokens + outputTokens
    }
}

final class AntigravityTranscriptParser {
    static let shared = AntigravityTranscriptParser()
    static let assistantPreviewLimit = 4000

    private init() {}

    // MARK: - Record decoding

    func parseRecord(_ json: [String: Any], fallbackID: String) -> AntigravityRecord? {
        let type = normalizedText(json["type"]) ?? ""
        guard !type.isEmpty else { return nil }
        let source = normalizedText(json["source"]) ?? ""
        let stepIndex = intValue(json["step_index"])
        let recordID = stepIndex.map { "step:\($0)" } ?? fallbackID
        let timestamp = TranscriptParserCommons.parseISOTimestamp(json["created_at"] as? String)
        let model = normalizedText(json["model"])
        let inputTokens = max(0, intValue(json["input_tokens"]) ?? 0)
        let cacheReadTokens = max(0, intValue(json["cache_read_tokens"]) ?? 0)
        let outputTokens = max(0, intValue(json["output_tokens"]) ?? 0)
        let content = json["content"] as? String
        let thinking = normalizedText(json["thinking"])
        let error = normalizedText(json["error"])
        let media = json["media"] as? [Any]
        let hasMedia = (media?.isEmpty == false)

        let rawToolCalls = json["tool_calls"] as? [[String: Any]] ?? []
        let toolCalls: [AntigravityToolCall] = rawToolCalls.enumerated().compactMap { idx, item in
            guard let name = normalizedText(item["name"]) else { return nil }
            let callID = normalizedText(item["id"]) ?? "\(recordID):tool:\(idx)"
            let rawArgs = item["args"] as? [String: Any] ?? [:]
            var decodedArgs: [String: String] = [:]
            for (k, v) in rawArgs {
                if let unwrapped = Self.unwrapArgValue(v) {
                    decodedArgs[k] = unwrapped
                }
            }
            return AntigravityToolCall(id: callID, name: name, args: decodedArgs)
        }

        return AntigravityRecord(
            id: recordID,
            stepIndex: stepIndex,
            source: source,
            type: type,
            timestamp: timestamp,
            model: model,
            inputTokens: inputTokens,
            cacheReadTokens: cacheReadTokens,
            outputTokens: outputTokens,
            content: content,
            thinking: thinking,
            error: error,
            hasMedia: hasMedia,
            toolCalls: toolCalls
        )
    }

    func loadRecords(at path: String) -> [AntigravityRecord] {
        guard let reader = try? TranscriptFileReader(path: path, includeFinalLine: true) else {
            return []
        }
        var recordsById: [(String, AntigravityRecord)] = []
        var indexById: [String: Int] = [:]

        while true {
            let startOffset = reader.nextOffset
            guard let lineData = try? reader.readNext() else { break }
            let decoded: [String: Any]? = autoreleasepool {
                try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            }
            guard let json = decoded,
                  let record = parseRecord(json, fallbackID: "offset:\(startOffset)") else {
                continue
            }
            if let existingIdx = indexById[record.id] {
                recordsById[existingIdx] = (record.id, record)
            } else {
                indexById[record.id] = recordsById.count
                recordsById.append((record.id, record))
            }
        }
        return recordsById.map(\.1)
    }

    // MARK: - Quick & full stats

    func parseSessionQuick(at path: String) -> SessionQuickStats {
        let records = loadRecords(at: path)
        var quick = SessionQuickStats(
            sessionName: TitleSanitizer.sanitize(
                AntigravitySessionScanner.shared.title(forTranscriptPath: path)
                    ?? AntigravitySessionScanner.shared.agentName(forTranscriptPath: path)
            )
        )
        var latestModel: String?
        var userCount = 0
        var assistantCount = 0

        for record in records {
            if let ts = record.timestamp {
                quick.startTime = min(quick.startTime ?? ts, ts)
            }

            switch record.type {
            case "USER_INPUT":
                guard let prompt = extractUserPrompt(record.content, hasMedia: record.hasMedia) else { continue }
                userCount += 1
                if quick.topic == nil { quick.topic = prompt }
                quick.lastPrompt = truncate(prompt, limit: 200)
                quick.lastPromptAt = record.timestamp

            case "PLANNER_RESPONSE":
                assistantCount += 1
                if let model = record.model {
                    latestModel = model
                    quick.model = model
                }
                if let text = normalizedText(record.content) {
                    quick.lastOutputPreview = truncate(text, limit: Self.assistantPreviewLimit)
                    quick.lastOutputPreviewAt = record.timestamp
                } else if let tool = record.toolCalls.last {
                    quick.lastOutputPreview = truncate(toolSummary(for: tool), limit: Self.assistantPreviewLimit)
                    quick.lastOutputPreviewAt = record.timestamp
                }
                if record.hasTokens {
                    quick.totalTokens += record.totalTokens
                    if let model = record.model ?? latestModel {
                        quick.estimatedCost += estimatedCost(for: record, model: model)
                    }
                }
                if let tool = record.toolCalls.last {
                    quick.lastToolName = normalizedToolName(tool)
                    quick.lastToolSummary = toolActivitySummary(for: tool)
                    quick.lastToolDetail = toolDetail(for: tool).map { truncate($0, limit: 400) }
                    quick.lastToolAt = record.timestamp
                }

            default:
                continue
            }
        }

        quick.userMessageCount = userCount
        quick.messageCount = userCount + assistantCount
        if quick.model == nil { quick.model = latestModel }
        return quick
    }

    func parseSession(at path: String) -> SessionStats {
        let records = loadRecords(at: path)
        var stats = SessionStats()
        var activeModel = "Unknown"

        for record in records {
            if let ts = record.timestamp {
                stats.startTime = min(stats.startTime ?? ts, ts)
                stats.endTime = max(stats.endTime ?? ts, ts)
            }

            switch record.type {
            case "USER_INPUT":
                guard let prompt = extractUserPrompt(record.content, hasMedia: record.hasMedia) else { continue }
                stats.userMessageCount += 1
                stats.lastPrompt = truncate(prompt, limit: 200)
                stats.lastPromptAt = record.timestamp
                if let ts = record.timestamp {
                    stats.fiveMinSlices[fiveMinuteKey(for: ts), default: DaySlice()].messageCount += 1
                }

            case "PLANNER_RESPONSE":
                stats.assistantMessageCount += 1
                if let model = record.model {
                    activeModel = model
                    stats.model = model
                }
                if let text = normalizedText(record.content) {
                    stats.lastOutputPreview = truncate(text, limit: Self.assistantPreviewLimit)
                    stats.lastOutputPreviewAt = record.timestamp
                } else if let tool = record.toolCalls.last {
                    stats.lastOutputPreview = truncate(toolSummary(for: tool), limit: Self.assistantPreviewLimit)
                    stats.lastOutputPreviewAt = record.timestamp
                }

                let sliceKey = record.timestamp.map(fiveMinuteKey(for:))
                if record.hasTokens, let sliceKey {
                    let contextTokens = record.inputTokens + record.cacheReadTokens
                    if contextTokens > 0 {
                        stats.contextTokens = contextTokens
                    }
                    var slice = stats.fiveMinSlices[sliceKey] ?? DaySlice()
                    slice.totalInputTokens += record.inputTokens
                    slice.totalOutputTokens += record.outputTokens
                    slice.cacheReadTokens += record.cacheReadTokens
                    slice.messageCount += 1

                    var modelStats = slice.modelBreakdown[activeModel, default: ModelTokenStats()]
                    modelStats.inputTokens += record.inputTokens
                    modelStats.outputTokens += record.outputTokens
                    modelStats.cacheReadTokens += record.cacheReadTokens
                    modelStats.messageCount += 1
                    slice.modelBreakdown[activeModel] = modelStats
                    stats.fiveMinSlices[sliceKey] = slice
                } else if let sliceKey {
                    stats.fiveMinSlices[sliceKey, default: DaySlice()].messageCount += 1
                }

                if let sliceKey {
                    for tool in record.toolCalls {
                        let name = normalizedToolName(tool)
                        stats.fiveMinSlices[sliceKey, default: DaySlice()].toolUseCounts[name, default: 0] += 1
                    }
                }
                if let tool = record.toolCalls.last {
                    stats.lastToolName = normalizedToolName(tool)
                    stats.lastToolSummary = toolActivitySummary(for: tool)
                    stats.lastToolDetail = toolDetail(for: tool).map { truncate($0, limit: 400) }
                    stats.lastToolAt = record.timestamp
                }

            default:
                continue
            }
        }

        stats.precomputeAggregates()
        return stats
    }

    // MARK: - Display messages & paging

    func parseMessages(at path: String) -> [TranscriptDisplayMessage] {
        var messages: [TranscriptDisplayMessage] = []
        for record in loadRecords(at: path) {
            messages.append(contentsOf: displayMessages(for: record))
        }
        return messages
    }

    func loadTranscriptOutline(at path: String) throws -> TranscriptOutline {
        let snapshot = try TranscriptFileSnapshot.read(at: path)
        let reader = try TranscriptFileReader(path: path, includeFinalLine: true)
        var order: [String] = []
        var entriesByRecordID: [String: [TranscriptOutlineEntry]] = [:]

        while true {
            let startOffset = reader.nextOffset
            guard let lineData = try reader.readNext() else { break }
            try Task.checkCancellation()
            let range = TranscriptByteRange(offset: startOffset, length: Int64(lineData.count))
            let decoded: [String: Any]? = autoreleasepool {
                try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            }
            guard let json = decoded,
                  let record = parseRecord(json, fallbackID: "offset:\(range.offset)") else {
                continue
            }
            let locator = TranscriptRecordLocator(source: path, ranges: [range])
            let rows = outlineEntries(for: record, locator: locator)
            if entriesByRecordID[record.id] == nil {
                order.append(record.id)
            }
            entriesByRecordID[record.id] = rows
        }

        let source = try TranscriptSourceCheckpoint.coveringWholeFile(snapshot, at: path)
        let entries = order.flatMap { entriesByRecordID[$0] ?? [] }
        return TranscriptOutline(entries: entries, sources: [path: source])
    }

    func loadTranscriptPage(at path: String, entries: [TranscriptOutlineEntry]) throws -> [TranscriptDisplayMessage] {
        guard !entries.isEmpty else { return [] }
        let reader = try TranscriptRecordReader(path: path)
        defer { reader.close() }

        var cache: [TranscriptByteRange: [TranscriptDisplayMessage]] = [:]
        var result: [TranscriptDisplayMessage] = []
        result.reserveCapacity(entries.count)

        for entry in entries {
            try Task.checkCancellation()
            guard let range = entry.locator.ranges.first else { continue }
            let rows: [TranscriptDisplayMessage]
            if let cached = cache[range] {
                rows = cached
            } else {
                guard let rawData = try reader.read(range) else {
                    throw TranscriptFileReader.ReadError.changedDuringRead
                }
                let decoded: [String: Any]? = autoreleasepool {
                    try? JSONSerialization.jsonObject(with: rawData) as? [String: Any]
                }
                guard let json = decoded,
                      let record = parseRecord(json, fallbackID: "offset:\(range.offset)") else {
                    continue
                }
                rows = displayMessages(for: record)
                cache[range] = rows
            }
            if let matched = rows.first(where: { $0.id == entry.id }) {
                result.append(matched)
            }
        }
        return result
    }

    func displayMessages(for record: AntigravityRecord) -> [TranscriptDisplayMessage] {
        var rows: [TranscriptDisplayMessage] = []
        switch record.type {
        case "USER_INPUT":
            if let prompt = extractUserPrompt(record.content, hasMedia: record.hasMedia) {
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):user",
                    role: "user",
                    text: prompt,
                    timestamp: record.timestamp
                ))
            }

        case "PLANNER_RESPONSE":
            if let thinking = record.thinking {
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):thinking",
                    role: "thinking",
                    text: thinking,
                    timestamp: record.timestamp
                ))
            }
            if let text = normalizedText(record.content) {
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):text",
                    role: "assistant",
                    text: text,
                    timestamp: record.timestamp
                ))
            }
            for tool in record.toolCalls {
                let editStrings = editStrings(for: tool)
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):tool:\(tool.id)",
                    role: "tool",
                    text: toolSummary(for: tool),
                    timestamp: record.timestamp,
                    toolName: normalizedToolName(tool),
                    toolDetail: toolDetail(for: tool),
                    editOldString: editStrings.old,
                    editNewString: editStrings.new
                ))
            }
            if let error = record.error {
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):error",
                    role: "assistant",
                    text: "[Error] \(error)",
                    timestamp: record.timestamp
                ))
            }

        case "ERROR_MESSAGE":
            if let error = record.error ?? normalizedText(record.content) {
                rows.append(TranscriptDisplayMessage(
                    id: "\(record.id):error",
                    role: "assistant",
                    text: "[Error] \(error)",
                    timestamp: record.timestamp
                ))
            }

        default:
            break
        }
        return rows
    }

    private func outlineEntries(for record: AntigravityRecord, locator: TranscriptRecordLocator) -> [TranscriptOutlineEntry] {
        displayMessages(for: record).map { msg in
            TranscriptOutlineEntry(
                id: msg.id,
                role: msg.role,
                toolName: msg.toolName,
                timestamp: msg.timestamp,
                locator: locator
            )
        }
    }

    // MARK: - Search index & trend data

    func parseSearchIndexMessages(at path: String) -> [SearchIndexMessage] {
        var indexed: [SearchIndexMessage] = []
        for record in loadRecords(at: path) {
            for item in identifiedSearchMessages(for: record) {
                indexed.append(item.message)
            }
        }
        return indexed
    }

    func identifiedSearchMessages(for record: AntigravityRecord) -> [IdentifiedSearchIndexMessage] {
        var items: [IdentifiedSearchIndexMessage] = []
        func append(_ suffix: String, role: String, raw: String?) {
            guard let raw, let cleaned = cleanSearchText(raw) else { return }
            items.append(IdentifiedSearchIndexMessage(
                id: "\(record.id):\(suffix)",
                message: SearchIndexMessage(role: role, content: cleaned, timestamp: record.timestamp)
            ))
        }

        switch record.type {
        case "USER_INPUT":
            if let prompt = extractUserPrompt(record.content, hasMedia: record.hasMedia) {
                append("text", role: "user", raw: prompt)
            }
        case "PLANNER_RESPONSE":
            append("text", role: "assistant", raw: record.content)
            for tool in record.toolCalls {
                append("tool:\(tool.id)", role: "tool", raw: searchText(for: tool))
            }
            if let error = record.error {
                append("error", role: "assistant", raw: "[Error] \(error)")
            }
        case "ERROR_MESSAGE":
            if let error = record.error ?? record.content {
                append("error", role: "assistant", raw: "[Error] \(error)")
            }
        default:
            break
        }
        return items
    }

    func parseTrendData(from filePath: String, granularity: TrendGranularity) -> [TrendDataPoint] {
        let stats = parseSession(at: filePath)
        var buckets: [Date: (tokens: Int, cost: Double)] = [:]
        let calendar = Calendar.current

        for (sliceDate, slice) in stats.fiveMinSlices {
            let bucketDate: Date
            switch granularity {
            case .minute:
                let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: sliceDate)
                bucketDate = calendar.date(from: comps) ?? sliceDate
            case .fiveMinute:
                bucketDate = sliceDate
            case .hour:
                let comps = calendar.dateComponents([.year, .month, .day, .hour], from: sliceDate)
                bucketDate = calendar.date(from: comps) ?? sliceDate
            case .day:
                bucketDate = calendar.startOfDay(for: sliceDate)
            case .week:
                let comps = calendar.dateComponents([.yearForWeekOfYear, .weekOfYear], from: sliceDate)
                bucketDate = calendar.date(from: comps) ?? sliceDate
            case .month:
                let comps = calendar.dateComponents([.year, .month], from: sliceDate)
                bucketDate = calendar.date(from: comps) ?? sliceDate
            @unknown default:
                bucketDate = sliceDate
            }
            var entry = buckets[bucketDate] ?? (0, 0)
            entry.tokens += slice.totalInputTokens + slice.totalOutputTokens + slice.cacheReadTokens
            for (model, usage) in slice.modelBreakdown {
                if let price = AntigravityPricingCatalog.rate(for: model) {
                    entry.cost += (Double(usage.inputTokens) * price.input
                        + Double(usage.outputTokens) * price.output
                        + Double(usage.cacheReadTokens) * price.cacheRead) / 1_000_000
                }
            }
            buckets[bucketDate] = entry
        }

        return buckets.keys.sorted().map { date in
            let entry = buckets[date]!
            return TrendDataPoint(time: date, tokens: entry.tokens, cost: entry.cost)
        }
    }

    // MARK: - Formatting helpers

    func extractUserPrompt(_ raw: String?, hasMedia: Bool) -> String? {
        if let raw {
            let extracted = Self.extractUserRequestTag(from: raw)
            if let cleaned = TitleSanitizer.sanitize(extracted) {
                return cleaned
            }
            let trimmed = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return hasMedia ? "[Attached media]" : nil
    }

    /// Pulls the user's message out of Antigravity's `<USER_REQUEST>...</USER_REQUEST>`
    /// envelope and removes trailing `<ADDITIONAL_METADATA>` / `<USER_SETTINGS_CHANGE>`
    /// blocks when tags aren't present.
    static func extractUserRequestTag(from text: String) -> String {
        if let startRange = text.range(of: "<USER_REQUEST>"),
           let endRange = text.range(of: "</USER_REQUEST>", range: startRange.upperBound..<text.endIndex) {
            return String(text[startRange.upperBound..<endRange.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var cleaned = text
        for tag in ["ADDITIONAL_METADATA", "USER_SETTINGS_CHANGE", "SYSTEM_MESSAGE"] {
            cleaned = cleaned.replacingOccurrences(
                of: "<\(tag)>[\\s\\S]*?</\(tag)>",
                with: "",
                options: .regularExpression
            )
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func normalizedToolName(_ tool: AntigravityToolCall) -> String {
        let lower = tool.name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if let canonical = AntigravityToolNames.canonical(lower) {
            return CanonicalToolName.displayName(for: canonical)
        }
        return tool.name
    }

    func toolSummary(for tool: AntigravityToolCall) -> String {
        let name = normalizedToolName(tool)
        if let detail = toolActivitySummary(for: tool), !detail.isEmpty {
            return "\(name): \(detail)"
        }
        return name
    }

    func toolActivitySummary(for tool: AntigravityToolCall) -> String? {
        let keys = [
            "CommandLine", "command", "Path", "AbsolutePath", "TargetFile",
            "DirectoryPath", "SearchPath", "Query", "query", "Url", "focus",
            "toolSummary", "Role", "ToolName", "ServerName",
        ]
        for key in keys {
            if let value = tool.args[key], !value.isEmpty {
                let firstLine = value.split(whereSeparator: \.isNewline).first.map(String.init) ?? value
                return truncate(firstLine.trimmingCharacters(in: .whitespacesAndNewlines), limit: 120)
            }
        }
        return nil
    }

    func toolDetail(for tool: AntigravityToolCall) -> String? {
        guard !tool.args.isEmpty else { return nil }
        let preferred = ["CommandLine", "Path", "AbsolutePath", "TargetFile", "Query", "query", "toolSummary", "Prompt"]
        for key in preferred {
            if let val = tool.args[key], !val.isEmpty {
                return truncate(val, limit: 800)
            }
        }
        let pairs = tool.args.keys.sorted().compactMap { key -> String? in
            guard let val = tool.args[key], !val.isEmpty else { return nil }
            return "\(key): \(truncate(val, limit: 200))"
        }
        return pairs.isEmpty ? nil : pairs.joined(separator: "\n")
    }

    func editStrings(for tool: AntigravityToolCall) -> (old: String?, new: String?) {
        let lower = tool.name.lowercased()
        guard lower == "edit_file" || lower == "replace_file_content" else { return (nil, nil) }
        let old = tool.args["Target"] ?? tool.args["TargetContent"]
        let new = tool.args["Replacement"] ?? tool.args["ReplacementContent"]
        return (old, new)
    }

    func searchText(for tool: AntigravityToolCall) -> String {
        var parts = [normalizedToolName(tool), tool.name]
        if let summary = toolActivitySummary(for: tool) { parts.append(summary) }
        if let detail = toolDetail(for: tool) { parts.append(detail) }
        return parts.joined(separator: " ")
    }

    func estimatedCost(for record: AntigravityRecord, model: String) -> Double {
        guard let price = AntigravityPricingCatalog.rate(for: model) else { return 0 }
        return (Double(record.inputTokens) * price.input
            + Double(record.outputTokens) * price.output
            + Double(record.cacheReadTokens) * price.cacheRead) / 1_000_000
    }

    func cleanSearchText(_ raw: String) -> String? {
        TranscriptParserCommons.searchTextClean(raw)
    }

    func normalizedText(_ raw: Any?) -> String? {
        guard let str = raw as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func truncate(_ text: String, limit: Int) -> String {
        TranscriptParserCommons.truncate(text, limit: limit)
    }

    func fiveMinuteKey(for date: Date) -> Date {
        TranscriptParserCommons.fiveMinuteSliceKey(for: date)
    }

    private func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    /// Antigravity's `transcript.jsonl` serializes tool argument values as JSON
    /// strings (e.g. `"\"/path/to/file\""` or `"[\"notion\"]"`). Unwrap JSON
    /// string literals cleanly while preserving plain strings.
    static func unwrapArgValue(_ raw: Any) -> String? {
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.hasPrefix("\""), trimmed.hasSuffix("\""),
               let data = trimmed.data(using: .utf8),
               let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) as? String {
                let inner = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
                return inner.isEmpty ? nil : inner
            }
            return trimmed
        }
        if let num = raw as? NSNumber {
            return num.stringValue
        }
        if JSONSerialization.isValidJSONObject(raw),
           let data = try? JSONSerialization.data(withJSONObject: raw),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return nil
    }
}
