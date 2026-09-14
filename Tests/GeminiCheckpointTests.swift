import Foundation
import XCTest
import ClaudeStatisticsKit

final class GeminiCheckpointTests: XCTestCase {
    private var directory: URL!
    private let parser = GeminiTranscriptParser.shared
    private let header: [String: Any] = ["sessionId": "test-session", "projectHash": "test-project",
                                         "startTime": "2026-09-10T01:00:00Z", "summary": "Fixture"]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func encoded(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func records(_ values: [[String: Any]]) throws -> Data {
        var data = Data()
        for value in values { data.append(try encoded(value)); data.append(0x0A) }
        return data
    }

    private func file(_ values: [[String: Any]], name: String = "session-test.jsonl") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try records(values).write(to: url)
        return url
    }

    private func append(_ data: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    private func assistant(_ id: String = "a", input: Int = 100, output: Int = 20,
                           model: String? = "gemini-2.5-pro", text: String = "Answer", tools: Bool = false,
                           timestamp: String = "2026-09-10T01:01:00Z") -> [String: Any] {
        var result: [String: Any] = ["id": id, "type": "gemini", "timestamp": timestamp,
                                     "content": text, "tokens": ["input": input, "output": output, "cached": 10]]
        result["model"] = model
        if tools {
            result["toolCalls"] = [["id": "tool-1", "name": "read_file", "args": ["path": "obsolete-file"],
                                      "result": "obsolete-result"]]
        }
        return result
    }

    private var user: [String: Any] {
        ["id": "u", "type": "user", "timestamp": "2026-09-10T01:00:30Z", "content": "你好 👋 inspect project"]
    }

    private func update(_ url: URL, after checkpoint: SessionParseCheckpoint? = nil) throws -> CheckpointedSessionUpdate {
        try XCTUnwrap(parser.parseCheckpoint(at: url.path, checkpoint: checkpoint))
    }

    private func recovered(_ checkpoint: SessionParseCheckpoint) throws -> SessionParseCheckpoint {
        try JSONDecoder().decode(SessionParseCheckpoint.self, from: JSONEncoder().encode(checkpoint))
    }

    private func assertStats(_ actual: SessionStats, _ expected: SessionStats, file: StaticString = #filePath, line: UInt = #line) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(actual), try encoder.encode(expected), file: file, line: line)
        XCTAssertEqual(actual.totalTokens, expected.totalTokens, file: file, line: line)
        XCTAssertEqual(actual.messageCount, expected.messageCount, file: file, line: line)
    }

    private func apply(_ change: SessionSearchIndexUpdate, to index: inout [String: String]) {
        switch change {
        case .preserve: break
        case .replace: XCTFail("Stable IDs are required")
        case .replaceIdentified(let entries):
            index = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.message.content) })
        case .update(let entries, let removals):
            for id in removals { index[id] = nil }
            for entry in entries { index[entry.id] = entry.message.content }
        @unknown default: XCTFail("Unknown index operation")
        }
    }

    func testFullParseMatchesLegacyStatisticsAndSearch() throws {
        let url = try file([header, user, assistant(tools: true)])
        let result = try update(url)
        try assertStats(result.stats, parser.parseSession(at: url.path))
        var index: [String: String] = [:]
        apply(result.searchIndex, to: &index)
        XCTAssertEqual(index.values.sorted(), parser.parseSearchIndexMessages(at: url.path).map(\.content).sorted())
        XCTAssertEqual(result.quickStats.totalTokens, result.stats.totalTokens)
        XCTAssertGreaterThan(result.quickStats.estimatedCost, 0)
        XCTAssertNil(try parser.parseCheckpoint(at: url.path, checkpoint: recovered(result.checkpoint)))
    }

    func testReplacementAfterRestartRetractsTokensAndOldToolIndex() throws {
        let url = try file([header, user, assistant(tools: true)])
        let first = try update(url)
        var index: [String: String] = [:]
        apply(first.searchIndex, to: &index)
        try append(records([assistant(input: 300, output: 40, text: "Final version")]), to: url)
        let second = try update(url, after: recovered(first.checkpoint))
        try assertStats(second.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(second.stats.totalTokens, 340)
        XCTAssertEqual(second.stats.assistantMessageCount, 1)
        XCTAssertTrue(second.stats.toolUseCounts.isEmpty)
        apply(second.searchIndex, to: &index)
        XCTAssertEqual(index.count, 2)
        XCTAssertFalse(index.values.contains { $0.contains("obsolete") || $0 == "Answer" })
        XCTAssertEqual(index["a:text"], "Final version")
    }

    func testMultipleRevisionsWithinBatchDoNotResurrectRemovedIndex() throws {
        let url = try file([header, user])
        let first = try update(url)
        try append(records([assistant(tools: true), assistant(text: "Last")]), to: url)
        let result = try update(url, after: first.checkpoint)
        var index: [String: String] = [:]
        apply(first.searchIndex, to: &index)
        apply(result.searchIndex, to: &index)
        XCTAssertEqual(index.count, 2)
        XCTAssertEqual(index["a:text"], "Last")
        XCTAssertNil(index["a:tool:tool-1"])
        var fullIndex: [String: String] = [:]
        apply(try update(url).searchIndex, to: &fullIndex)
        XCTAssertEqual(index, fullIndex)
        try assertStats(result.stats, parser.parseSession(at: url.path))
    }

    func testEarlierModelAndTimestampRevisionReattributesFollowingMessages() throws {
        let url = try file([header, assistant(), assistant("b", model: nil)])
        let first = try update(url)
        try append(records([assistant(model: "gemini-2.5-flash", timestamp: "2026-09-11T01:12:00Z")]), to: url)
        let result = try update(url, after: recovered(first.checkpoint))
        try assertStats(result.stats, parser.parseSession(at: url.path))
        XCTAssertNil(result.stats.modelBreakdown["gemini-2.5-pro"])
        XCTAssertEqual(result.stats.modelBreakdown["gemini-2.5-flash"]?.messageCount, 2)
    }

    func testByteBatchesPartialUTF8AndRestartEqualFullParse() throws {
        let body = try records([user, assistant(text: "你好 🌍 complete", tools: true), assistant(input: 200)])
        for size in [1, 7, 127] {
            let url = try file([header], name: "session-\(size).jsonl")
            var result = try update(url)
            var index: [String: String] = [:]
            apply(result.searchIndex, to: &index)
            for start in stride(from: 0, to: body.count, by: size) {
                try append(body.subdata(in: start..<min(body.count, start + size)), to: url)
                result = try update(url, after: recovered(result.checkpoint))
                apply(result.searchIndex, to: &index)
            }
            let full = try update(url)
            try assertStats(result.stats, full.stats)
            var expected: [String: String] = [:]
            apply(full.searchIndex, to: &expected)
            XCTAssertEqual(index, expected)
            XCTAssertEqual(result.checkpoint.sources[url.path]?.offset, try TranscriptFileSnapshot.read(at: url.path).size)
        }
    }

    func testCompleteUnterminatedRecordAndLaterNewlineDoNotDuplicate() throws {
        let url = try file([header])
        try append(encoded(assistant()), to: url)
        let first = try update(url)
        try append(Data([0x0A]), to: url)
        let second = try update(url, after: first.checkpoint)
        try assertStats(second.stats, first.stats)
        XCTAssertEqual(second.stats.assistantMessageCount, 1)
    }

    func testReplacementTruncationAndParserRevisionForceRebuild() throws {
        let url = try file([header, user, assistant(text: String(repeating: "long", count: 100))])
        let first = try update(url)
        try records([header, assistant(input: 30)]).write(to: url)
        let truncated = try update(url, after: first.checkpoint)
        try assertStats(truncated.stats, parser.parseSession(at: url.path))
        XCTAssertEqual(truncated.stats.userMessageCount, 0)
        try records([header, user, assistant(input: 40)]).write(to: url, options: .atomic)
        let replaced = try update(url, after: truncated.checkpoint)
        try assertStats(replaced.stats, parser.parseSession(at: url.path))
        let incompatible = SessionParseCheckpoint(parserRevision: "old", sources: replaced.checkpoint.sources, state: replaced.checkpoint.state)
        XCTAssertNotNil(try parser.parseCheckpoint(at: url.path, checkpoint: incompatible))
    }

    func testChangedJSONSnapshotReplacesStatsAndIndexOnlyOnce() throws {
        let url = directory.appendingPathComponent("session-snapshot.json")
        var value = header
        value["messages"] = [user, assistant(tools: true)]
        try encoded(value).write(to: url)
        let first = try update(url)
        try assertStats(first.stats, parser.parseSession(at: url.path))
        XCTAssertNil(try parser.parseCheckpoint(at: url.path, checkpoint: first.checkpoint))
        value["messages"] = [assistant(input: 40, text: "Replacement")]
        try encoded(value).write(to: url, options: .atomic)
        let second = try update(url, after: recovered(first.checkpoint))
        try assertStats(second.stats, parser.parseSession(at: url.path))
        var index: [String: String] = [:]
        apply(first.searchIndex, to: &index)
        apply(second.searchIndex, to: &index)
        XCTAssertEqual(index, ["a:text": "Replacement"])
        XCTAssertEqual(second.bytesRead, try TranscriptFileSnapshot.read(at: url.path).size)
    }

    func testAppendReadIsBoundedAndCheckpointDoesNotRetainRawPayload() throws {
        let url = try file([header, ["type": "ignored", "payload": String(repeating: "x", count: 2_000_000)], user, assistant()])
        let first = try update(url)
        let delta = try records([assistant("b")])
        try append(delta, to: url)
        let second = try update(url, after: recovered(first.checkpoint))
        XCTAssertEqual(second.bytesRead, Int64(delta.count) + 4096)
        XCTAssertLessThan(second.checkpoint.state.count, 20_000)
        try assertStats(second.stats, parser.parseSession(at: url.path))
        print("Gemini append: history=\(first.checkpoint.sources[url.path]!.snapshot.size), delta=\(delta.count), read=\(second.bytesRead), state=\(second.checkpoint.state.count)")
    }

    func testScannerUsesCachedHeadersAndDetectsDeletion() throws {
        let chats = directory.appendingPathComponent("tmp/bucket/chats")
        try FileManager.default.createDirectory(at: chats, withIntermediateDirectories: true)
        let jsonl = chats.appendingPathComponent("session-log.jsonl")
        try records([header, assistant()]).write(to: jsonl)
        let json = chats.appendingPathComponent("session-snapshot.json")
        // Invalid body proves scans don't decode or require transcript messages.
        try Data("{\"sessionId\":\"json-session\",\"projectHash\":\"bucket\",\"startTime\":\"2026-09-10T01:00:00Z\",\"lastUpdated\":null,\"messages\":[invalid".utf8).write(to: json)
        let scanner = GeminiSessionScanner(tmpDirectory: directory.appendingPathComponent("tmp").path,
                                           historyDirectory: directory.appendingPathComponent("history").path)
        XCTAssertEqual(Set(scanner.scanSessions().map(\.id)), ["test-session", "json-session"])
        XCTAssertEqual(scanner.metadataReadCount, 2)
        XCTAssertEqual(scanner.scanSessions().count, 2)
        XCTAssertEqual(scanner.metadataReadCount, 2)
        try append(records([assistant("b")]), to: jsonl)
        XCTAssertEqual(scanner.sessionId(at: jsonl.path), "test-session")
        XCTAssertFalse(scanner.shouldRescan(for: [jsonl.path]))
        XCTAssertEqual(scanner.metadataReadCount, 3)
        try FileManager.default.removeItem(at: jsonl)
        XCTAssertTrue(scanner.shouldRescan(for: [jsonl.path]))
        XCTAssertEqual(scanner.scanSessions().count, 1)
    }

}
