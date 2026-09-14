import Foundation
import CryptoKit
import ClaudeStatisticsKit

final class CodexTranscriptParser {
    static let shared = CodexTranscriptParser()
    private static let assistantPreviewLimit = 4000

    private init() {}

    func parseSessionQuick(at path: String) -> SessionQuickStats {
        var quick = SessionQuickStats()
        var userCount = 0
        var assistantCount = 0
        var latestUsage: UsageSnapshot?
        var forkedUsage = UsageTotals()
        let scope = readEventScope(at: path)

        for event in scope.events {
            if quick.startTime == nil, let timestamp = event.timestamp {
                quick.startTime = timestamp
            }

            switch event.type {
            case "turn_context":
                if let model = event.payload["model"] as? String, !model.isEmpty {
                    quick.model = model
                }

            case "response_item":
                guard let payloadType = event.payload["type"] as? String else { continue }
                if payloadType == "message" {
                    let role = event.payload["role"] as? String
                    if role == "user", let text = extractMessageText(from: event.payload), let cleaned = cleanUserText(text) {
                        userCount += 1
                        if quick.topic == nil { quick.topic = cleaned }
                        quick.lastPrompt = truncate(cleaned, limit: 200)
                        quick.lastPromptAt = event.timestamp
                    } else if role == "assistant" {
                        assistantCount += 1
                        if let text = extractMessageText(from: event.payload) {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                let truncated = truncate(trimmed, limit: Self.assistantPreviewLimit)
                                if isCodexCommentary(payload: event.payload) {
                                    quick.latestProgressNote = truncated
                                    quick.latestProgressNoteAt = event.timestamp
                                } else {
                                    quick.lastOutputPreview = truncated
                                    quick.lastOutputPreviewAt = event.timestamp
                                }
                            }
                        }
                    }
                } else if payloadType == "function_call" {
                    let rawName = (event.payload["name"] as? String) ?? "tool"
                    let arguments = (event.payload["arguments"] as? String) ?? ""
                    let descriptor = toolDescriptor(name: rawName, arguments: arguments)
                    quick.lastToolName = descriptor.toolName
                    quick.lastToolSummary = toolActivitySummary(for: descriptor)
                    quick.lastToolDetail = descriptor.detail.map { truncate($0, limit: 400) }
                    quick.lastToolAt = event.timestamp
                }

            case "event_msg":
                if isCodexAgentCommentary(payload: event.payload),
                   let text = commentaryText(from: event.payload) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        quick.latestProgressNote = truncate(trimmed, limit: Self.assistantPreviewLimit)
                        quick.latestProgressNoteAt = event.timestamp
                    }
                }
                if let usage = tokenUsage(from: event.payload) {
                    if scope.usesPerRequestTokenUsage {
                        forkedUsage.add(usage.last)
                    } else {
                        latestUsage = usage.total
                    }
                    let lastContext = usage.last.inputTokens + usage.last.cachedInputTokens
                    if lastContext > 0 {
                        quick.totalTokens = scope.usesPerRequestTokenUsage
                            ? forkedUsage.totalTokens
                            : usage.total.totalTokens
                    }
                }

            default:
                continue
            }
        }

        quick.userMessageCount = userCount
        quick.messageCount = userCount + assistantCount
        let finalUsage = scope.usesPerRequestTokenUsage
            ? forkedUsage.nonEmpty
            : latestUsage.map(UsageTotals.init)
        quick.totalTokens = finalUsage?.totalTokens ?? quick.totalTokens
        if let finalUsage, let model = quick.model {
            quick.estimatedCost = CodexCostEstimator.estimate(
                model: model,
                inputTokens: finalUsage.inputTokens,
                outputTokens: finalUsage.outputTokens,
                cacheCreation5mTokens: 0,
                cacheCreation1hTokens: 0,
                cacheCreationTotalTokens: 0,
                cacheReadTokens: finalUsage.cachedInputTokens
            )
        }
        if let note = quick.latestProgressNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            DiagnosticLogger.shared.verbose("Codex quick commentary latest session=\((path as NSString).lastPathComponent) len=\(note.count)")
        }
        return quick
    }

    func parseSession(at path: String) -> SessionStats {
        var stats = SessionStats()
        var activeModel = "Unknown"
        var previousTotalUsage: UsageSnapshot?
        var userMessageTimes: [Date] = []
        var toolUseTimes: [(Date, String)] = []
        let scope = readEventScope(at: path)

        for event in scope.events {
            if let timestamp = event.timestamp {
                if stats.startTime == nil || timestamp < stats.startTime! { stats.startTime = timestamp }
                if stats.endTime == nil || timestamp > stats.endTime! { stats.endTime = timestamp }
            }

            switch event.type {
            case "turn_context":
                if let model = event.payload["model"] as? String, !model.isEmpty {
                    activeModel = model
                    stats.model = model
                }

            case "response_item":
                guard let payloadType = event.payload["type"] as? String else { continue }

                if payloadType == "message" {
                    let role = event.payload["role"] as? String
                    if role == "user", let text = extractMessageText(from: event.payload), let cleaned = cleanUserText(text) {
                        stats.userMessageCount += 1
                        stats.lastPrompt = truncate(cleaned, limit: 200)
                        stats.lastPromptAt = event.timestamp
                        if let timestamp = event.timestamp {
                            userMessageTimes.append(fiveMinuteKey(for: timestamp))
                        }
                    } else if role == "assistant" {
                        stats.assistantMessageCount += 1
                        if let text = extractMessageText(from: event.payload) {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                let truncated = truncate(trimmed, limit: Self.assistantPreviewLimit)
                                if isCodexCommentary(payload: event.payload) {
                                    stats.latestProgressNote = truncated
                                    stats.latestProgressNoteAt = event.timestamp
                                } else {
                                    stats.lastOutputPreview = truncated
                                    stats.lastOutputPreviewAt = event.timestamp
                                }
                            }
                        }
                    }
                } else if payloadType == "function_call",
                          let rawName = event.payload["name"] as? String,
                          let timestamp = event.timestamp {
                    let arguments = (event.payload["arguments"] as? String) ?? ""
                    let descriptor = toolDescriptor(name: rawName, arguments: arguments)
                    stats.lastToolName = descriptor.toolName
                    stats.lastToolSummary = toolActivitySummary(for: descriptor)
                    stats.lastToolDetail = descriptor.detail.map { truncate($0, limit: 400) }
                    stats.lastToolAt = timestamp
                    toolUseTimes.append((fiveMinuteKey(for: timestamp), descriptor.toolName))
                }

            case "event_msg":
                if isCodexAgentCommentary(payload: event.payload),
                   let text = commentaryText(from: event.payload) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        stats.latestProgressNote = truncate(trimmed, limit: Self.assistantPreviewLimit)
                        stats.latestProgressNoteAt = event.timestamp
                    }
                }
                guard let usage = tokenUsage(from: event.payload) else { continue }

                let contextTokens = usage.last.inputTokens + usage.last.cachedInputTokens
                if contextTokens > 0 {
                    stats.contextTokens = contextTokens
                }

                let delta: UsageSnapshot
                if scope.usesPerRequestTokenUsage {
                    delta = usage.last
                } else {
                    delta = usage.total.delta(from: previousTotalUsage)
                    previousTotalUsage = usage.total
                }

                guard delta.totalTokens > 0, let timestamp = event.timestamp else { continue }

                let sliceKey = fiveMinuteKey(for: timestamp)
                var slice = stats.fiveMinSlices[sliceKey] ?? DaySlice()
                slice.totalInputTokens += delta.inputTokens
                slice.totalOutputTokens += delta.outputTokens
                slice.cacheReadTokens += delta.cachedInputTokens
                slice.messageCount += 1

                var modelStats = slice.modelBreakdown[activeModel, default: ModelTokenStats()]
                modelStats.inputTokens += delta.inputTokens
                modelStats.outputTokens += delta.outputTokens
                modelStats.cacheReadTokens += delta.cachedInputTokens
                modelStats.messageCount += 1
                slice.modelBreakdown[activeModel] = modelStats
                stats.fiveMinSlices[sliceKey] = slice

            default:
                continue
            }
        }

        for time in userMessageTimes {
            stats.fiveMinSlices[time, default: DaySlice()].messageCount += 1
        }

        for (time, toolName) in toolUseTimes {
            stats.fiveMinSlices[time, default: DaySlice()].toolUseCounts[toolName, default: 0] += 1
        }

        if let note = stats.latestProgressNote?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            DiagnosticLogger.shared.verbose("Codex full commentary latest session=\((path as NSString).lastPathComponent) len=\(note.count)")
        }
        stats.precomputeAggregates()
        return stats
    }

    func parseSessionIncremental(
        fromData data: Data,
        fromOffset: Int64,
        existingStats: SessionStats,
        path: String
    ) -> IncrementalParseResult? {
        let offset = Int(fromOffset)
        guard offset > 0, offset < data.count else { return nil }

        var stats = existingStats
        var activeModel = stats.model
        var userMessageTimes: [Date] = []
        var toolUseTimes: [(Date, String)] = []

        let tail = data[data.index(data.startIndex, offsetBy: offset)...]
        let content = String(decoding: tail, as: UTF8.self)

        for line in content.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let lineData = trimmed.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = json["type"] as? String else { continue }

            let payload = json["payload"] as? [String: Any] ?? [:]
            let timestamp = TranscriptParserCommons.parseISOTimestamp(json["timestamp"] as? String)

            if let ts = timestamp {
                if stats.endTime == nil || ts > stats.endTime! { stats.endTime = ts }
            }

            switch type {
            case "turn_context":
                if let model = payload["model"] as? String, !model.isEmpty {
                    activeModel = model
                    stats.model = model
                }

            case "response_item":
                guard let payloadType = payload["type"] as? String else { continue }
                if payloadType == "message" {
                    let role = payload["role"] as? String
                    if role == "user", let text = extractMessageText(from: payload), let cleaned = cleanUserText(text) {
                        stats.userMessageCount += 1
                        stats.lastPrompt = truncate(cleaned, limit: 200)
                        stats.lastPromptAt = timestamp
                        if let ts = timestamp { userMessageTimes.append(fiveMinuteKey(for: ts)) }
                    } else if role == "assistant" {
                        stats.assistantMessageCount += 1
                        if let text = extractMessageText(from: payload) {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                let truncated = truncate(trimmed, limit: Self.assistantPreviewLimit)
                                if isCodexCommentary(payload: payload) {
                                    stats.latestProgressNote = truncated
                                    stats.latestProgressNoteAt = timestamp
                                } else {
                                    stats.lastOutputPreview = truncated
                                    stats.lastOutputPreviewAt = timestamp
                                }
                            }
                        }
                    }
                } else if payloadType == "function_call",
                          let rawName = payload["name"] as? String,
                          let ts = timestamp {
                    let arguments = (payload["arguments"] as? String) ?? ""
                    let descriptor = toolDescriptor(name: rawName, arguments: arguments)
                    stats.lastToolName = descriptor.toolName
                    stats.lastToolSummary = toolActivitySummary(for: descriptor)
                    stats.lastToolDetail = descriptor.detail.map { truncate($0, limit: 400) }
                    stats.lastToolAt = ts
                    toolUseTimes.append((fiveMinuteKey(for: ts), descriptor.toolName))
                }

            case "event_msg":
                if isCodexAgentCommentary(payload: payload),
                   let text = commentaryText(from: payload) {
                    let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty {
                        stats.latestProgressNote = truncate(t, limit: Self.assistantPreviewLimit)
                        stats.latestProgressNoteAt = timestamp
                    }
                }
                // Use last_token_usage (per-request delta) directly for incremental
                guard let info = payload["info"] as? [String: Any],
                      let lastUsage = info["last_token_usage"] as? [String: Any],
                      let delta = UsageSnapshot(json: lastUsage),
                      delta.totalTokens > 0,
                      let ts = timestamp else { continue }

                let contextTokens = delta.inputTokens + delta.cachedInputTokens
                if contextTokens > 0 { stats.contextTokens = contextTokens }

                let sliceKey = fiveMinuteKey(for: ts)
                var slice = stats.fiveMinSlices[sliceKey] ?? DaySlice()
                slice.totalInputTokens += delta.inputTokens
                slice.totalOutputTokens += delta.outputTokens
                slice.cacheReadTokens += delta.cachedInputTokens
                slice.messageCount += 1
                var ms = slice.modelBreakdown[activeModel, default: ModelTokenStats()]
                ms.inputTokens += delta.inputTokens
                ms.outputTokens += delta.outputTokens
                ms.cacheReadTokens += delta.cachedInputTokens
                ms.messageCount += 1
                slice.modelBreakdown[activeModel] = ms
                stats.fiveMinSlices[sliceKey] = slice

            default:
                continue
            }
        }

        for time in userMessageTimes {
            stats.fiveMinSlices[time, default: DaySlice()].messageCount += 1
        }
        for (time, toolName) in toolUseTimes {
            stats.fiveMinSlices[time, default: DaySlice()].toolUseCounts[toolName, default: 0] += 1
        }

        stats.precomputeAggregates()
        return IncrementalParseResult(stats: stats, newOffset: Int64(data.count))
    }

    func parseMessages(at path: String) -> [TranscriptDisplayMessage] {
        var messages: [TranscriptDisplayMessage] = []
        var toolMessageIndices: [String: Int] = [:]
        var toolResults: [String: String] = [:]

        for (eventIndex, record) in readEventScope(at: path).records.enumerated() {
            autoreleasepool {
                for row in transcriptRows(for: record.event, eventIndex: eventIndex,
                                          recordOffset: record.range.offset, transcriptPath: path) {
                    switch row {
                    case .message(let message):
                        messages.append(Self.stamped(message, id: "msg-\(messages.count)"))
                    case .tool(let callId, let message):
                        toolMessageIndices[callId] = messages.count
                        messages.append(message)
                    case .result(let callId, let text):
                        toolResults[callId] = text
                    }
                }
            }
        }

        for (callId, result) in toolResults {
            guard let index = toolMessageIndices[callId], messages.indices.contains(index) else { continue }
            messages[index] = Self.attaching(result, to: messages[index])
        }

        return messages
    }

    /// What one event contributes to the transcript before rows are linked.
    /// `parseMessages`, the outline pass and page materialization all use it,
    /// so a page is exactly the row the whole-file parse produces.
    /// `recordOffset` backs the id of a `function_call` without a `call_id`:
    /// positional rather than random, so every pass agrees on it.
    private func transcriptRows(for event: Event, eventIndex: Int, recordOffset: Int64,
                                transcriptPath: String) -> [CodexTranscriptRow] {
        switch event.type {
        case "response_item":
            guard let payloadType = event.payload["type"] as? String else { return [] }

            if payloadType == "message" {
                let role = event.payload["role"] as? String
                let imagePaths = extractImagePaths(from: event.payload, transcriptPath: transcriptPath, eventIndex: eventIndex)
                if role == "user" {
                    let cleaned = extractMessageText(from: event.payload).flatMap(cleanUserText)
                    guard cleaned != nil || !imagePaths.isEmpty else { return [] }
                    return [.message(TranscriptDisplayMessage(
                        id: "",
                        role: "user",
                        text: cleaned ?? "",
                        timestamp: event.timestamp,
                        imagePaths: imagePaths
                    ))]
                } else if role == "assistant", let text = extractMessageText(from: event.payload) {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return [] }
                    return [.message(TranscriptDisplayMessage(
                        id: "",
                        role: "assistant",
                        text: trimmed,
                        timestamp: event.timestamp
                    ))]
                }
                return []
            } else if payloadType == "function_call" {
                let callId = (event.payload["call_id"] as? String) ?? "at-\(recordOffset)"
                let rawName = (event.payload["name"] as? String) ?? "tool"
                let arguments = (event.payload["arguments"] as? String) ?? ""
                let descriptor = toolDescriptor(name: rawName, arguments: arguments)

                var message = TranscriptDisplayMessage(
                    id: "tool-\(callId)",
                    role: "tool",
                    text: descriptor.summary,
                    timestamp: event.timestamp,
                    toolName: descriptor.toolName,
                    toolDetail: descriptor.detail
                )
                message.editOldString = descriptor.oldString
                message.editNewString = descriptor.newString
                return [.tool(callId: callId, message)]
            } else if payloadType == "function_call_output",
                      let callId = event.payload["call_id"] as? String,
                      let output = event.payload["output"] as? String,
                      !output.isEmpty {
                return [.result(callId: callId, text: output)]
            }
            return []

        case "event_msg":
            guard let callId = event.payload["call_id"] as? String else { return [] }
            if let aggregated = event.payload["aggregated_output"] as? String, !aggregated.isEmpty {
                return [.result(callId: callId, text: aggregated)]
            }
            if let output = event.payload["output"] as? String, !output.isEmpty {
                return [.result(callId: callId, text: output)]
            }
            return []

        default:
            return []
        }
    }

    private static func stamped(_ message: TranscriptDisplayMessage, id: String) -> TranscriptDisplayMessage {
        var copy = TranscriptDisplayMessage(
            id: id, role: message.role, text: message.text, timestamp: message.timestamp,
            toolName: message.toolName, toolDetail: message.toolDetail, imagePaths: message.imagePaths
        )
        copy.editOldString = message.editOldString
        copy.editNewString = message.editNewString
        return copy
    }

    /// A tool row shows its call's own detail followed by its result.
    private static func attaching(_ result: String, to message: TranscriptDisplayMessage) -> TranscriptDisplayMessage {
        var copy = message
        if let detail = copy.toolDetail, !detail.isEmpty {
            copy.toolDetail = "\(detail)\n\n\(result)"
        } else {
            copy.toolDetail = result
        }
        return copy
    }

    // MARK: - Bounded transcript detail

    /// One streaming pass over the rollout's scope emitting row identity and
    /// the bytes each row came from. `token` carries the row's event index,
    /// which names cached inline images; a page cannot recover it from the
    /// record alone.
    func loadTranscriptOutline(at path: String) throws -> TranscriptOutline {
        let before = try TranscriptFileSnapshot.read(at: path)
        var entries: [TranscriptOutlineEntry] = []
        var toolEntryIndices: [String: Int] = [:]
        var resultRanges: [String: TranscriptByteRange] = [:]

        for (eventIndex, record) in readEventScope(at: path).records.enumerated() {
            try Task.checkCancellation()
            autoreleasepool {
                for row in transcriptRows(for: record.event, eventIndex: eventIndex,
                                          recordOffset: record.range.offset, transcriptPath: path) {
                    let locator = TranscriptRecordLocator(source: path, ranges: [record.range])
                    switch row {
                    case .message(let message):
                        entries.append(TranscriptOutlineEntry(
                            id: "msg-\(entries.count)", role: message.role, timestamp: message.timestamp,
                            locator: locator, token: String(eventIndex)
                        ))
                    case .tool(let callId, let message):
                        toolEntryIndices[callId] = entries.count
                        entries.append(TranscriptOutlineEntry(
                            id: message.id, role: "tool", toolName: message.toolName, timestamp: message.timestamp,
                            locator: locator, token: String(eventIndex)
                        ))
                    case .result(let callId, _):
                        // The whole-file parse lets the last result win.
                        resultRanges[callId] = record.range
                    }
                }
            }
        }

        for (callId, range) in resultRanges {
            guard let index = toolEntryIndices[callId] else { continue }
            let old = entries[index]
            entries[index] = TranscriptOutlineEntry(
                id: old.id, role: old.role, toolName: old.toolName, timestamp: old.timestamp,
                locator: TranscriptRecordLocator(source: path, ranges: old.locator.ranges + [range]),
                token: old.token
            )
        }

        let after = try TranscriptFileSnapshot.read(at: path)
        guard after.hasSameIdentity(as: before), after.size >= before.size else {
            throw TranscriptFileReader.ReadError.changedDuringRead
        }
        return TranscriptOutline(entries: entries, sources: [path: try .coveringWholeFile(before, at: path)])
    }

    /// Rebuild exactly these rows from exactly their records.
    func loadTranscriptPage(at path: String, entries: [TranscriptOutlineEntry]) throws -> [TranscriptDisplayMessage] {
        guard !entries.isEmpty else { return [] }
        let reader = try TranscriptRecordReader(path: path)
        defer { reader.close() }
        var messages: [TranscriptDisplayMessage] = []
        messages.reserveCapacity(entries.count)

        for entry in entries {
            try Task.checkCancellation()
            guard let callRange = entry.locator.ranges.first,
                  let callData = try reader.read(callRange) else { continue }
            let eventIndex = entry.token.flatMap(Int.init) ?? 0
            var rebuilt: TranscriptDisplayMessage?
            var resultText: String?
            let resultRange = entry.role == "tool" && entry.locator.ranges.count > 1 ? entry.locator.ranges.last : nil
            let resultData = try resultRange.flatMap { try reader.read($0) }

            autoreleasepool {
                guard let event = Self.decodeEvent(callData) else { return }
                for row in transcriptRows(for: event, eventIndex: eventIndex,
                                          recordOffset: callRange.offset, transcriptPath: path) {
                    if case .message(let message) = row, entry.role != "tool" {
                        rebuilt = Self.stamped(message, id: entry.id)
                        break
                    }
                    if case .tool(_, let message) = row, message.id == entry.id {
                        rebuilt = message
                        break
                    }
                }
                guard let resultRange, let resultData, let resultEvent = Self.decodeEvent(resultData) else { return }
                let callId = String(entry.id.dropFirst("tool-".count))
                for row in transcriptRows(for: resultEvent, eventIndex: eventIndex,
                                          recordOffset: resultRange.offset, transcriptPath: path) {
                    if case .result(let id, let text) = row, id == callId { resultText = text }
                }
            }

            guard var message = rebuilt else { continue }
            if let resultText { message = Self.attaching(resultText, to: message) }
            messages.append(message)
        }
        return messages
    }

    /// Lightweight transcript extraction for FTS indexing. This intentionally
    /// avoids UI transcript assembly and full tool result stitching.
    func parseSearchIndexMessages(at path: String) -> [SearchIndexMessage] {
        var messages: [SearchIndexMessage] = []
        var toolResults: [String: (content: String, timestamp: Date?)] = [:]

        for event in readEventScope(at: path).events {
            switch event.type {
            case "response_item":
                guard let payloadType = event.payload["type"] as? String else { continue }

                if payloadType == "message" {
                    guard let role = event.payload["role"] as? String,
                          role == "user" || role == "assistant",
                          let text = extractMessageText(from: event.payload),
                          let content = cleanSearchText(text) else { continue }
                    messages.append(SearchIndexMessage(role: role, content: content, timestamp: event.timestamp))
                } else if payloadType == "function_call" {
                    let rawName = (event.payload["name"] as? String) ?? "tool"
                    let arguments = (event.payload["arguments"] as? String) ?? ""
                    guard let content = searchTextForTool(name: rawName, arguments: arguments) else { continue }
                    messages.append(SearchIndexMessage(role: "tool", content: content, timestamp: event.timestamp))
                } else if payloadType == "function_call_output",
                          let callId = event.payload["call_id"] as? String,
                          let output = event.payload["output"] as? String,
                          let content = cleanSearchText(String(output.prefix(500))) {
                    toolResults[callId] = (content, event.timestamp)
                }

            case "event_msg":
                guard let callId = event.payload["call_id"] as? String else { continue }
                let output = (event.payload["aggregated_output"] as? String) ?? (event.payload["output"] as? String)
                guard let output,
                      let content = cleanSearchText(String(output.prefix(500))) else { continue }
                toolResults[callId] = (content, event.timestamp)

            default:
                continue
            }
        }

        for result in toolResults.values {
            messages.append(SearchIndexMessage(role: "tool", content: result.content, timestamp: result.timestamp))
        }

        return messages
    }

    func parseTrendData(from filePath: String, granularity: TrendGranularity) -> [TrendDataPoint] {
        var buckets: [Date: (tokens: Int, cost: Double)] = [:]
        var activeModel = "Unknown"
        var previousTotalUsage: UsageSnapshot?
        let scope = readEventScope(at: filePath)

        for event in scope.events {
            switch event.type {
            case "turn_context":
                if let model = event.payload["model"] as? String, !model.isEmpty {
                    activeModel = model
                }

            case "event_msg":
                guard let usage = tokenUsage(from: event.payload),
                      let timestamp = event.timestamp else {
                    continue
                }

                let delta: UsageSnapshot
                if scope.usesPerRequestTokenUsage {
                    delta = usage.last
                } else {
                    delta = usage.total.delta(from: previousTotalUsage)
                    previousTotalUsage = usage.total
                }
                guard delta.totalTokens > 0 else { continue }

                let bucket = granularity.bucketStart(for: timestamp)
                var existing = buckets[bucket, default: (tokens: 0, cost: 0)]
                existing.tokens += delta.totalTokens
                existing.cost += CodexCostEstimator.estimate(
                    model: activeModel,
                    inputTokens: delta.inputTokens,
                    outputTokens: delta.outputTokens,
                    cacheCreation5mTokens: 0,
                    cacheCreation1hTokens: 0,
                    cacheCreationTotalTokens: 0,
                    cacheReadTokens: delta.cachedInputTokens
                )
                buckets[bucket] = existing

            default:
                continue
            }
        }

        var cumulativeTokens = 0
        var cumulativeCost = 0.0
        return buckets.sorted { $0.key < $1.key }.map { time, bucket in
            cumulativeTokens += bucket.tokens
            cumulativeCost += bucket.cost
            return TrendDataPoint(time: time, tokens: cumulativeTokens, cost: cumulativeCost)
        }
    }

    /// Streams a rollout's records with the bytes each came from. Memory is
    /// bounded by the largest record and whatever the caller retains — the
    /// previous form materialized the whole file three times over (a `Data`, a
    /// `String`, a `[String]` of every line) before decoding every line into a
    /// retained `[Event]`, which for a hundreds-of-megabyte rollout is gigabytes
    /// of peak footprint.
    private func readEventRecords(at path: String) -> AnySequence<EventRecord> {
        AnySequence { () -> AnyIterator<EventRecord> in
            guard let reader = try? TranscriptFileReader(path: path, includeFinalLine: true) else {
                return AnyIterator { nil }
            }
            return AnyIterator {
                while true {
                    // `JSONSerialization` hands back autoreleased Foundation
                    // objects. Without a pool per record they accumulate for
                    // the whole rollout, which is most of the peak footprint —
                    // the retained payloads survive the drain, the parse
                    // garbage does not.
                    var decoded: EventRecord?
                    var reachedEnd = false
                    autoreleasepool {
                        guard let record = try? reader.readNext() else {
                            reachedEnd = true
                            return
                        }
                        let end = reader.nextOffset
                        let start = end - Int64(record.count) - (reader.lastRecordWasTerminated ? 1 : 0)
                        guard let event = Self.decodeEvent(record) else { return }
                        decoded = EventRecord(event: event,
                                              range: TranscriptByteRange(offset: start, length: Int64(record.count)))
                    }
                    if reachedEnd { return nil }
                    if let decoded { return decoded }
                }
            }
        }
    }

    private func readEvents(at path: String) -> AnySequence<Event> {
        AnySequence(readEventRecords(at: path).lazy.map(\.event))
    }

    private static func decodeEvent(_ record: Data) -> Event? {
        guard !record.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: record) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        let payload = json["payload"] as? [String: Any] ?? [:]
        let timestamp = TranscriptParserCommons.parseISOTimestamp(json["timestamp"] as? String)
        return Event(type: type, timestamp: timestamp, payload: payload)
    }

    /// Forked Codex subagents persist the parent's completed rollout as an
    /// initial context prefix. That prefix is useful to the model, but it is
    /// not activity performed by the child and must not appear in the child's
    /// transcript, search index, token totals, or cost.
    ///
    /// Direct (older) subagent rollouts do not have `forked_from_id` and are
    /// already child-only, so they pass through unchanged. In forked rollouts,
    /// the first inter-agent `NEW_TASK` message is the stable ownership marker.
    /// Start at its immediately preceding `task_started` event so the child's
    /// `turn_context` (and therefore model attribution) remains available.
    /// `session_meta` is the rollout's first record; this reads a bounded head
    /// rather than the whole file to find it.
    private static let scopeHeadRecords = 32

    private func readEventScope(at path: String) -> EventScope {
        let head = Array(readEvents(at: path).prefix(Self.scopeHeadRecords))
        guard let sessionMeta = head.first(where: { $0.type == "session_meta" }),
              (sessionMeta.payload["thread_source"] as? String) == "subagent",
              let forkedFromID = sessionMeta.payload["forked_from_id"] as? String,
              !forkedFromID.isEmpty else {
            return EventScope(records: readEventRecords(at: path), usesPerRequestTokenUsage: false)
        }

        return EventScope(records: forkedChildRecords(at: path), usesPerRequestTokenUsage: true)
    }

    /// The child's own events: everything from the last `task_started` before
    /// the first `NEW_TASK` marker, or from the marker itself when the rollout
    /// has none. Nothing is emitted until the marker is found, so a child
    /// scanned between file creation and task delivery yields no events and the
    /// watcher reparses once `NEW_TASK` is appended.
    ///
    /// Retains only the events since the last `task_started` — never more than
    /// the scope it is about to emit.
    private func forkedChildRecords(at path: String) -> AnySequence<EventRecord> {
        AnySequence { [self] () -> AnyIterator<EventRecord> in
            let upstream = readEventRecords(at: path).makeIterator()
            var sinceTaskStarted: [EventRecord] = []
            var sawTaskStarted = false
            var reachedMarker = false
            var flush: [EventRecord] = []
            var flushIndex = 0

            return AnyIterator {
                while true {
                    if flushIndex < flush.count {
                        defer { flushIndex += 1 }
                        return flush[flushIndex]
                    }
                    guard let record = upstream.next() else { return nil }
                    if reachedMarker { return record }

                    if self.isTaskStarted(record.event) {
                        sawTaskStarted = true
                        sinceTaskStarted = [record]
                        continue
                    }
                    if sawTaskStarted { sinceTaskStarted.append(record) }
                    if self.isNewSubagentTask(record.event) {
                        reachedMarker = true
                        flush = sawTaskStarted ? sinceTaskStarted : [record]
                        flushIndex = 0
                        sinceTaskStarted = []
                    }
                }
            }
        }
    }

    private func isNewSubagentTask(_ event: Event) -> Bool {
        guard event.type == "response_item",
              (event.payload["type"] as? String) == "agent_message",
              let text = extractMessageText(from: event.payload) else {
            return false
        }
        return text.components(separatedBy: .newlines).contains("Message Type: NEW_TASK")
    }

    private func isTaskStarted(_ event: Event) -> Bool {
        event.type == "event_msg" && (event.payload["type"] as? String) == "task_started"
    }

    private func extractMessageText(from payload: [String: Any]) -> String? {
        if let content = payload["content"] as? [[String: Any]] {
            let texts = content.compactMap { item -> String? in
                if let text = item["text"] as? String, !text.isEmpty {
                    return text
                }
                return nil
            }
            if !texts.isEmpty { return texts.joined(separator: "\n") }
        }
        return payload["text"] as? String
    }

    private func commentaryText(from payload: [String: Any]) -> String? {
        if let message = payload["message"] as? String, !message.isEmpty {
            return message
        }
        return extractMessageText(from: payload)
    }

    private func isCodexCommentary(payload: [String: Any]) -> Bool {
        guard (payload["role"] as? String) == "assistant" else { return false }
        return (payload["phase"] as? String) == "commentary"
    }

    private func isCodexAgentCommentary(payload: [String: Any]) -> Bool {
        guard (payload["type"] as? String) == "agent_message" else { return false }
        return (payload["phase"] as? String) == "commentary"
    }

    private func cleanUserText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if isInjectedInstructionEnvelope(trimmed) {
            return nil
        }

        let firstLine = trimmed
            .components(separatedBy: .newlines)
            .compactMap(cleanUserTextLine)
            .first

        guard let firstLine, !firstLine.isEmpty else { return nil }
        return TitleSanitizer.sanitize(firstLine)
    }

    private func cleanSearchText(_ text: String) -> String? {
        TranscriptParserCommons.searchTextClean(text, envelopeCheck: isInjectedInstructionEnvelope)
    }

    private func isInjectedInstructionEnvelope(_ text: String) -> Bool {
        text.hasPrefix("<environment_context>")
            || text.hasPrefix("<permissions instructions>")
            || text.hasPrefix("# AGENTS.md instructions for ")
            || text.hasPrefix("<INSTRUCTIONS>")
    }

    private func cleanUserTextLine(_ rawLine: String) -> String? {
        var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return nil }

        if line.hasPrefix("<image name=")
            || line == "</image>"
            || line == "<environment_context>"
            || line == "</environment_context>"
            || line == "<permissions instructions>"
            || line == "</permissions instructions>"
            || line == "<INSTRUCTIONS>"
            || line == "</INSTRUCTIONS>"
            || line.hasPrefix("# AGENTS.md instructions for ") {
            return nil
        }

        line = line.replacingOccurrences(
            of: #"\[Image #\d+\]"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)

        if line.hasPrefix("# ") {
            line.removeFirst(2)
            line = line.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return line.isEmpty ? nil : line
    }

    private func extractImagePaths(from payload: [String: Any], transcriptPath: String, eventIndex: Int) -> [String] {
        var imagePaths: [String] = []

        appendImageEntries(payload["images"], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: 0)
        appendImageEntries(payload["local_images"], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: 10_000)

        if let content = payload["content"] as? [[String: Any]] {
            for (contentIndex, item) in content.enumerated() {
                let imageIndexBase = 20_000 + contentIndex * 100
                appendImageEntries(item["images"], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase)
                appendImageEntries(item["local_images"], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase + 20)

                for key in ["path", "filePath", "file_path", "url", "image", "image_url"] {
                    appendImageEntries(item[key], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase + 40)
                }

                if let source = item["source"] as? [String: Any] {
                    appendImageEntries(source, to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase + 60)
                }
            }
        }

        return imagePaths
    }

    private func appendImageEntries(
        _ rawValue: Any?,
        to imagePaths: inout [String],
        transcriptPath: String,
        eventIndex: Int,
        imageIndexBase: Int
    ) {
        guard let rawValue else { return }

        if let values = rawValue as? [Any] {
            for (offset, value) in values.enumerated() {
                appendImageEntries(value, to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase + offset)
            }
            return
        }

        if let dictionary = rawValue as? [String: Any] {
            for key in ["path", "filePath", "file_path", "url", "image", "image_url", "data"] {
                appendImageEntries(dictionary[key], to: &imagePaths, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndexBase: imageIndexBase)
            }
            return
        }

        guard let value = rawValue as? String,
              let path = imagePath(from: value, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndex: imageIndexBase),
              !imagePaths.contains(path) else {
            return
        }
        imagePaths.append(path)
    }

    private func imagePath(from value: String, transcriptPath: String, eventIndex: Int, imageIndex: Int) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("data:image/") {
            return cachedDataImagePath(from: trimmed, transcriptPath: transcriptPath, eventIndex: eventIndex, imageIndex: imageIndex)
        }

        let expanded: String
        if trimmed.hasPrefix("file://"), let url = URL(string: trimmed) {
            expanded = url.path
        } else if trimmed.hasPrefix("~/") {
            expanded = (NSHomeDirectory() as NSString).appendingPathComponent(String(trimmed.dropFirst(2)))
        } else {
            expanded = trimmed
        }

        guard FileManager.default.fileExists(atPath: expanded) else { return nil }
        return cachedLocalImagePath(from: expanded, transcriptPath: transcriptPath)
    }

    private func cachedDataImagePath(from dataURL: String, transcriptPath: String, eventIndex: Int, imageIndex: Int) -> String? {
        guard let commaIndex = dataURL.firstIndex(of: ",") else { return nil }
        let header = String(dataURL[..<commaIndex]).lowercased()
        guard header.contains(";base64") else { return nil }

        let base64 = String(dataURL[dataURL.index(after: commaIndex)...])
        guard let data = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else { return nil }

        let fileExtension = imageFileExtension(fromDataURLHeader: header)
        guard let directory = imageCacheDirectory(for: transcriptPath) else { return nil }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let filename = "\(digest).\(fileExtension)"
        let path = (directory as NSString).appendingPathComponent(filename)

        if !FileManager.default.fileExists(atPath: path) {
            do {
                try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            } catch {
                DiagnosticLogger.shared.verbose("Codex image cache write failed path=\(path) error=\(error.localizedDescription)")
                return nil
            }
        }

        return path
    }

    private func cachedLocalImagePath(from sourcePath: String, transcriptPath: String) -> String? {
        guard let data = FileManager.default.contents(atPath: sourcePath) else { return nil }
        let fileExtension = imageFileExtension(fromPath: sourcePath)
        guard let directory = imageCacheDirectory(for: transcriptPath) else { return nil }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let path = (directory as NSString).appendingPathComponent("\(digest).\(fileExtension)")
        if FileManager.default.fileExists(atPath: path) {
            return path
        }

        do {
            try data.write(to: URL(fileURLWithPath: path), options: [.atomic])
            return path
        } catch {
            DiagnosticLogger.shared.verbose("Codex local image cache write failed path=\(path) error=\(error.localizedDescription)")
            return sourcePath
        }
    }

    private func imageCacheDirectory(for transcriptPath: String) -> String? {
        let root = AppRuntimePaths.ensureRootDirectory() ?? AppRuntimePaths.rootDirectory
        let transcriptName = ((transcriptPath as NSString).lastPathComponent as NSString).deletingPathExtension
        let safeName = sanitizedFilename(transcriptName.isEmpty ? "session" : transcriptName)
        let directory = ((root as NSString).appendingPathComponent("codex-image-cache") as NSString).appendingPathComponent(safeName)

        do {
            try FileManager.default.createDirectory(
                atPath: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            return directory
        } catch {
            DiagnosticLogger.shared.verbose("Codex image cache directory create failed path=\(directory) error=\(error.localizedDescription)")
            return nil
        }
    }

    private func imageFileExtension(fromDataURLHeader header: String) -> String {
        if header.contains("image/jpeg") || header.contains("image/jpg") { return "jpg" }
        if header.contains("image/gif") { return "gif" }
        if header.contains("image/tiff") { return "tiff" }
        if header.contains("image/webp") { return "webp" }
        if header.contains("image/heic") { return "heic" }
        return "png"
    }

    private func imageFileExtension(fromPath path: String) -> String {
        let value = (path as NSString).pathExtension.lowercased()
        switch value {
        case "jpg", "jpeg": return "jpg"
        case "gif", "tiff", "webp", "heic", "png": return value
        default: return "png"
        }
    }

    private func sanitizedFilename(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let scalars = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let value = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return value.isEmpty ? "session" : value
    }

    private func searchTextForTool(name rawName: String, arguments: String) -> String? {
        let descriptor = toolDescriptor(name: rawName, arguments: arguments)
        var parts = [descriptor.toolName, descriptor.summary]

        if let detail = descriptor.detail {
            parts.append(String(detail.prefix(2_000)))
        }
        if let oldString = descriptor.oldString {
            parts.append(String(oldString.prefix(1_000)))
        }
        if let newString = descriptor.newString {
            parts.append(String(newString.prefix(1_000)))
        }

        return cleanSearchText(parts.joined(separator: "\n"))
    }

    private func truncate(_ text: String, limit: Int) -> String {
        TranscriptParserCommons.truncate(text, limit: limit)
    }

    private func fiveMinuteKey(for date: Date) -> Date {
        TranscriptParserCommons.fiveMinuteSliceKey(for: date)
    }

    private func tokenUsage(from payload: [String: Any]) -> (total: UsageSnapshot, last: UsageSnapshot)? {
        guard (payload["type"] as? String) == "token_count",
              let info = payload["info"] as? [String: Any],
              let totalUsage = info["total_token_usage"] as? [String: Any],
              let total = UsageSnapshot(json: totalUsage) else {
            return nil
        }

        let lastUsage = (info["last_token_usage"] as? [String: Any]).flatMap(UsageSnapshot.init(json:)) ?? total
        return (total, lastUsage)
    }

    private func normalizedToolName(_ rawName: String) -> String {
        let normalized = rawName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        let canonical = CodexToolNames.canonical(normalized) ?? normalized
        let pretty = CanonicalToolName.displayName(for: canonical)
        // `displayName(for:)` title-cases unknown canonicals, which would turn
        // a pass-through name like `view_image` into `View_image`. Keep the
        // provider's raw label when the alias table didn't match.
        return canonical == rawName.lowercased() ? rawName : pretty
    }

    private func toolDescriptor(name rawName: String, arguments: String) -> ToolDescriptor {
        let toolName = normalizedToolName(rawName)
        let payload = parseObjectString(arguments)

        switch rawName {
        case "exec_command":
            let command = (payload?["cmd"] as? String) ?? arguments
            let firstLine = command.components(separatedBy: .newlines).first ?? command
            return ToolDescriptor(toolName: toolName, summary: truncate(firstLine, limit: 140), detail: command)

        case "apply_patch":
            let patch = (payload?["patch"] as? String) ?? arguments
            let summary = firstPatchTarget(in: patch) ?? "Patch"
            return ToolDescriptor(toolName: toolName, summary: summary, detail: patch)

        default:
            if let payload {
                if let cmd = payload["cmd"] as? String {
                    let firstLine = cmd.components(separatedBy: .newlines).first ?? cmd
                    return ToolDescriptor(toolName: toolName, summary: truncate(firstLine, limit: 140), detail: cmd)
                }
                for key in ["path", "filePath", "file_path", "uri", "url", "q", "question", "location"] {
                    if let value = payload[key] as? String, !value.isEmpty {
                        return ToolDescriptor(toolName: toolName, summary: truncate(value, limit: 140), detail: arguments)
                    }
                }
            }

            let fallback = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = fallback.isEmpty ? toolName : truncate(fallback.components(separatedBy: .newlines).first ?? fallback, limit: 140)
            return ToolDescriptor(toolName: toolName, summary: summary, detail: fallback.isEmpty ? nil : fallback)
        }
    }

    private func toolActivitySummary(for descriptor: ToolDescriptor) -> String {
        let summary = descriptor.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty, summary.lowercased() != descriptor.toolName.lowercased() else {
            return descriptor.toolName
        }
        return "\(descriptor.toolName) \(summary)"
    }

    private func parseObjectString(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    private func firstPatchTarget(in patch: String) -> String? {
        for line in patch.components(separatedBy: .newlines) {
            if let path = line.stripPrefix("*** Update File: ") { return path }
            if let path = line.stripPrefix("*** Add File: ") { return path }
            if let path = line.stripPrefix("*** Delete File: ") { return path }
        }
        return nil
    }
}

private struct Event {
    let type: String
    let timestamp: Date?
    let payload: [String: Any]
}

/// One decoded rollout record and the bytes it came from.
private struct EventRecord {
    let event: Event
    let range: TranscriptByteRange
}

private struct EventScope {
    /// Lazy: iterating it streams the rollout.
    let records: AnySequence<EventRecord>
    let usesPerRequestTokenUsage: Bool

    var events: AnySequence<Event> { AnySequence(records.lazy.map(\.event)) }
}

/// What one event contributes to the transcript before rows are linked.
private enum CodexTranscriptRow {
    /// A user or assistant row; its id comes from its position.
    case message(TranscriptDisplayMessage)
    case tool(callId: String, TranscriptDisplayMessage)
    case result(callId: String, text: String)
}

private struct ToolDescriptor {
    let toolName: String
    let summary: String
    let detail: String?
    var oldString: String? = nil
    var newString: String? = nil
}

private struct UsageSnapshot: Codable {
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningOutputTokens: Int
    let reportedTotalTokens: Int?
    private let rawInputTokens: Int
    private let rawCachedInputTokens: Int
    private let rawOutputTokens: Int
    private let rawReasoningOutputTokens: Int

    var totalTokens: Int {
        reportedTotalTokens ?? (inputTokens + cachedInputTokens + outputTokens)
    }

    init?(json: [String: Any]) {
        self.init(
            rawInputTokens: json["input_tokens"] as? Int ?? 0,
            rawCachedInputTokens: json["cached_input_tokens"] as? Int ?? 0,
            rawOutputTokens: json["output_tokens"] as? Int ?? 0,
            rawReasoningOutputTokens: json["reasoning_output_tokens"] as? Int ?? 0,
            reportedTotalTokens: json["total_tokens"] as? Int
        )
    }

    private init(rawInputTokens: Int, rawCachedInputTokens: Int, rawOutputTokens: Int, rawReasoningOutputTokens: Int, reportedTotalTokens rawReportedTotalTokens: Int?) {
        let componentTotal = rawInputTokens + rawCachedInputTokens + rawOutputTokens + rawReasoningOutputTokens
        let totalOnlyFallback = componentTotal == 0 ? max(0, rawReportedTotalTokens ?? 0) : 0
        let inputIncludesCached: Bool
        let outputIncludesReasoning: Bool
        if let rawReportedTotalTokens {
            inputIncludesCached =
                rawReportedTotalTokens == rawInputTokens + rawOutputTokens ||
                rawReportedTotalTokens == rawInputTokens + rawOutputTokens + rawReasoningOutputTokens
            outputIncludesReasoning =
                rawReportedTotalTokens == rawInputTokens + rawOutputTokens ||
                rawReportedTotalTokens == rawInputTokens + rawCachedInputTokens + rawOutputTokens
        } else {
            inputIncludesCached = true
            outputIncludesReasoning = true
        }

        // Some Codex rollout files only report total_tokens and leave the
        // component fields at zero. Bucket that total as input so full stats
        // remain non-empty and the cache fingerprint can be committed.
        inputTokens = totalOnlyFallback > 0
            ? totalOnlyFallback
            : (inputIncludesCached ? max(0, rawInputTokens - rawCachedInputTokens) : rawInputTokens)
        cachedInputTokens = rawCachedInputTokens
        outputTokens = outputIncludesReasoning ? rawOutputTokens : rawOutputTokens + rawReasoningOutputTokens
        reasoningOutputTokens = outputIncludesReasoning ? rawReasoningOutputTokens : 0
        reportedTotalTokens = rawReportedTotalTokens
        self.rawInputTokens = rawInputTokens
        self.rawCachedInputTokens = rawCachedInputTokens
        self.rawOutputTokens = rawOutputTokens
        self.rawReasoningOutputTokens = rawReasoningOutputTokens
    }

    func delta(from previous: UsageSnapshot?) -> UsageSnapshot {
        guard let previous else { return self }
        return UsageSnapshot(
            rawInputTokens: max(0, rawInputTokens - previous.rawInputTokens),
            rawCachedInputTokens: max(0, rawCachedInputTokens - previous.rawCachedInputTokens),
            rawOutputTokens: max(0, rawOutputTokens - previous.rawOutputTokens),
            rawReasoningOutputTokens: max(0, rawReasoningOutputTokens - previous.rawReasoningOutputTokens),
            reportedTotalTokens: reportedTotalTokens.flatMap { total in
                previous.reportedTotalTokens.map { max(0, total - $0) } ?? total
            }
        )
    }
}

private struct UsageTotals {
    var inputTokens = 0
    var cachedInputTokens = 0
    var outputTokens = 0

    init() {}

    init(_ snapshot: UsageSnapshot) {
        inputTokens = snapshot.inputTokens
        cachedInputTokens = snapshot.cachedInputTokens
        outputTokens = snapshot.outputTokens
    }

    var totalTokens: Int {
        inputTokens + cachedInputTokens + outputTokens
    }

    var nonEmpty: UsageTotals? {
        totalTokens > 0 ? self : nil
    }

    mutating func add(_ snapshot: UsageSnapshot) {
        inputTokens += snapshot.inputTokens
        cachedInputTokens += snapshot.cachedInputTokens
        outputTokens += snapshot.outputTokens
    }
}

private extension String {
    func stripPrefix(_ prefix: String) -> String? {
        guard hasPrefix(prefix) else { return nil }
        return String(dropFirst(prefix.count))
    }
}

// MARK: - Durable streaming statistics and index

private struct CodexCheckpointState: Codable {
    var stats = SessionStats()
    var topic: String?
    var previousUsage: UsageSnapshot?
    var hasSessionMeta = false
    var isForkedSubagent = false
    var ownsTask = false
    // Before NEW_TASK, retain only a byte pointer, never inherited messages.
    var pendingTaskOffset: Int64?
}

extension CodexTranscriptParser {
    static var checkpointRevision: String { "codex-checkpoint-1|\(TimeZone.current.identifier)" }

    func parseCheckpoint(at path: String, checkpoint: SessionParseCheckpoint?) throws -> CheckpointedSessionUpdate? {
        try Task.checkCancellation()
        let snapshot = try TranscriptFileSnapshot.read(at: path)
        var previous = checkpoint?.parserRevision == Self.checkpointRevision ? checkpoint : nil
        if previous?.sources[path]?.snapshot == snapshot { return nil }
        var state = CodexCheckpointState()
        if let data = previous?.state, let decoded = try? JSONDecoder().decode(CodexCheckpointState.self, from: data) {
            state = decoded
        } else { previous = nil }
        let reader = try CheckpointedJSONLReader(path: path, checkpoint: previous?.sources[path])
        guard reader.snapshot == snapshot else { throw TranscriptFileReader.ReadError.changedDuringRead }
        if !reader.isIncremental { state = CodexCheckpointState() }
        let timestamps = TranscriptTimestampParser()
        var upserts: [String: IdentifiedSearchIndexMessage] = [:]
        var ownershipReadBytes: Int64 = 0

        func event(_ json: [String: Any]) -> Event? {
            guard let type = json["type"] as? String else { return nil }
            return Event(type: type, timestamp: timestamps.date(json["timestamp"] as? String),
                         payload: json["payload"] as? [String: Any] ?? [:])
        }
        func consume(_ event: Event, at offset: Int64) {
            accumulateCheckpoint(event, state: &state)
            if let entry = checkpointSearchEntry(event, offset: offset) { upserts[entry.id] = entry }
        }

        // Reading a record's bridged payload creates autoreleased Foundation
        // objects. Draining them per record keeps the peak proportional to one
        // record — a rollout whose biggest records are tens of megabytes
        // otherwise accumulates the whole file's worth.
        func handle(_ record: CheckpointedJSONLReader.Record) throws {
            guard let value = event(record.value) else { return }
            if value.type == "session_meta", !state.hasSessionMeta {
                state.hasSessionMeta = true
                state.isForkedSubagent = (value.payload["thread_source"] as? String) == "subagent" &&
                    !(value.payload["forked_from_id"] as? String ?? "").isEmpty
                if state.isForkedSubagent {
                    state.stats = SessionStats()
                    state.topic = nil
                    state.previousUsage = nil
                    upserts.removeAll()
                }
            }
            if state.isForkedSubagent && !state.ownsTask {
                if isTaskStarted(value) { state.pendingTaskOffset = record.offset }
                guard isNewSubagentTask(value) else { return }
                state.ownsTask = true
                // The ownership marker can arrive in a later watcher batch.
                // Replay only its preceding task preamble to retain turn_context
                // and timestamps; the potentially huge inherited prefix is skipped.
                if let start = state.pendingTaskOffset {
                    let preamble = try TranscriptFileReader(path: path, fromOffset: start, includeFinalLine: true)
                    guard preamble.snapshot == snapshot else { throw TranscriptFileReader.ReadError.changedDuringRead }
                    while preamble.nextOffset < record.offset {
                        let offset = preamble.nextOffset
                        guard let data = try preamble.readNext() else { break }
                        autoreleasepool {
                            if let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let prior = event(raw) {
                                consume(prior, at: offset)
                            }
                        }
                    }
                    try preamble.validateSnapshot()
                    ownershipReadBytes += preamble.bytesRead
                }
                state.pendingTaskOffset = nil
            }
            consume(value, at: record.offset)
        }

        while let record = try reader.readNext() {
            try autoreleasepool { try handle(record) }
        }
        let source = try reader.finish()
        state.stats.precomputeAggregates()
        let stats = state.stats
        var quick = SessionQuickStats(startTime: stats.startTime, model: stats.model == "Unknown" ? nil : stats.model,
                                      topic: state.topic, latestProgressNote: stats.latestProgressNote,
                                      latestProgressNoteAt: stats.latestProgressNoteAt, lastPrompt: stats.lastPrompt,
                                      lastPromptAt: stats.lastPromptAt, lastOutputPreview: stats.lastOutputPreview,
                                      lastOutputPreviewAt: stats.lastOutputPreviewAt, lastToolName: stats.lastToolName,
                                      lastToolSummary: stats.lastToolSummary, lastToolDetail: stats.lastToolDetail,
                                      lastToolAt: stats.lastToolAt, messageCount: stats.userMessageCount + stats.assistantMessageCount,
                                      userMessageCount: stats.userMessageCount, totalTokens: stats.totalTokens)
        for (model, usage) in stats.modelBreakdown {
            quick.estimatedCost += CodexCostEstimator.estimate(model: model, inputTokens: usage.inputTokens,
                                                             outputTokens: usage.outputTokens, cacheCreation5mTokens: 0,
                                                             cacheCreation1hTokens: 0, cacheCreationTotalTokens: 0,
                                                             cacheReadTokens: usage.cacheReadTokens)
        }
        let entries = upserts.keys.sorted().compactMap { upserts[$0] }
        return .init(stats: stats, quickStats: quick,
                     searchIndex: reader.isIncremental ? .update(upserting: entries, removing: []) : .replaceIdentified(entries),
                     checkpoint: .init(parserRevision: Self.checkpointRevision, sources: [path: source], state: try JSONEncoder().encode(state)),
                     bytesRead: reader.bytesRead + ownershipReadBytes)
    }

    private func accumulateCheckpoint(_ event: Event, state: inout CodexCheckpointState) {
        if let time = event.timestamp {
            state.stats.startTime = min(state.stats.startTime ?? time, time)
            state.stats.endTime = max(state.stats.endTime ?? time, time)
        }
        let payload = event.payload
        switch event.type {
        case "turn_context":
            if let model = payload["model"] as? String, !model.isEmpty { state.stats.model = model }
        case "response_item":
            let type = payload["type"] as? String
            if type == "message" {
                if (payload["role"] as? String) == "user", let text = extractMessageText(from: payload), let cleaned = cleanUserText(text) {
                    state.stats.userMessageCount += 1
                    if state.topic == nil { state.topic = cleaned }
                    state.stats.lastPrompt = truncate(cleaned, limit: 200)
                    state.stats.lastPromptAt = event.timestamp
                    if let time = event.timestamp { state.stats.fiveMinSlices[fiveMinuteKey(for: time), default: DaySlice()].messageCount += 1 }
                } else if (payload["role"] as? String) == "assistant" {
                    state.stats.assistantMessageCount += 1
                    if let text = extractMessageText(from: payload)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                        let preview = truncate(text, limit: Self.assistantPreviewLimit)
                        if isCodexCommentary(payload: payload) {
                            state.stats.latestProgressNote = preview
                            state.stats.latestProgressNoteAt = event.timestamp
                        } else {
                            state.stats.lastOutputPreview = preview
                            state.stats.lastOutputPreviewAt = event.timestamp
                        }
                    }
                }
            } else if type == "function_call", let name = payload["name"] as? String, let time = event.timestamp {
                let descriptor = toolDescriptor(name: name, arguments: payload["arguments"] as? String ?? "")
                state.stats.lastToolName = descriptor.toolName
                state.stats.lastToolSummary = toolActivitySummary(for: descriptor)
                state.stats.lastToolDetail = descriptor.detail.map { truncate($0, limit: 400) }
                state.stats.lastToolAt = time
                state.stats.fiveMinSlices[fiveMinuteKey(for: time), default: DaySlice()].toolUseCounts[descriptor.toolName, default: 0] += 1
            }
        case "event_msg":
            if isCodexAgentCommentary(payload: payload), let text = commentaryText(from: payload)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                state.stats.latestProgressNote = truncate(text, limit: Self.assistantPreviewLimit)
                state.stats.latestProgressNoteAt = event.timestamp
            }
            guard let usage = tokenUsage(from: payload) else { return }
            let context = usage.last.inputTokens + usage.last.cachedInputTokens
            if context > 0 { state.stats.contextTokens = context }
            let delta = state.isForkedSubagent ? usage.last : usage.total.delta(from: state.previousUsage)
            state.previousUsage = usage.total
            guard delta.totalTokens > 0, let time = event.timestamp else { return }
            state.stats.fiveMinSlices[fiveMinuteKey(for: time), default: DaySlice()].merge(
                DaySlice(totalInputTokens: delta.inputTokens, totalOutputTokens: delta.outputTokens,
                         cacheReadTokens: delta.cachedInputTokens, messageCount: 1,
                         modelBreakdown: [state.stats.model: ModelTokenStats(inputTokens: delta.inputTokens,
                                                                          outputTokens: delta.outputTokens,
                                                                          cacheReadTokens: delta.cachedInputTokens, messageCount: 1)]))
        default: break
        }
    }

    private func checkpointSearchEntry(_ event: Event, offset: Int64) -> IdentifiedSearchIndexMessage? {
        let payload = event.payload
        var id = "record:\(offset)"
        let role: String
        let content: String?
        if event.type == "response_item", (payload["type"] as? String) == "message",
           let value = payload["role"] as? String, value == "user" || value == "assistant" {
            role = value
            content = extractMessageText(from: payload).flatMap(cleanSearchText)
        } else if event.type == "response_item", (payload["type"] as? String) == "function_call" {
            role = "tool"
            content = searchTextForTool(name: payload["name"] as? String ?? "tool", arguments: payload["arguments"] as? String ?? "")
        } else if event.type == "event_msg" || (event.type == "response_item" && (payload["type"] as? String) == "function_call_output"),
                  let callID = payload["call_id"] as? String,
                  let output = (payload["aggregated_output"] as? String) ?? (payload["output"] as? String) {
            id = "tool-result:\(callID)"
            role = "tool"
            content = cleanSearchText(String(output.prefix(500)))
        } else { return nil }
        guard let content else { return nil }
        return .init(id: id, message: .init(role: role, content: content, timestamp: event.timestamp))
    }
}
