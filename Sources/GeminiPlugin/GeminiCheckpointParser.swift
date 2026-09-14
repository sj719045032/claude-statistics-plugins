import Foundation
import ClaudeStatisticsKit

private struct GeminiMessageProjection: Codable {
    var timestamp: Date?
    var explicitModel: String?
    var usage: ModelTokenStats?
    var isUser = false
    var isAssistant = false
    var prompt: String?
    var preview: String?
    var tools: [String: Int] = [:]
    var toolName: String?
    var toolSummary: String?
    var toolDetail: String?
    var indexIDs: [String] = []
    var appliedModel: String?
    var appliedSlice = DaySlice()

    func slice(model: String) -> DaySlice {
        guard timestamp != nil else { return DaySlice() }
        if isUser { return DaySlice(messageCount: 1) }
        guard isAssistant else { return DaySlice() }
        guard let usage else { return DaySlice(messageCount: 1, toolUseCounts: tools) }
        return DaySlice(totalInputTokens: usage.inputTokens, totalOutputTokens: usage.outputTokens,
                        cacheReadTokens: usage.cacheReadTokens, messageCount: 1,
                        toolUseCounts: tools, modelBreakdown: [model: usage])
    }
}

private struct GeminiCheckpointState: Codable {
    var sessionID: String?
    var startTime: Date?
    var lastUpdated: Date?
    var summary: String?
    // Replacements retain their original position, matching Gemini JSONL replay.
    var order: [String] = []
    var messages: [String: GeminiMessageProjection] = [:]
    var stats = SessionStats()
}

extension GeminiTranscriptParser {
    static var checkpointRevision: String { "gemini-checkpoint-1|\(TimeZone.current.identifier)" }
    private enum CheckpointError: Error { case missingHeader }

    func parseCheckpoint(at path: String, checkpoint: SessionParseCheckpoint?) throws -> CheckpointedSessionUpdate? {
        try Task.checkCancellation()
        let snapshot = try TranscriptFileSnapshot.read(at: path)
        var previous = checkpoint?.parserRevision == Self.checkpointRevision ? checkpoint : nil
        if previous?.sources[path]?.snapshot == snapshot { return nil }
        var state = GeminiCheckpointState()
        if let previousData = previous?.state,
           let decoded = try? JSONDecoder().decode(GeminiCheckpointState.self, from: previousData) {
            state = decoded
        } else { previous = nil }

        let jsonl = path.hasSuffix(".jsonl")
        let reader = jsonl ? try CheckpointedJSONLReader(path: path, checkpoint: previous?.sources[path]) : nil
        let incremental = reader?.isIncremental ?? false
        if !incremental { state = GeminiCheckpointState() }
        let original = state
        var changedIDs: Set<String> = []
        var upserts: [String: IdentifiedSearchIndexMessage] = [:]
        var removals: Set<String> = []

        func header(_ json: [String: Any]) {
            if let id = json["sessionId"] as? String { state.sessionID = id }
            if json.keys.contains("startTime") { state.startTime = parseDate(json["startTime"] as? String) }
            if json.keys.contains("lastUpdated") { state.lastUpdated = parseDate(json["lastUpdated"] as? String) }
            if json.keys.contains("summary") { state.summary = normalizedText(json["summary"]) }
        }
        func consume(_ json: [String: Any], recordID: String) {
            var json = json
            // Missing IDs get deterministic byte/index IDs, never a random UUID
            // which would make restart/replay create different rows.
            let id = normalizedText(json["id"]) ?? recordID
            json["id"] = id
            if let tools = json["toolCalls"] as? [[String: Any]] {
                json["toolCalls"] = tools.enumerated().map { index, value -> [String: Any] in
                    var value = value
                    if normalizedText(value["id"]) == nil { value["id"] = "\(id):tool:\(index)" }
                    return value
                }
            }
            guard let message = parseMessage(json) else { return }
            let (projection, index) = checkpointProjection(message)
            if let old = state.messages[id] {
                removals.formUnion(old.indexIDs)
                // A message may be revised repeatedly inside one batch. Do
                // not reinsert text/tools removed by its final revision.
                for key in old.indexIDs { upserts[key] = nil }
            }
            else { state.order.append(id) }
            state.messages[id] = projection
            changedIDs.insert(id)
            for entry in index { upserts[entry.id] = entry }
        }

        let source: TranscriptSourceCheckpoint
        let bytesRead: Int64
        if let reader {
            guard reader.snapshot == snapshot else { throw TranscriptFileReader.ReadError.changedDuringRead }
            while let record = try reader.readNext() {
                if let patch = record.value["$set"] as? [String: Any] { header(patch) }
                else if state.sessionID == nil && record.value["sessionId"] is String { header(record.value) }
                else { consume(record.value, recordID: "offset:\(record.offset)") }
            }
            guard state.sessionID != nil else { throw CheckpointError.missingHeader }
            source = try reader.finish()
            bytesRead = reader.bytesRead
        } else {
            // JSON is a replaceable snapshot, not an append log. Only a changed
            // file reaches here, and all projections share this one decode.
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CheckpointError.missingHeader }
            header(json)
            if state.sessionID == nil { state.sessionID = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
            for (index, message) in (json["messages"] as? [[String: Any]] ?? []).enumerated() {
                try Task.checkCancellation()
                consume(message, recordID: "index:\(index)")
            }
            guard try TranscriptFileSnapshot.read(at: path) == snapshot else { throw TranscriptFileReader.ReadError.changedDuringRead }
            source = .init(snapshot: snapshot, offset: snapshot.size)
            bytesRead = Int64(data.count)
        }

        var slices = original.stats.fiveMinSlices
        var stats = SessionStats()
        stats.startTime = state.startTime
        stats.endTime = state.lastUpdated
        var quick = SessionQuickStats(sessionName: TitleSanitizer.sanitize(state.summary))
        var activeModel = "Unknown"
        // Only compact metadata is replayed here, not message bodies or tool
        // payloads. Changed usage contributions update just their affected buckets.
        for id in state.order {
            try Task.checkCancellation()
            var message = state.messages[id]!
            if let time = message.timestamp {
                stats.startTime = min(stats.startTime ?? time, time)
                stats.endTime = max(stats.endTime ?? time, time)
            }
            if message.isUser {
                stats.userMessageCount += 1
                if quick.topic == nil { quick.topic = message.prompt }
                stats.lastPrompt = message.prompt.map { truncate($0, limit: 200) }
                stats.lastPromptAt = message.timestamp
            }
            if message.isAssistant {
                stats.assistantMessageCount += 1
                if let model = message.explicitModel { activeModel = model; stats.model = model }
                if let preview = message.preview { stats.lastOutputPreview = preview; stats.lastOutputPreviewAt = message.timestamp }
                if let usage = message.usage, message.timestamp != nil, usage.inputTokens + usage.cacheReadTokens > 0 {
                    stats.contextTokens = usage.inputTokens + usage.cacheReadTokens
                }
                if message.toolName != nil {
                    stats.lastToolName = message.toolName
                    stats.lastToolSummary = message.toolSummary
                    stats.lastToolDetail = message.toolDetail
                    stats.lastToolAt = message.timestamp
                }
            }
            if changedIDs.contains(id) || message.appliedModel != activeModel {
                if let old = original.messages[id], let time = old.timestamp {
                    let key = fiveMinuteKey(for: time)
                    var value = slices[key, default: DaySlice()]
                    value.subtract(old.appliedSlice)
                    slices[key] = value.isEmpty ? nil : value
                }
                message.appliedSlice = message.slice(model: activeModel)
                message.appliedModel = activeModel
                if let time = message.timestamp, !message.appliedSlice.isEmpty {
                    slices[fiveMinuteKey(for: time), default: DaySlice()].merge(message.appliedSlice)
                }
                state.messages[id] = message
            }
        }
        stats.fiveMinSlices = slices
        stats.precomputeAggregates()
        state.stats = stats
        quick.startTime = stats.startTime
        quick.model = stats.model == "Unknown" ? nil : stats.model
        quick.messageCount = stats.messageCount
        quick.userMessageCount = stats.userMessageCount
        quick.totalTokens = stats.totalTokens
        quick.lastPrompt = stats.lastPrompt
        quick.lastPromptAt = stats.lastPromptAt
        quick.lastOutputPreview = stats.lastOutputPreview
        quick.lastOutputPreviewAt = stats.lastOutputPreviewAt
        quick.lastToolName = stats.lastToolName
        quick.lastToolSummary = stats.lastToolSummary
        quick.lastToolDetail = stats.lastToolDetail
        quick.lastToolAt = stats.lastToolAt
        for (model, usage) in stats.modelBreakdown {
            if let price = GeminiPricingCatalog.builtinModels[model] {
                quick.estimatedCost += (Double(usage.inputTokens) * price.input + Double(usage.outputTokens) * price.output +
                                       Double(usage.cacheReadTokens) * price.cacheRead) / 1_000_000
            }
        }
        let entries = upserts.keys.sorted().compactMap { upserts[$0] }
        return .init(stats: stats, quickStats: quick,
                     searchIndex: incremental ? .update(upserting: entries, removing: Array(removals)) : .replaceIdentified(entries),
                     checkpoint: .init(parserRevision: Self.checkpointRevision, sources: [path: source], state: try JSONEncoder().encode(state)),
                     bytesRead: bytesRead)
    }

    private func checkpointProjection(_ message: GeminiChatMessage) -> (GeminiMessageProjection, [IdentifiedSearchIndexMessage]) {
        var projection = GeminiMessageProjection(timestamp: message.timestamp)
        var index: [IdentifiedSearchIndexMessage] = []
        func add(_ key: String, _ role: String, _ text: String?) {
            guard let text else { return }
            index.append(.init(id: "\(message.id):\(key)", message: .init(role: role, content: text, timestamp: message.timestamp)))
        }
        switch message.type {
        case "user":
            projection.prompt = cleanUserText(message.text)
            projection.isUser = projection.prompt != nil
            add("text", "user", cleanSearchText(message.text))
        case "gemini":
            projection.isAssistant = true
            projection.explicitModel = normalizedText(message.model)
            if let tokens = message.tokens {
                projection.usage = .init(inputTokens: tokens.inputTokens, outputTokens: tokens.billedOutputTokens,
                                         cacheReadTokens: tokens.cachedTokens, messageCount: 1)
            }
            projection.preview = normalizedText(message.text).map { truncate($0, limit: Self.assistantPreviewLimit) }
            add("text", "assistant", cleanSearchText(message.text))
            for tool in message.toolCalls {
                projection.tools[normalizedToolName(tool), default: 0] += 1
                add("tool:\(tool.id)", "tool", searchText(for: tool))
            }
            if let tool = message.toolCalls.last {
                if projection.preview == nil { projection.preview = truncate(toolSummary(for: tool), limit: Self.assistantPreviewLimit) }
                projection.toolName = normalizedToolName(tool)
                projection.toolSummary = toolActivitySummary(for: tool)
                projection.toolDetail = toolDetail(for: tool).map { truncate($0, limit: 400) }
            }
        case "info", "error":
            if let content = cleanSearchText(message.text) {
                add("text", "assistant", "[\(message.type == "info" ? "Info" : "Error")] \(content)")
            }
        default: break
        }
        projection.indexIDs = index.map(\.id)
        return (projection, index)
    }
}
