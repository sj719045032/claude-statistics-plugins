import Foundation
import XCTest
import ClaudeStatisticsKit

/// Codex and Gemini transcript paging must reproduce the whole-file parse row
/// for row, from the bytes each outline entry cites.
final class ProviderTranscriptPagingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("paging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func write(_ records: [[String: Any]], to name: String) throws -> String {
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]))
            data.append(0x0A)
        }
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url.path
    }

    private func assertEqual(_ paged: [TranscriptDisplayMessage], _ whole: [TranscriptDisplayMessage],
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(paged.map(\.id), whole.map(\.id), file: file, line: line)
        for (left, right) in zip(paged, whole) {
            XCTAssertEqual(left.role, right.role, left.id, file: file, line: line)
            XCTAssertEqual(left.text, right.text, left.id, file: file, line: line)
            XCTAssertEqual(left.toolName, right.toolName, left.id, file: file, line: line)
            XCTAssertEqual(left.toolDetail, right.toolDetail, left.id, file: file, line: line)
            XCTAssertEqual(left.editOldString, right.editOldString, left.id, file: file, line: line)
            XCTAssertEqual(left.editNewString, right.editNewString, left.id, file: file, line: line)
            XCTAssertEqual(left.timestamp, right.timestamp, left.id, file: file, line: line)
            XCTAssertEqual(left.imagePaths, right.imagePaths, left.id, file: file, line: line)
        }
    }

    private func pagedInWindows<P>(_ load: ([TranscriptOutlineEntry]) throws -> [P], _ entries: [TranscriptOutlineEntry],
                                   size: Int) rethrows -> [P] {
        var result: [P] = []
        for start in stride(from: 0, to: entries.count, by: size) {
            result += try load(Array(entries[start..<min(start + size, entries.count)]))
        }
        return result
    }

    // MARK: - Codex

    private func codexEvent(_ type: String, _ payload: [String: Any], at time: String = "2026-09-10T01:01:00Z") -> [String: Any] {
        ["type": type, "payload": payload, "timestamp": time]
    }

    private func codexRollout() -> [[String: Any]] {
        [
            codexEvent("session_meta", ["id": "thread-1"]),
            codexEvent("turn_context", ["model": "gpt-5.6-sol"]),
            codexEvent("response_item", ["type": "message", "role": "user", "content": [["text": "first question"]]]),
            codexEvent("response_item", ["type": "message", "role": "assistant", "content": [["text": "an answer"]]]),
            codexEvent("response_item", ["type": "function_call", "call_id": "call-a", "name": "exec_command",
                                         "arguments": "{\"cmd\":\"echo one\\necho two\"}"]),
            codexEvent("response_item", ["type": "function_call_output", "call_id": "call-a", "output": "one\ntwo"]),
            codexEvent("response_item", ["type": "function_call", "call_id": "call-b", "name": "read_file",
                                         "arguments": "{\"path\":\"/tmp/a.swift\"}"]),
            codexEvent("event_msg", ["type": "exec_command_end", "call_id": "call-b", "aggregated_output": "file body"]),
            // No call_id: the row id must be positional, identical on every pass.
            codexEvent("response_item", ["type": "function_call", "name": "shell", "arguments": "{\"cmd\":\"ls\"}"]),
            codexEvent("response_item", ["type": "message", "role": "user", "content": [["text": "second question"]]]),
        ]
    }

    func testCodexOutlineAndPagesEqualTheWholeFileParse() throws {
        let path = try write(codexRollout(), to: "rollout.jsonl")
        let parser = CodexTranscriptParser.shared
        let whole = parser.parseMessages(at: path)
        XCTAssertEqual(whole.count, 6)
        let outline = try parser.loadTranscriptOutline(at: path)
        XCTAssertEqual(outline.entries.map(\.id), whole.map(\.id))
        XCTAssertEqual(outline.entries.map(\.role), whole.map(\.role))
        for size in [1, 2, 4] {
            assertEqual(try pagedInWindows({ try parser.loadTranscriptPage(at: path, entries: $0) },
                                           outline.entries, size: size), whole)
        }
    }

    func testCodexRowIdsAreDeterministicWithoutACallId() throws {
        let path = try write(codexRollout(), to: "rollout.jsonl")
        XCTAssertEqual(CodexTranscriptParser.shared.parseMessages(at: path).map(\.id),
                       CodexTranscriptParser.shared.parseMessages(at: path).map(\.id))
    }

    func testCodexOutlineTokensCarryTheEventIndex() throws {
        let path = try write(codexRollout(), to: "rollout.jsonl")
        let entries = try CodexTranscriptParser.shared.loadTranscriptOutline(at: path).entries
        XCTAssertEqual(entries.first?.token, "2", "the first user message is the scope's third event")
    }

    func testCodexForkedChildOutlineMatchesItsScope() throws {
        let records: [[String: Any]] = [
            codexEvent("session_meta", ["id": "child", "thread_source": "subagent", "forked_from_id": "parent"]),
            codexEvent("response_item", ["type": "message", "role": "user", "content": [["text": "inherited"]]]),
            codexEvent("event_msg", ["type": "task_started"]),
            codexEvent("response_item", ["type": "message", "role": "assistant", "content": [["text": "preamble"]]]),
            codexEvent("response_item", ["type": "agent_message", "content": [["text": "Message Type: NEW_TASK\nwork"]]]),
            codexEvent("response_item", ["type": "message", "role": "assistant", "content": [["text": "child answer"]]]),
        ]
        let path = try write(records, to: "child.jsonl")
        let parser = CodexTranscriptParser.shared
        let whole = parser.parseMessages(at: path)
        XCTAssertEqual(whole.map(\.text), ["preamble", "child answer"])
        let entries = try parser.loadTranscriptOutline(at: path).entries
        assertEqual(try parser.loadTranscriptPage(at: path, entries: entries), whole)
    }

    func testCodexOutlineStaysValidWhenAppendedAndNotWhenReplaced() throws {
        let path = try write(codexRollout(), to: "rollout.jsonl")
        let outline = try CodexTranscriptParser.shared.loadTranscriptOutline(at: path)
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"type\":\"event_msg\",\"payload\":{}}\n".utf8))
        try handle.close()
        XCTAssertTrue(outline.matchesSources())

        _ = try write([codexEvent("session_meta", ["id": "other"])], to: "rollout.jsonl")
        XCTAssertFalse(outline.matchesSources())
    }

    // MARK: - Gemini

    private func geminiHeader() -> [String: Any] {
        ["sessionId": "gem-1", "projectHash": "hash", "startTime": "2026-09-10T01:00:00Z",
         "lastUpdated": "2026-09-10T01:05:00Z"]
    }

    private func geminiMessage(_ id: String, type: String, text: String, tools: [[String: Any]] = []) -> [String: Any] {
        var message: [String: Any] = ["id": id, "type": type, "content": text, "timestamp": "2026-09-10T01:01:00Z"]
        if !tools.isEmpty { message["toolCalls"] = tools }
        return message
    }

    private func geminiTool(_ id: String) -> [String: Any] {
        ["id": id, "name": "read_file", "args": ["file_path": "/tmp/\(id).swift"], "status": "success"]
    }

    func testGeminiJSONLOutlineAndPagesEqualTheWholeFileParseAcrossRevisions() throws {
        let path = try write([
            geminiHeader(),
            geminiMessage("u1", type: "user", text: "question"),
            geminiMessage("g1", type: "gemini", text: "draft", tools: [geminiTool("t1")]),
            ["$set": ["lastUpdated": "2026-09-10T01:06:00Z"]],
            // Revision of g1 adds a second tool call: the row count changes.
            geminiMessage("g1", type: "gemini", text: "final", tools: [geminiTool("t1"), geminiTool("t2")]),
            geminiMessage("u2", type: "user", text: "follow-up"),
        ], to: "chat.jsonl")
        let parser = GeminiTranscriptParser.shared
        let whole = parser.parseMessages(at: path)
        XCTAssertEqual(whole.map(\.id), ["u1", "g1", "tool-t1", "tool-t2", "u2"])
        let outline = try parser.loadTranscriptOutline(at: path)
        XCTAssertEqual(outline.entries.map(\.id), whole.map(\.id))
        for size in [1, 2, 3] {
            assertEqual(try pagedInWindows({ try parser.loadTranscriptPage(at: path, entries: $0) },
                                           outline.entries, size: size), whole)
        }
    }

    func testGeminiJSONSnapshotFallsBackToTheWholeParse() throws {
        let url = directory.appendingPathComponent("chat.json")
        try JSONSerialization.data(withJSONObject: [
            "sessionId": "gem-2", "messages": [geminiMessage("u1", type: "user", text: "question")],
        ]).write(to: url)
        XCTAssertThrowsError(try GeminiTranscriptParser.shared.loadTranscriptOutline(at: url.path))
    }

    func testGeminiJSONLWithoutAHeaderHasNoRows() throws {
        let path = try write([geminiMessage("u1", type: "user", text: "orphan")], to: "headless.jsonl")
        XCTAssertTrue(GeminiTranscriptParser.shared.parseMessages(at: path).isEmpty)
        XCTAssertTrue(try GeminiTranscriptParser.shared.loadTranscriptOutline(at: path).entries.isEmpty)
    }
}
