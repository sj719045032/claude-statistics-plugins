import Foundation
import Darwin
import SQLite3
import ClaudeStatisticsKit

/// Provider-neutral metadata contract consumed by the host. These literals
/// intentionally avoid requiring a new ClaudeStatisticsKit SDK release.
private enum SessionRelationshipMetadataKey {
    static let parentSessionID = "session.relationship.parentID"
    static let agentDepth = "session.relationship.agentDepth"
    static let agentPath = "session.relationship.agentPath"
    static let agentNickname = "session.relationship.agentNickname"
    static let parserRevision = "session.parserRevision"
}

final class CodexSessionScanner {
    static let shared = CodexSessionScanner()

    static let codexRootPath = (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
    static let codexStateDBPath = (codexRootPath as NSString).appendingPathComponent("state_5.sqlite")

    /// Cached SQLite handle to `state_5.sqlite`. Codex writes in WAL mode, so
    /// sqlite WAL appends never bump the main DB file's mtime — keeping a
    /// reader handle open across scans is safe (the read-only lock doesn't
    /// block Codex's PASSIVE checkpoints) and lets us skip the per-scan
    /// `openCodexDB` + `canQueryThreads` schema-prepare cost, which the perf
    /// sample showed dominating after we eliminated the `attributesOfItem`
    /// hot path. Invalidated when the main DB file is replaced (size or
    /// mtime change), e.g. when Codex CLI starts fresh.
    private let dbLock = NSLock()
    private var cachedDB: OpaquePointer?
    private var cachedDBFingerprint: String?
    /// Digest of the thread rows the last successful scan consumed. Guarded by
    /// `dbLock`; nil until a scan succeeds.
    private var lastMetadataDigest: CodexThreadMetadataDigest?
    private let databasePath: String

    init(databasePath: String = CodexSessionScanner.codexStateDBPath) {
        self.databasePath = databasePath
    }

    deinit {
        if let cachedDB { sqlite3_close(cachedDB) }
    }

    func scanSessions() -> [Session] {
        guard let rows = withDatabase({ scanRows(db: $0) }) ?? nil else {
            recordMetadataDigest(nil)
            CodexVisibleThreadIndex.shared.markUnavailable()
            return []
        }
        recordMetadataDigest(rows.digest)
        CodexVisibleThreadIndex.shared.replace(with: rows.visibleThreadIDs)
        return rows.sessions.sorted { $0.lastModified > $1.lastModified }
    }

    private struct ScanRows {
        var sessions: [Session] = []
        var visibleThreadIDs: Set<String> = []
        var digest = CodexThreadMetadataDigest()
    }

    /// The thread query of a scan. Runs with `dbLock` held (see `withDatabase`),
    /// so it must not take the lock again.
    private func scanRows(db: OpaquePointer) -> ScanRows? {
        let threadSourceExpression = Self.threadSourceExpression(db: db)
        let sql = """
            SELECT id, rollout_path, title, cwd, created_at, updated_at, source, \(threadSourceExpression)
            FROM threads
            WHERE archived = 0 AND rollout_path IS NOT NULL
            ORDER BY updated_at DESC
        """

        var stmt: OpaquePointer?
        let prepResult = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard prepResult == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            DiagnosticLogger.shared.error("Codex state DB prepare failed (code=\(prepResult)): \(msg)")
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var rows = ScanRows()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = columnText(stmt, at: 0) else { continue }
            let source = columnText(stmt, at: 6) ?? ""
            let threadSource = columnText(stmt, at: 7)
            // id, rollout_path, title, cwd, created_at, source, thread_source
            rows.digest.add(stmt, columns: [0, 1, 2, 3, 4, 6, 7])
            if CodexThreadVisibility.isUserVisible(
                threadSource: threadSource,
                legacySource: source
            ) {
                rows.visibleThreadIDs.insert(id)
            }

            guard let filePath = columnText(stmt, at: 1),
                  !filePath.isEmpty,
                  let stat = Self.fileStat(at: filePath) else {
                continue
            }

            let title = columnText(stmt, at: 2) ?? ""
            let cwd = columnText(stmt, at: 3) ?? ""
            let createdAt = sqlite3_column_int64(stmt, 4)
            let updatedAt = sqlite3_column_int64(stmt, 5)

            let fileSize = stat.size
            guard fileSize > 0 else { continue }

            let startTime = createdAt > 0 ? Date(timeIntervalSince1970: TimeInterval(createdAt)) : nil
            let fallbackModified = updatedAt > 0 ? Date(timeIntervalSince1970: TimeInterval(updatedAt)) : Date.distantPast
            let lastModified = stat.mtime ?? fallbackModified
            let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            let projectPath = !trimmedCwd.isEmpty ? trimmedCwd : fallbackProjectPath(title: title, filePath: filePath, sessionId: id)
            let metadata = sessionMetadata(from: source)

            rows.sessions.append(Session(
                id: id,
                externalID: id,
                provider: "codex",
                projectPath: projectPath,
                filePath: filePath,
                startTime: startTime,
                lastModified: lastModified,
                fileSize: fileSize,
                cwd: trimmedCwd.isEmpty ? nil : trimmedCwd,
                metadata: metadata
            ))
        }
        return rows
    }

    // MARK: - Metadata change detection

    /// Whether a watcher batch needs a full scan. Codex commits to its state
    /// database on every turn — `updated_at`, token counts, previews, recency —
    /// so a WAL change alone says nothing about the session list. A scan is
    /// needed only when a column a scan consumes changed, or when a rollout
    /// file disappeared (its session must drop out of the list).
    ///
    /// Reads the thread rows but stats no rollout file, and costs nothing for a
    /// batch that only appended to known rollouts.
    func needsRescan(for changedPaths: Set<String>) -> Bool {
        if changedPaths.contains(where: { Self.isRolloutPath($0) && !FileManager.default.fileExists(atPath: $0) }) {
            return true
        }
        guard changedPaths.contains(where: Self.isStateDatabasePath) else { return false }
        dbLock.lock()
        let last = lastMetadataDigest
        dbLock.unlock()
        guard let last, let current = metadataDigest() else { return true }
        return current != last
    }

    /// Digest of the current thread rows under the same filter and columns as
    /// `scanSessions()`, without statting any rollout file.
    func metadataDigest() -> CodexThreadMetadataDigest? {
        withDatabase { db -> CodexThreadMetadataDigest? in
        let sql = """
            SELECT id, rollout_path, title, cwd, created_at, source, \(Self.threadSourceExpression(db: db))
            FROM threads
            WHERE archived = 0 AND rollout_path IS NOT NULL
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        var digest = CodexThreadMetadataDigest()
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard sqlite3_column_type(stmt, 0) != SQLITE_NULL else { continue }
            digest.add(stmt, columns: [0, 1, 2, 3, 4, 5, 6])
        }
        return digest
        } ?? nil
    }

    private func recordMetadataDigest(_ digest: CodexThreadMetadataDigest?) {
        dbLock.lock()
        lastMetadataDigest = digest
        dbLock.unlock()
    }

    static func isStateDatabasePath(_ path: String) -> Bool {
        let fileName = (path as NSString).lastPathComponent
        return fileName == "state_5.sqlite" || fileName == "state_5.sqlite-wal" || fileName == "state_5.sqlite-shm"
    }

    static func isRolloutPath(_ path: String) -> Bool {
        path.contains("/sessions/") && path.hasSuffix(".jsonl")
    }

    private func sessionMetadata(from source: String) -> [String: String] {
        guard !source.isEmpty else { return [:] }

        var metadata = ["codex.source": source]
        guard let data = source.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(CodexThreadSource.self, from: data),
              let spawn = envelope.subagent?.threadSpawn else {
            return metadata
        }

        metadata[SessionRelationshipMetadataKey.parentSessionID] = spawn.parentThreadID
        metadata[SessionRelationshipMetadataKey.agentDepth] = String(spawn.depth)
        metadata[SessionRelationshipMetadataKey.parserRevision] = "3"
        if let agentPath = spawn.agentPath, !agentPath.isEmpty {
            metadata[SessionRelationshipMetadataKey.agentPath] = agentPath
        }
        if let nickname = spawn.agentNickname, !nickname.isEmpty {
            metadata[SessionRelationshipMetadataKey.agentNickname] = nickname
        }
        return metadata
    }

    private func columnText(_ stmt: OpaquePointer?, at index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    /// Run `body` with the Codex DB handle, reusing the cached one when the main
    /// DB file's size+mtime fingerprint is unchanged and reopening (closing the
    /// stale handle) when the file has changed. The handle is only ever used,
    /// reopened or closed with `dbLock` held: handing it out and using it
    /// unlocked let a concurrent scan or digest close it mid-query whenever
    /// Codex checkpointed — a use-after-free that crashed 3.6.0.
    private func withDatabase<T>(_ body: (OpaquePointer) -> T) -> T? {
        guard let stat = Self.fileStat(at: databasePath) else {
            DiagnosticLogger.shared.warning("Codex state DB not found at \(databasePath)")
            return nil
        }
        let fingerprint = "\(stat.size)-\(stat.mtime?.timeIntervalSince1970 ?? 0)"

        dbLock.lock()
        defer { dbLock.unlock() }

        if cachedDB == nil || cachedDBFingerprint != fingerprint {
            if let stale = cachedDB {
                sqlite3_close(stale)
                cachedDB = nil
                cachedDBFingerprint = nil
            }
            guard let fresh = Self.openCodexDB(path: databasePath) else { return nil }
            cachedDB = fresh
            cachedDBFingerprint = fingerprint
        }
        guard let db = cachedDB else { return nil }
        return body(db)
    }

    /// One POSIX syscall returning size + mtime. Replaces
    /// `FileManager.attributesOfItem(atPath:)` which on macOS internally walks
    /// extended attributes and `URLResourceValues` — measured at 67% of
    /// `CodexSessionScanner.scanSessions()` CPU per the perf sample. We only
    /// need size + mtime, so a single syscall is ~30× cheaper. Uses `lstat`
    /// (same behaviour as `stat` for non-symlink files) to dodge the Darwin
    /// `stat`-the-struct vs `stat`-the-function name clash.
    fileprivate static func fileStat(at path: String) -> (size: Int64, mtime: Date?)? {
        var st = Darwin.stat()
        guard path.withCString({ lstat($0, &st) }) == 0 else { return nil }
        let size = Int64(st.st_size)
        let secs = TimeInterval(st.st_mtimespec.tv_sec)
        let nsecs = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return (size, Date(timeIntervalSince1970: secs + nsecs))
    }

    /// Open Codex's state DB read-only, with fallback for WAL mode.
    ///
    /// Codex CLI writes the DB in WAL mode, leaving `-shm` / `-wal` sidecar files.
    /// A plain SQLITE_OPEN_READONLY can fail with SQLITE_CANTOPEN during prepare()
    /// when the reader can't initialise the shared-memory region (e.g. the sidecar
    /// was touched by another process or is in an odd state). Falling back to
    /// `immutable=1` tells SQLite to ignore the WAL/shm files and read straight
    /// from the main DB file — safe since we only read and don't mind slightly
    /// stale data for session listing.
    private static func openCodexDB(path: String) -> OpaquePointer? {
        // Attempt 1: standard read-only (respects WAL)
        var db: OpaquePointer?
        var result = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        if result == SQLITE_OK, let db, Self.canQueryThreads(db: db) {
            return db
        }

        let firstErr = db.map { String(cString: sqlite3_errmsg($0)) } ?? "nil handle"
        if let db { sqlite3_close(db) }
        db = nil

        // Attempt 2: URI + immutable=1 (bypass WAL entirely)
        let uri = "file:\(path)?mode=ro&immutable=1"
        result = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        if result == SQLITE_OK, let db, Self.canQueryThreads(db: db) {
            DiagnosticLogger.shared.info("Codex state DB opened via immutable fallback (first attempt: \(firstErr))")
            return db
        }

        let secondErr = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(result)"
        DiagnosticLogger.shared.error("Codex state DB open failed — standard: \(firstErr); immutable: \(secondErr)")
        if let db { sqlite3_close(db) }
        return nil
    }

    /// Verify the DB handle can actually read the threads table — catches the
    /// case where open() succeeds but prepare() later fails with SQLITE_CANTOPEN.
    private static func canQueryThreads(db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT 1 FROM threads LIMIT 1"
        return sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK
    }

    private static func threadSourceExpression(db: OpaquePointer) -> String {
        threadsTableHasThreadSource(db: db) ? "thread_source" : "NULL AS thread_source"
    }

    private static func threadsTableHasThreadSource(db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT 1 FROM pragma_table_info('threads') WHERE name = 'thread_source' LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private func fallbackProjectPath(title: String, filePath: String, sessionId: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty { return trimmedTitle }
        let parent = (filePath as NSString).deletingLastPathComponent
        return parent.isEmpty ? sessionId : parent
    }

    static func sessionId(forRolloutPath path: String) -> String? {
        guard path.hasSuffix(".jsonl") else { return nil }
        let fileName = (path as NSString).lastPathComponent
        let pattern = #"([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\.jsonl$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(location: 0, length: fileName.utf16.count)
        guard let match = regex.firstMatch(in: fileName, options: [], range: range),
              match.numberOfRanges >= 2,
              let idRange = Range(match.range(at: 1), in: fileName) else {
            return nil
        }
        return String(fileName[idRange])
    }
}

/// Order-independent digest of the `threads` columns a scan consumes. The
/// columns Codex rewrites on every turn — `updated_at`, token counts, previews,
/// recency — are deliberately absent: none of them changes the session list, a
/// title, a relationship or visibility. `Hasher` is seeded per process, which is
/// all an in-process comparison needs.
struct CodexThreadMetadataDigest: Equatable {
    private(set) var rows = 0
    private var sum: UInt64 = 0

    /// Hash the listed columns of the current row straight from SQLite's
    /// buffers. `title` often holds a whole first message, so decoding every
    /// column into a `String` just to hash it dominated the cost. The type is
    /// read before the bytes, so NULL and an empty string stay distinct.
    mutating func add(_ stmt: OpaquePointer?, columns: [Int32]) {
        var hasher = Hasher()
        for column in columns {
            hasher.combine(sqlite3_column_type(stmt, column))
            let pointer = sqlite3_column_blob(stmt, column)
            let count = Int(sqlite3_column_bytes(stmt, column))
            if let pointer, count > 0 {
                hasher.combine(bytes: UnsafeRawBufferPointer(start: pointer, count: count))
            }
        }
        sum &+= UInt64(bitPattern: Int64(hasher.finalize()))
        rows += 1
    }
}

private struct CodexThreadSource: Decodable {
    let subagent: Subagent?

    struct Subagent: Decodable {
        let threadSpawn: ThreadSpawn?

        enum CodingKeys: String, CodingKey {
            case threadSpawn = "thread_spawn"
        }
    }

    struct ThreadSpawn: Decodable {
        let parentThreadID: String
        let depth: Int
        let agentPath: String?
        let agentNickname: String?

        enum CodingKeys: String, CodingKey {
            case parentThreadID = "parent_thread_id"
            case depth
            case agentPath = "agent_path"
            case agentNickname = "agent_nickname"
        }
    }
}
