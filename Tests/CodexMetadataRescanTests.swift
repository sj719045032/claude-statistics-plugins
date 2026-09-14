import Foundation
import SQLite3
import XCTest
import ClaudeStatisticsKit

/// Codex commits to its state database on every turn. Only a change in what a
/// scan consumes may rebuild the session list; per-turn churn must not.
final class CodexMetadataRescanTests: XCTestCase {
    private var root: URL!
    private var dbPath: String { root.appendingPathComponent("state_5.sqlite").path }
    private var walPath: String { dbPath + "-wal" }
    private var handle: OpaquePointer?

    private func rollout(_ id: String) -> String {
        root.appendingPathComponent("sessions/2026/09/11/rollout-2026-09-11T10-00-00-\(id).jsonl").path
    }

    private let first = "019f0000-0000-7000-8000-000000000001"
    private let second = "019f0000-0000-7000-8000-000000000002"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("codex-meta-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sessions/2026/09/11"),
                                                withIntermediateDirectories: true)
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
        try exec("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT NOT NULL, created_at INTEGER NOT NULL,
                updated_at INTEGER NOT NULL, source TEXT NOT NULL, cwd TEXT NOT NULL, title TEXT NOT NULL,
                archived INTEGER NOT NULL DEFAULT 0, tokens_used INTEGER NOT NULL DEFAULT 0,
                preview TEXT NOT NULL DEFAULT '', recency_at INTEGER NOT NULL DEFAULT 0, thread_source TEXT);
            """)
        try addThread(first, title: "first")
    }

    override func tearDownWithError() throws {
        sqlite3_close(handle)
        try FileManager.default.removeItem(at: root)
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(handle)), code: 1)
        }
    }

    private func addThread(_ id: String, title: String) throws {
        try Data("{\"type\":\"session_meta\",\"payload\":{}}\n".utf8).write(to: URL(fileURLWithPath: rollout(id)))
        try exec("""
            INSERT INTO threads(id, rollout_path, created_at, updated_at, source, cwd, title, thread_source)
            VALUES('\(id)', '\(rollout(id))', 100, 100, 'cli', '/work', '\(title)', 'user');
            """)
    }

    /// A scanner that has completed one scan of the fixture database.
    private func scannedScanner() -> CodexSessionScanner {
        let scanner = CodexSessionScanner(databasePath: dbPath)
        XCTAssertEqual(scanner.scanSessions().count, 1)
        return scanner
    }

    func testPerTurnCommitsDoNotRescan() throws {
        let scanner = scannedScanner()
        try exec("UPDATE threads SET updated_at = 999, tokens_used = 5000, preview = 'latest', recency_at = 999")
        XCTAssertFalse(scanner.needsRescan(for: [walPath]),
                       "updated_at, tokens, preview and recency change on every turn and feed no scan output")
    }

    func testAppendToAKnownRolloutDoesNotRescan() throws {
        let scanner = scannedScanner()
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: rollout(first)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{}\n".utf8))
        try handle.close()
        XCTAssertFalse(scanner.needsRescan(for: [rollout(first)]))
    }

    func testTitleAndCwdChangesRescan() throws {
        let scanner = scannedScanner()
        try exec("UPDATE threads SET title = 'renamed'")
        XCTAssertTrue(scanner.needsRescan(for: [walPath]))

        _ = scanner.scanSessions()
        XCTAssertFalse(scanner.needsRescan(for: [walPath]), "a scan records the new state")
        try exec("UPDATE threads SET cwd = '/elsewhere'")
        XCTAssertTrue(scanner.needsRescan(for: [walPath]))
    }

    func testArchivingAThreadRescans() throws {
        let scanner = scannedScanner()
        try exec("UPDATE threads SET archived = 1")
        XCTAssertTrue(scanner.needsRescan(for: [walPath]))
        XCTAssertEqual(scanner.scanSessions().count, 0)
    }

    func testANewThreadRescans() throws {
        let scanner = scannedScanner()
        try addThread(second, title: "second")
        XCTAssertTrue(scanner.needsRescan(for: [walPath, rollout(second)]))
        XCTAssertEqual(scanner.scanSessions().count, 2)
    }

    func testVisibilityChangeRescans() throws {
        let scanner = scannedScanner()
        XCTAssertEqual(CodexVisibleThreadIndex.shared.contains(first), true)
        try exec("UPDATE threads SET thread_source = 'subagent'")
        XCTAssertTrue(scanner.needsRescan(for: [walPath]))
        _ = scanner.scanSessions()
        XCTAssertEqual(CodexVisibleThreadIndex.shared.contains(first), false)
    }

    func testADeletedRolloutRescansWithoutADatabaseChange() throws {
        let scanner = scannedScanner()
        try FileManager.default.removeItem(atPath: rollout(first))
        XCTAssertTrue(scanner.needsRescan(for: [rollout(first)]))
        XCTAssertEqual(scanner.scanSessions().count, 0)
    }

    func testTheFirstBatchBeforeAnyScanRescans() {
        XCTAssertTrue(CodexSessionScanner(databasePath: dbPath).needsRescan(for: [walPath]))
    }

    func testAnUnreadableDatabaseRescans() throws {
        let scanner = scannedScanner()
        sqlite3_close(handle)
        handle = nil
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: dbPath + suffix) }
        XCTAssertTrue(scanner.needsRescan(for: [walPath]))
        XCTAssertEqual(sqlite3_open(dbPath, &handle), SQLITE_OK)
    }

    /// Scans and digests run on different threads while Codex commits and
    /// checkpoints its database. The scanner reopens its cached handle when
    /// the file changes; it must never close that handle under a query still
    /// using it — 3.6.0 crashed inside `scanSessions()` exactly so.
    func testConcurrentScansAndDigestsSurviveHandleReopening() throws {
        let scanner = CodexSessionScanner(databasePath: dbPath)
        let writer = DispatchGroup()
        writer.enter()
        DispatchQueue.global().async { [handle] in
            for index in 0..<400 {
                sqlite3_exec(handle, "UPDATE threads SET updated_at = \(200 + index);", nil, nil, nil)
                sqlite3_exec(handle, "PRAGMA wal_checkpoint(TRUNCATE);", nil, nil, nil)
            }
            writer.leave()
        }
        DispatchQueue.concurrentPerform(iterations: 8) { worker in
            for _ in 0..<150 {
                if worker % 2 == 0 { _ = scanner.scanSessions() } else { _ = scanner.metadataDigest() }
            }
        }
        writer.wait()
        XCTAssertEqual(scanner.scanSessions().count, 1)
        XCTAssertNotNil(scanner.metadataDigest())
    }
}
