import Foundation
import XCTest
import ClaudeStatisticsKit

final class CodexCheckpointTests: XCTestCase {
    private var url: URL!
    private let parser = CodexTranscriptParser.shared

    override func setUpWithError() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("codex-test-\(UUID().uuidString).jsonl")
        try Data().write(to: url)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: url) }

    private func event(_ type: String, _ payload: [String: Any], at time: String = "2026-09-10T01:01:00Z") -> [String: Any] {
        ["type": type, "payload": payload, "timestamp": time]
    }

    private func message(_ role: String, _ text: String) -> [String: Any] {
        event("response_item", ["type": "message", "role": role, "content": [["text": text]]])
    }

    private func usage(input: Int, output: Int, lastInput: Int? = nil) -> [String: Any] {
        event("event_msg", ["type": "token_count", "info": [
            "total_token_usage": ["input_tokens": input, "cached_input_tokens": 10, "output_tokens": output, "total_tokens": input + output],
            "last_token_usage": ["input_tokens": lastInput ?? input, "cached_input_tokens": 0, "output_tokens": output, "total_tokens": (lastInput ?? input) + output]
        ]])
    }

    private var context: [String: Any] { event("turn_context", ["model": "gpt-5.6-sol"]) }
    private var marker: [String: Any] {
        event("response_item", ["type": "agent_message", "content": [["text": "Message Type: NEW_TASK\nOnly child work"]]])
    }

    private func sessionMeta(forkedFrom: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["id": "thread-1"]
        if let forkedFrom {
            payload["thread_source"] = "subagent"
            payload["forked_from_id"] = forkedFrom
        }
        return event("session_meta", payload)
    }

    private var taskStarted: [String: Any] { event("event_msg", ["type": "task_started"]) }

    private func records(_ values: [[String: Any]]) throws -> Data {
        var data = Data()
        for value in values {
            data.append(try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]))
            data.append(0x0A)
        }
        return data
    }

    private func append(_ data: Data) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func update(_ checkpoint: SessionParseCheckpoint? = nil) throws -> CheckpointedSessionUpdate {
        let recovered = try checkpoint.map { try JSONDecoder().decode(SessionParseCheckpoint.self, from: JSONEncoder().encode($0)) }
        return try XCTUnwrap(parser.parseCheckpoint(at: url.path, checkpoint: recovered))
    }

    private func assertStats(_ actual: SessionStats, _ expected: SessionStats, file: StaticString = #filePath, line: UInt = #line) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(actual), try encoder.encode(expected), file: file, line: line)
        XCTAssertEqual(actual.totalTokens, expected.totalTokens, file: file, line: line)
    }

    private func apply(_ operation: SessionSearchIndexUpdate, to index: inout [String: String]) {
        switch operation {
        case .preserve: break
        case .replace: XCTFail("Expected stable IDs")
        case .replaceIdentified(let entries): index = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.message.content) })
        case .update(let entries, let removals):
            for id in removals { index[id] = nil }
            for entry in entries { index[entry.id] = entry.message.content }
        @unknown default: XCTFail("Unknown operation")
        }
    }

    func testCumulativeUsageSurvivesRestartAndDoesNotRepeatLastUsage() throws {
        try append(records([event("session_meta", [:]), context, message("user", "Inspect project"), usage(input: 100, output: 20)]))
        let first = try update()
        try append(records([usage(input: 150, output: 30, lastInput: 999), usage(input: 150, output: 30, lastInput: 999)]))
        let second = try update(first.checkpoint)
        try assertStats(second.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(second.stats.totalTokens, 180)
        XCTAssertEqual(second.stats.modelBreakdown["gpt-5.6-sol"]?.messageCount, 2)
        XCTAssertNil(try parser.parseCheckpoint(at: url.path, checkpoint: second.checkpoint))
    }

    func testForkWaitsForTaskMarkerAndNeverCountsInheritedHistory() throws {
        try append(records([
            event("session_meta", ["thread_source": "subagent", "forked_from_id": "parent"]),
            message("user", "Private inherited parent prompt"), usage(input: 10_000, output: 1000),
            event("event_msg", ["type": "task_started"], at: "2026-09-10T01:02:00Z"), context
        ]))
        let first = try update()
        XCTAssertEqual(first.stats.totalTokens, 0)
        XCTAssertNil(first.stats.startTime)
        var index: [String: String] = [:]
        apply(first.searchIndex, to: &index)
        XCTAssertTrue(index.isEmpty)
        try append(records([marker, message("assistant", "Child answer"), usage(input: 10_100, output: 20, lastInput: 100)]))
        let second = try update(first.checkpoint)
        try assertStats(second.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(second.stats.totalTokens, 120)
        XCTAssertEqual(second.stats.model, "gpt-5.6-sol")
        apply(second.searchIndex, to: &index)
        XCTAssertEqual(Array(index.values), ["Child answer"])
        var expected: [String: String] = [:]
        apply(try update().searchIndex, to: &expected)
        XCTAssertEqual(index, expected)
    }

    func testDirectSubagentWithoutForkKeepsItsOwnHistory() throws {
        try append(records([event("session_meta", ["thread_source": "subagent"]), context,
                            message("user", "Direct task"), usage(input: 100, output: 20)]))
        let result = try update()
        try assertStats(result.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(result.stats.totalTokens, 120)
        XCTAssertEqual(result.stats.userMessageCount, 1)
    }

    func testToolResultReplacementAndCommentaryMatchLegacy() throws {
        try append(records([context, event("response_item", ["type": "function_call", "call_id": "tool1", "name": "exec_command", "arguments": "{\"cmd\":\"ls\"}"]),
                            event("response_item", ["type": "function_call_output", "call_id": "tool1", "output": "Old output"])]))
        let first = try update()
        var index: [String: String] = [:]
        apply(first.searchIndex, to: &index)
        try append(records([event("event_msg", ["type": "tool_result", "call_id": "tool1", "aggregated_output": "Final output"]),
                            event("response_item", ["type": "message", "role": "assistant", "phase": "commentary", "text": "Working now"]),
                            usage(input: 50, output: 10)]))
        let second = try update(first.checkpoint)
        apply(second.searchIndex, to: &index)
        XCTAssertEqual(index["tool-result:tool1"], "Final output")
        XCTAssertFalse(index.values.contains("Old output"))
        XCTAssertEqual(index.values.sorted(), parser.parseSearchIndexMessages(at: url.path).map(\.content).sorted())
        try assertStats(second.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(second.quickStats.latestProgressNote, "Working now")
    }

    func testByteBatchesAndRestartMatchFullStatsAndIndex() throws {
        let data = try records([event("session_meta", [:]), context, message("user", "你好 👋 inspect"),
                                usage(input: 100, output: 20), message("assistant", "结果 🌍"),
                                event("turn_context", ["model": "gpt-5"]), usage(input: 180, output: 40)])
        for size in [1, 7, 127] {
            try Data().write(to: url)
            var checkpoint: SessionParseCheckpoint?
            var result: CheckpointedSessionUpdate?
            var index: [String: String] = [:]
            for start in stride(from: 0, to: data.count, by: size) {
                try append(data.subdata(in: start..<min(start + size, data.count)))
                result = try update(checkpoint)
                checkpoint = result!.checkpoint
                apply(result!.searchIndex, to: &index)
            }
            try assertStats(result!.stats, parser.parseSession(at: url.path))
            var fullIndex: [String: String] = [:]
            apply(try update().searchIndex, to: &fullIndex)
            XCTAssertEqual(index, fullIndex)
        }
    }

    func testReplacementRebuildsAndAppendReadsOnlyDelta() throws {
        try append(records([event("session_meta", [:]), event("unknown", ["payload": String(repeating: "x", count: 2_000_000)]),
                            context, usage(input: 100, output: 20)]))
        let first = try update()
        let delta = try records([usage(input: 200, output: 40)])
        try append(delta)
        let second = try update(first.checkpoint)
        XCTAssertEqual(second.bytesRead, Int64(delta.count) + 4096)
        XCTAssertLessThan(second.checkpoint.state.count, 10_000)
        try assertStats(second.stats, parser.parseSession(at: url.path))
        print("Codex append: history=\(first.checkpoint.sources[url.path]!.snapshot.size), delta=\(delta.count), read=\(second.bytesRead), state=\(second.checkpoint.state.count)")
        try records([context, message("user", "New session"), usage(input: 20, output: 5)]).write(to: url, options: .atomic)
        let replacement = try update(second.checkpoint)
        try assertStats(replacement.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(replacement.stats.totalTokens, 25)
    }

    // MARK: - Streaming event scope

    /// The rollout is streamed rather than materialized, so the scope rules for
    /// forked subagents have to hold without the whole event list in hand.

    func testPlainRolloutStreamsEveryDisplayRow() throws {
        try append(try records([
            sessionMeta(), context,
            message("user", "first question"),
            message("assistant", "first answer"),
            message("user", "second question"),
        ]))
        let messages = parser.parseMessages(at: url.path)
        XCTAssertEqual(messages.map(\.role), ["user", "assistant", "user"])
        XCTAssertEqual(messages.map(\.text), ["first question", "first answer", "second question"])
    }

    func testForkedChildStartsAtTheTaskStartedBeforeItsMarker() throws {
        try append(try records([
            sessionMeta(forkedFrom: "parent-1"), context,
            message("user", "inherited parent question"),
            message("assistant", "inherited parent answer"),
            taskStarted,
            message("assistant", "preamble inside the child turn"),
            marker,
            message("assistant", "child answer"),
        ]))
        let messages = parser.parseMessages(at: url.path)
        // The NEW_TASK marker is an `agent_message`, which contributes no
        // display row — only the scope it opens does.
        XCTAssertEqual(messages.map(\.text), ["preamble inside the child turn", "child answer"])
    }

    func testForkedChildWithoutATaskStartedBeginsAtTheMarker() throws {
        try append(try records([
            sessionMeta(forkedFrom: "parent-1"), context,
            message("user", "inherited parent question"),
            marker,
            message("assistant", "child answer"),
        ]))
        let messages = parser.parseMessages(at: url.path)
        XCTAssertEqual(messages.map(\.text), ["child answer"])
    }

    func testForkedChildWithoutAMarkerYieldsNothing() throws {
        try append(try records([
            sessionMeta(forkedFrom: "parent-1"), context, taskStarted,
            message("user", "inherited parent question"),
            message("assistant", "inherited parent answer"),
        ]))
        XCTAssertTrue(parser.parseMessages(at: url.path).isEmpty)
        XCTAssertEqual(parser.parseSession(at: url.path).totalTokens, 0)
    }

    func testForkedChildKeepsOnlyTheLastTaskStartedBeforeTheMarker() throws {
        try append(try records([
            sessionMeta(forkedFrom: "parent-1"), context,
            taskStarted,
            message("assistant", "earlier parent turn"),
            taskStarted,
            message("assistant", "latest preamble"),
            marker,
            message("assistant", "child answer"),
        ]))
        let messages = parser.parseMessages(at: url.path)
        XCTAssertEqual(messages.map(\.text), ["latest preamble", "child answer"])
    }

    func testARecordWithoutATrailingNewlineIsStillRead() throws {
        var data = try records([sessionMeta(), context, message("user", "first question")])
        data.append(try JSONSerialization.data(withJSONObject: message("assistant", "tail answer"),
                                               options: [.sortedKeys]))
        try append(data)
        XCTAssertEqual(parser.parseMessages(at: url.path).map(\.text), ["first question", "tail answer"])
    }
}
