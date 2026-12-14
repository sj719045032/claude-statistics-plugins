import ClaudeStatisticsKit
import Foundation

private struct AntigravityRecordProjection: Codable {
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
        return DaySlice(
            totalInputTokens: usage.inputTokens,
            totalOutputTokens: usage.outputTokens,
            cacheReadTokens: usage.cacheReadTokens,
            messageCount: 1,
            toolUseCounts: tools,
            modelBreakdown: [model: usage]
        )
    }
}

private struct AntigravityCheckpointState: Codable {
    var order: [String] = []
    var records: [String: AntigravityRecordProjection] = [:]
    var stats = SessionStats()
}

extension AntigravityTranscriptParser {
    static var checkpointRevision: String { "antigravity-checkpoint-1|\(TimeZone.current.identifier)" }

    func parseCheckpoint(at path: String, checkpoint: SessionParseCheckpoint?) throws -> CheckpointedSessionUpdate? {
        try Task.checkCancellation()
        let snapshot = try TranscriptFileSnapshot.read(at: path)
        var previous = checkpoint?.parserRevision == Self.checkpointRevision ? checkpoint : nil
        if previous?.sources[path]?.snapshot == snapshot { return nil }

        var state = AntigravityCheckpointState()
        if let previousData = previous?.state,
           let decoded = try? JSONDecoder().decode(AntigravityCheckpointState.self, from: previousData) {
            state = decoded
        } else {
            previous = nil
        }

        let reader = try CheckpointedJSONLReader(path: path, checkpoint: previous?.sources[path])
        let incremental = reader.isIncremental
        if !incremental { state = AntigravityCheckpointState() }
        let original = state

        var changedIDs: Set<String> = []
        var upserts: [String: IdentifiedSearchIndexMessage] = [:]
        var removals: Set<String> = []

        guard reader.snapshot == snapshot else {
            throw TranscriptFileReader.ReadError.changedDuringRead
        }

        while let rawRecord = try reader.readNext() {
            try Task.checkCancellation()
            guard let record = parseRecord(rawRecord.value, fallbackID: "offset:\(rawRecord.offset)") else {
                continue
            }
            let (projection, indexEntries) = checkpointProjection(record)
            if let old = state.records[record.id] {
                removals.formUnion(old.indexIDs)
                for key in old.indexIDs { upserts[key] = nil }
            } else {
                state.order.append(record.id)
            }
            state.records[record.id] = projection
            changedIDs.insert(record.id)
            for entry in indexEntries { upserts[entry.id] = entry }
        }

        let source = try reader.finish()
        let bytesRead = reader.bytesRead

        var slices = original.stats.fiveMinSlices
        var stats = SessionStats()
        var quick = SessionQuickStats(
            sessionName: TitleSanitizer.sanitize(
                AntigravitySessionScanner.shared.title(forTranscriptPath: path)
                    ?? AntigravitySessionScanner.shared.agentName(forTranscriptPath: path)
            )
        )
        var activeModel = "Unknown"

        for id in state.order {
            try Task.checkCancellation()
            var record = state.records[id]!
            if let time = record.timestamp {
                stats.startTime = min(stats.startTime ?? time, time)
                stats.endTime = max(stats.endTime ?? time, time)
            }
            if record.isUser {
                stats.userMessageCount += 1
                if quick.topic == nil { quick.topic = record.prompt }
                stats.lastPrompt = record.prompt.map { truncate($0, limit: 200) }
                stats.lastPromptAt = record.timestamp
            }
            if record.isAssistant {
                stats.assistantMessageCount += 1
                if let model = record.explicitModel {
                    activeModel = model
                    stats.model = model
                }
                if let preview = record.preview {
                    stats.lastOutputPreview = preview
                    stats.lastOutputPreviewAt = record.timestamp
                }
                if let usage = record.usage, record.timestamp != nil, usage.inputTokens + usage.cacheReadTokens > 0 {
                    stats.contextTokens = usage.inputTokens + usage.cacheReadTokens
                }
                if record.toolName != nil {
                    stats.lastToolName = record.toolName
                    stats.lastToolSummary = record.toolSummary
                    stats.lastToolDetail = record.toolDetail
                    stats.lastToolAt = record.timestamp
                }
            }

            if changedIDs.contains(id) || record.appliedModel != activeModel {
                if let old = original.records[id], let time = old.timestamp {
                    let key = fiveMinuteKey(for: time)
                    var value = slices[key, default: DaySlice()]
                    value.subtract(old.appliedSlice)
                    slices[key] = value.isEmpty ? nil : value
                }
                record.appliedSlice = record.slice(model: activeModel)
                record.appliedModel = activeModel
                if let time = record.timestamp, !record.appliedSlice.isEmpty {
                    slices[fiveMinuteKey(for: time), default: DaySlice()].merge(record.appliedSlice)
                }
                state.records[id] = record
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
            if let price = AntigravityPricingCatalog.rate(for: model) {
                quick.estimatedCost += (Double(usage.inputTokens) * price.input
                    + Double(usage.outputTokens) * price.output
                    + Double(usage.cacheReadTokens) * price.cacheRead) / 1_000_000
            }
        }

        let entries = upserts.keys.sorted().compactMap { upserts[$0] }
        return CheckpointedSessionUpdate(
            stats: stats,
            quickStats: quick,
            searchIndex: incremental
                ? .update(upserting: entries, removing: Array(removals))
                : .replaceIdentified(entries),
            checkpoint: SessionParseCheckpoint(
                parserRevision: Self.checkpointRevision,
                sources: [path: source],
                state: try JSONEncoder().encode(state)
            ),
            bytesRead: bytesRead
        )
    }

    private func checkpointProjection(_ record: AntigravityRecord) -> (AntigravityRecordProjection, [IdentifiedSearchIndexMessage]) {
        var projection = AntigravityRecordProjection(timestamp: record.timestamp)
        let index = identifiedSearchMessages(for: record)

        switch record.type {
        case "USER_INPUT":
            projection.prompt = extractUserPrompt(record.content, hasMedia: record.hasMedia)
            projection.isUser = projection.prompt != nil

        case "PLANNER_RESPONSE":
            projection.isAssistant = true
            projection.explicitModel = record.model
            if record.hasTokens {
                projection.usage = ModelTokenStats(
                    inputTokens: record.inputTokens,
                    outputTokens: record.outputTokens,
                    cacheReadTokens: record.cacheReadTokens,
                    messageCount: 1
                )
            }
            projection.preview = normalizedText(record.content).map { truncate($0, limit: Self.assistantPreviewLimit) }
            for tool in record.toolCalls {
                projection.tools[normalizedToolName(tool), default: 0] += 1
            }
            if let tool = record.toolCalls.last {
                if projection.preview == nil {
                    projection.preview = truncate(toolSummary(for: tool), limit: Self.assistantPreviewLimit)
                }
                projection.toolName = normalizedToolName(tool)
                projection.toolSummary = toolActivitySummary(for: tool)
                projection.toolDetail = toolDetail(for: tool).map { truncate($0, limit: 400) }
            }

        default:
            break
        }

        projection.indexIDs = index.map(\.id)
        return (projection, index)
    }
}
