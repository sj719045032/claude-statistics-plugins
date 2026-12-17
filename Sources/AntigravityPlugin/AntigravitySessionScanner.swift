import ClaudeStatisticsKit
import CryptoKit
import Darwin
import Foundation
import SQLite3

private enum AntigravityMetadataKey {
    static let parentSessionID = "session.relationship.parentID"
    static let agentDepth = "session.relationship.agentDepth"
    static let agentNickname = "session.relationship.agentNickname"
    static let surface = "antigravity.surface"
}

struct AntigravityConversationSummary: Sendable, Equatable {
    let conversationId: String
    let title: String?
    let workspacePath: String?
    let lastModified: Date?
    let parentConversationId: String?
    let nestingDepth: Int
    let agentName: String?
    let surface: String
}

final class AntigravitySessionScanner {
    static let shared = AntigravitySessionScanner()

    static var defaultRoots: [String] {
        let geminiDir = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini")
        return [
            (geminiDir as NSString).appendingPathComponent("antigravity"),
            (geminiDir as NSString).appendingPathComponent("antigravity-cli"),
            (geminiDir as NSString).appendingPathComponent("antigravity-ide"),
        ]
    }

    private let roots: [String]
    private let lock = NSLock()
    private var titlesBySessionID: [String: String] = [:]
    private var agentNamesBySessionID: [String: String] = [:]
    private var lastDigestByRoot: [String: String] = [:]
    private var lastSummariesByRoot: [String: [String: AntigravityConversationSummary]] = [:]

    init(roots: [String] = AntigravitySessionScanner.defaultRoots) {
        self.roots = roots
    }

    func title(forSessionID sessionID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return titlesBySessionID[sessionID]
    }

    func title(forTranscriptPath path: String) -> String? {
        guard let sid = Self.sessionId(fromTranscriptPath: path) else { return nil }
        return title(forSessionID: sid)
    }

    func agentName(forSessionID sessionID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return agentNamesBySessionID[sessionID]
    }

    func agentName(forTranscriptPath path: String) -> String? {
        guard let sid = Self.sessionId(fromTranscriptPath: path) else { return nil }
        return agentName(forSessionID: sid)
    }

    static func isWatchedPath(_ path: String) -> Bool {
        let matchesRoot = path.contains("/.gemini/antigravity/")
            || path.contains("/.gemini/antigravity-cli/")
            || path.contains("/.gemini/antigravity-ide/")
        guard matchesRoot else { return false }
        if path.hasSuffix("/.system_generated/logs/transcript.jsonl")
            || path.hasSuffix("/.system_generated/logs/transcript_full.jsonl") {
            return true
        }
        let name = (path as NSString).lastPathComponent
        return name == "conversation_summaries.db"
            || name == "conversation_summaries.db-wal"
            || name == "conversation_summaries.db-shm"
    }

    /// Extracts `<conversation-id>` from
    /// `<root>/brain/<conversation-id>/.system_generated/logs/transcript*.jsonl`.
    static func sessionId(fromTranscriptPath path: String) -> String? {
        let components = URL(fileURLWithPath: path).pathComponents
        guard let brainIndex = components.lastIndex(of: "brain"),
              brainIndex + 1 < components.count else {
            return nil
        }
        let candidate = components[brainIndex + 1]
        guard !candidate.isEmpty, candidate != "tempmediaStorage" else { return nil }
        let fileName = components.last ?? ""
        guard fileName == "transcript.jsonl" || fileName == "transcript_full.jsonl" else { return nil }
        return candidate
    }

    func shouldRescan(for changedPaths: Set<String>) -> Bool {
        let fm = FileManager.default
        // Any deleted transcript file needs a rescan to retire stale rows.
        if changedPaths.contains(where: { Self.sessionId(fromTranscriptPath: $0) != nil && !fm.fileExists(atPath: $0) }) {
            return true
        }
        // Check whether any summary DB metadata digest changed.
        var sawDBChange = false
        for path in changedPaths {
            let name = (path as NSString).lastPathComponent
            if name == "conversation_summaries.db"
                || name == "conversation_summaries.db-wal"
                || name == "conversation_summaries.db-shm" {
                sawDBChange = true
                break
            }
        }
        guard sawDBChange else { return false }

        lock.lock()
        let previousDigests = lastDigestByRoot
        lock.unlock()
        guard !previousDigests.isEmpty else { return true }

        for root in roots {
            let dbPath = (root as NSString).appendingPathComponent("conversation_summaries.db")
            guard fm.fileExists(atPath: dbPath) else { continue }
            guard let digest = readMetadataDigest(dbPath: dbPath) else {
                // If we already have a baseline for this root, avoid triggering a
                // forced rescan while the WAL DB is temporarily unreadable.
                if previousDigests[root] == nil { return true }
                continue
            }
            if previousDigests[root] != digest {
                return true
            }
        }
        return false
    }

    func scanSessions() -> [Session] {
        let fm = FileManager.default
        lock.lock()
        let previousSummariesByRoot = lastSummariesByRoot
        let previousDigestsByRoot = lastDigestByRoot
        lock.unlock()

        var sessionsById: [String: Session] = [:]
        var nextTitles: [String: String] = [:]
        var nextAgentNames: [String: String] = [:]
        var nextDigests: [String: String] = [:]
        var nextSummariesByRoot: [String: [String: AntigravityConversationSummary]] = [:]

        for root in roots where fm.fileExists(atPath: root) {
            let surface = Self.surfaceName(forRoot: root)
            let dbPath = (root as NSString).appendingPathComponent("conversation_summaries.db")
            let summaries: [String: AntigravityConversationSummary]
            if fm.fileExists(atPath: dbPath) {
                if let (loaded, digest) = readSummaries(dbPath: dbPath, surface: surface) {
                    summaries = loaded
                    nextSummariesByRoot[root] = loaded
                    nextDigests[root] = digest
                } else {
                    // Retain last-known-good summaries so a transient SQLite failure
                    // never strips workspaces or unfolds subagents into top-level rows.
                    summaries = previousSummariesByRoot[root] ?? [:]
                    if let cached = previousSummariesByRoot[root] {
                        nextSummariesByRoot[root] = cached
                    }
                    if let prevDigest = previousDigestsByRoot[root] {
                        nextDigests[root] = prevDigest
                    }
                }
            } else {
                summaries = [:]
            }

            let brainURL = URL(fileURLWithPath: root, isDirectory: true)
                .appendingPathComponent("brain", isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: brainURL,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            for dirURL in entries {
                let conversationId = dirURL.lastPathComponent
                guard !conversationId.isEmpty, conversationId != "tempmediaStorage" else { continue }
                guard let values = try? dirURL.resourceValues(forKeys: [.isDirectoryKey]),
                      values.isDirectory == true else {
                    continue
                }

                let logsURL = dirURL
                    .appendingPathComponent(".system_generated", isDirectory: true)
                    .appendingPathComponent("logs", isDirectory: true)
                let compactURL = logsURL.appendingPathComponent("transcript.jsonl")
                let fullURL = logsURL.appendingPathComponent("transcript_full.jsonl")
                let transcriptURL: URL
                if fm.fileExists(atPath: compactURL.path) {
                    transcriptURL = compactURL
                } else if fm.fileExists(atPath: fullURL.path) {
                    transcriptURL = fullURL
                } else {
                    continue
                }

                guard let stat = Self.fileStat(at: transcriptURL.path), stat.size > 0 else {
                    continue
                }

                let summary = summaries[conversationId]
                if let title = summary?.title, !title.isEmpty {
                    nextTitles[conversationId] = title
                }
                if let agentName = summary?.agentName, !agentName.isEmpty {
                    nextAgentNames[conversationId] = agentName
                }

                let workspacePath = Self.resolvedWorkspacePath(for: conversationId, in: summaries)
                let projectPath = workspacePath ?? "Antigravity"
                let cwd = (workspacePath?.hasPrefix("/") == true) ? workspacePath : nil
                let lastModified = max(stat.mtime ?? .distantPast, summary?.lastModified ?? .distantPast)
                let resolvedModified = lastModified == .distantPast ? Date() : lastModified

                var metadata: [String: String] = [
                    AntigravityMetadataKey.surface: surface,
                ]
                if let parentId = summary?.parentConversationId, !parentId.isEmpty {
                    metadata[AntigravityMetadataKey.parentSessionID] = parentId
                }
                if let depth = summary?.nestingDepth, depth > 0 {
                    metadata[AntigravityMetadataKey.agentDepth] = String(depth)
                }
                if let agentName = summary?.agentName, !agentName.isEmpty {
                    metadata[AntigravityMetadataKey.agentNickname] = agentName
                }

                let session = Session(
                    id: conversationId,
                    externalID: conversationId,
                    provider: "antigravity",
                    projectPath: projectPath,
                    filePath: transcriptURL.path,
                    startTime: nil,
                    lastModified: resolvedModified,
                    fileSize: stat.size,
                    cwd: cwd,
                    metadata: metadata
                )

                if let existing = sessionsById[conversationId] {
                    if shouldReplace(existing: existing, with: session) {
                        sessionsById[conversationId] = session
                    }
                } else {
                    sessionsById[conversationId] = session
                }
            }
        }

        lock.lock()
        titlesBySessionID = nextTitles
        agentNamesBySessionID = nextAgentNames
        lastDigestByRoot = nextDigests
        lastSummariesByRoot = nextSummariesByRoot
        lock.unlock()

        return sessionsById.values.sorted { $0.lastModified > $1.lastModified }
    }

    private static func resolvedWorkspacePath(
        for conversationId: String,
        in summaries: [String: AntigravityConversationSummary]
    ) -> String? {
        var currentId: String? = conversationId
        var visited: Set<String> = []
        while let id = currentId, !visited.contains(id), let summary = summaries[id] {
            visited.insert(id)
            if let path = summary.workspacePath, !path.isEmpty {
                return path
            }
            currentId = summary.parentConversationId
        }
        return nil
    }

    private func shouldReplace(existing: Session, with candidate: Session) -> Bool {
        if candidate.lastModified != existing.lastModified {
            return candidate.lastModified > existing.lastModified
        }
        if candidate.fileSize != existing.fileSize {
            return candidate.fileSize > existing.fileSize
        }
        return candidate.filePath > existing.filePath
    }

    private static func surfaceName(forRoot root: String) -> String {
        switch URL(fileURLWithPath: root).lastPathComponent {
        case "antigravity-cli": return "cli"
        case "antigravity-ide": return "ide"
        default: return "desktop"
        }
    }

    /// Fast primary-key lookup in `conversation_summaries.db` to determine
    /// whether a conversation is a delegated subagent. Used by hook normalization
    /// as a fallback when an Antigravity hook payload omits `parentConversationId`.
    static func isSubagentConversation(
        id: String,
        transcriptPath: String? = nil,
        roots: [String] = AntigravitySessionScanner.defaultRoots
    ) -> Bool {
        let trimmedID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return false }

        var candidateDBs: [String] = []
        if let transcriptPath, let root = rootDirectory(fromTranscriptPath: transcriptPath) {
            candidateDBs.append((root as NSString).appendingPathComponent("conversation_summaries.db"))
        }
        for root in roots {
            let dbPath = (root as NSString).appendingPathComponent("conversation_summaries.db")
            if !candidateDBs.contains(dbPath) {
                candidateDBs.append(dbPath)
            }
        }

        let fm = FileManager.default
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for dbPath in candidateDBs where fm.fileExists(atPath: dbPath) {
            guard let db = openSummariesDB(at: dbPath) else { continue }
            defer { sqlite3_close(db) }

            let hasRawSummary = hasColumn("raw_summary", in: db)
            let sql = hasRawSummary
                ? """
                    SELECT parent_conversation_id, nesting_depth, agent_name,
                           CASE WHEN parent_conversation_id = '' THEN raw_summary ELSE NULL END
                    FROM conversation_summaries WHERE conversation_id = ? LIMIT 1
                  """
                : "SELECT parent_conversation_id, nesting_depth, agent_name FROM conversation_summaries WHERE conversation_id = ? LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            defer { sqlite3_finalize(stmt) }

            sqlite3_bind_text(stmt, 1, trimmedID, -1, transient)
            if sqlite3_step(stmt) == SQLITE_ROW {
                let parent = sqlite3_column_text(stmt, 0).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                let depth = Int(sqlite3_column_int(stmt, 1))
                let agentName = sqlite3_column_text(stmt, 2).map { String(cString: $0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
                if !parent.isEmpty || depth > 0 || !agentName.isEmpty {
                    return true
                }
                if hasRawSummary,
                   let blob = columnBlob(stmt, at: 3),
                   extractParentId(fromRawSummary: blob, conversationId: trimmedID) != nil {
                    return true
                }
                return false
            }
        }
        return false
    }

    /// Extracts `<root>` from `<root>/brain/<conversation-id>/.system_generated/logs/transcript*.jsonl`.
    static func rootDirectory(fromTranscriptPath path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        let components = URL(fileURLWithPath: expanded).pathComponents
        guard let brainIndex = components.lastIndex(of: "brain"), brainIndex > 0 else {
            return nil
        }
        return NSString.path(withComponents: Array(components[..<brainIndex]))
    }

    // MARK: - SQLite summary reader

    /// Opens Antigravity's `conversation_summaries.db` safely across WAL mode.
    ///
    /// Antigravity Desktop writes `conversation_summaries.db` in WAL mode. On macOS,
    /// opening a live WAL database with plain `SQLITE_OPEN_READONLY` often fails on
    /// `prepare()` with `SQLITE_CANTOPEN (14)` because SQLite needs shared-memory
    /// write access to `-shm` for WAL read-marks. We therefore try:
    ///   1. Standard `SQLITE_OPEN_READONLY` (works when WAL/shm allows it).
    ///   2. `SQLITE_OPEN_READWRITE` + `PRAGMA query_only = ON` + `wal_autocheckpoint(0)`
    ///      (sees live uncheckpointed WAL rows without ever mutating or checkpointing).
    ///   3. URI `mode=ro&immutable=1` (read-only filesystem fallback, bypasses WAL).
    private static func openSummariesDB(at dbPath: String) -> OpaquePointer? {
        // Attempt 1: standard read-only
        var db: OpaquePointer?
        var rc = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil)
        if rc == SQLITE_OK, let handle = db {
            sqlite3_busy_timeout(handle, 1000)
            if canQuerySummaries(db: handle) {
                return handle
            }
        }
        let firstErr = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
        if let db { sqlite3_close(db) }
        db = nil

        // Attempt 2: read-write handle locked to query_only so WAL -shm read-marks work
        // while guaranteeing we never write or auto-checkpoint the database.
        rc = sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        if rc == SQLITE_OK, let handle = db {
            sqlite3_busy_timeout(handle, 1000)
            sqlite3_wal_autocheckpoint(handle, 0)
            let qoResult = sqlite3_exec(handle, "PRAGMA query_only = ON;", nil, nil, nil)
            if qoResult == SQLITE_OK, canQuerySummaries(db: handle) {
                return handle
            }
        }
        let secondErr = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
        if let db { sqlite3_close(db) }
        db = nil

        // Attempt 3: URI immutable=1 fallback (for read-only directories / locked shm)
        let encodedPath = Self.sqliteURIEncodedPath(dbPath)
        let uri = "file:\(encodedPath)?mode=ro&immutable=1"
        rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil)
        if rc == SQLITE_OK, let handle = db {
            sqlite3_busy_timeout(handle, 1000)
            if canQuerySummaries(db: handle) {
                DiagnosticLogger.shared.info("Antigravity summaries DB opened via immutable fallback (ro: \(firstErr); rw-qo: \(secondErr))")
                return handle
            }
        }
        let thirdErr = db.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
        if let db { sqlite3_close(db) }
        DiagnosticLogger.shared.warning("Antigravity summaries DB open failed at \(dbPath) — ro: \(firstErr); rw-qo: \(secondErr); immutable: \(thirdErr)")
        return nil
    }

    private static func canQuerySummaries(db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT 1 FROM conversation_summaries LIMIT 1"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        let step = sqlite3_step(stmt)
        return step == SQLITE_ROW || step == SQLITE_DONE
    }

    private static func sqliteURIEncodedPath(_ path: String) -> String {
        path.replacingOccurrences(of: "%", with: "%25")
            .replacingOccurrences(of: "?", with: "%3F")
            .replacingOccurrences(of: "#", with: "%23")
    }

    private func readSummaries(dbPath: String, surface: String) -> ([String: AntigravityConversationSummary], String)? {
        guard FileManager.default.fileExists(atPath: dbPath) else { return nil }
        guard let db = Self.openSummariesDB(at: dbPath) else { return nil }
        defer { sqlite3_close(db) }

        let hasRawSummary = Self.hasColumn("raw_summary", in: db)
        let sql = hasRawSummary
            ? """
                SELECT conversation_id, title, workspace_uris, last_modified_time,
                       parent_conversation_id, nesting_depth, agent_name,
                       CASE WHEN parent_conversation_id = '' THEN raw_summary ELSE NULL END
                FROM conversation_summaries
                ORDER BY conversation_id
              """
            : """
                SELECT conversation_id, title, workspace_uris, last_modified_time,
                       parent_conversation_id, nesting_depth, agent_name
                FROM conversation_summaries
                ORDER BY conversation_id
              """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            DiagnosticLogger.shared.warning("Antigravity summaries DB prepare failed at \(dbPath): \(msg)")
            return nil
        }
        defer { sqlite3_finalize(stmt) }

        var results: [String: AntigravityConversationSummary] = [:]
        var hasher = SHA256()

        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            if let id = columnText(stmt, at: 0), !id.isEmpty {
                let rawTitle = columnText(stmt, at: 1)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawURIs = columnText(stmt, at: 2) ?? ""
                let rawModified = columnText(stmt, at: 3)
                let rawParent = columnText(stmt, at: 4)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let depth = Int(sqlite3_column_int(stmt, 5))
                let rawAgent = columnText(stmt, at: 6)?.trimmingCharacters(in: .whitespacesAndNewlines)

                let resolvedParent: String?
                if let rawParent, !rawParent.isEmpty {
                    resolvedParent = rawParent
                } else if hasRawSummary, let blob = Self.columnBlob(stmt, at: 7) {
                    resolvedParent = Self.extractParentId(fromRawSummary: blob, conversationId: id)
                } else {
                    resolvedParent = nil
                }
                let resolvedDepth = (depth == 0 && resolvedParent != nil) ? 1 : depth

                let digestLine = "\(id)|\(rawTitle ?? "")|\(rawURIs)|\(resolvedParent ?? "")|\(resolvedDepth)|\(rawAgent ?? "")\n"
                hasher.update(data: Data(digestLine.utf8))

                let workspacePath = Self.firstWorkspacePath(from: rawURIs)
                let modifiedDate = Self.parseSQLiteDate(rawModified)

                results[id] = AntigravityConversationSummary(
                    conversationId: id,
                    title: (rawTitle?.isEmpty == false) ? rawTitle : nil,
                    workspacePath: workspacePath,
                    lastModified: modifiedDate,
                    parentConversationId: resolvedParent,
                    nestingDepth: resolvedDepth,
                    agentName: (rawAgent?.isEmpty == false) ? rawAgent : nil,
                    surface: surface
                )
            }
            stepResult = sqlite3_step(stmt)
        }

        guard stepResult == SQLITE_DONE else {
            let msg = String(cString: sqlite3_errmsg(db))
            DiagnosticLogger.shared.warning("Antigravity summaries DB step interrupted (code=\(stepResult)) at \(dbPath): \(msg)")
            return nil
        }

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (results, digest)
    }

    private func readMetadataDigest(dbPath: String) -> String? {
        readSummaries(dbPath: dbPath, surface: "")?.1
    }

    private func columnText(_ stmt: OpaquePointer?, at index: Int32) -> String? {
        guard let cString = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cString)
    }

    private static func columnBlob(_ stmt: OpaquePointer?, at index: Int32) -> Data? {
        guard sqlite3_column_type(stmt, index) == SQLITE_BLOB,
              let bytes = sqlite3_column_blob(stmt, index) else {
            return nil
        }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return nil }
        return Data(bytes: bytes, count: count)
    }

    private static func hasColumn(_ columnName: String, in db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(conversation_summaries)", -1, &stmt, nil) == SQLITE_OK else {
            return false
        }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let namePtr = sqlite3_column_text(stmt, 1), String(cString: namePtr) == columnName {
                return true
            }
        }
        return false
    }

    /// Extracts an ancestor conversation ID from Antigravity's `raw_summary` protobuf blob.
    ///
    /// Workflow-spawned subagents (`run_workflow` -> `agent(...)`) leave SQLite's
    /// `parent_conversation_id` empty and `nesting_depth = 0`, while still encoding
    /// the root conversation ID inside outer message field 17 (sub-field 5 = direct
    /// parent ID when set, sub-field 6 = root conversation ID). For root conversations,
    /// sub-field 6 equals `conversationId`, so this returns `nil`.
    static func extractParentId(fromRawSummary data: Data, conversationId: String) -> String? {
        guard !data.isEmpty else { return nil }
        var recovered: String?
        _ = forEachProtobufField(in: data) { fieldNumber, wireType, payload in
            guard fieldNumber == 17, wireType == 2 else { return true }
            var directParent: String?
            var rootId: String?
            _ = forEachProtobufField(in: payload) { subField, subWire, subPayload in
                guard subWire == 2, subField == 5 || subField == 6 else { return true }
                guard let str = String(data: subPayload, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                      !str.isEmpty,
                      str != conversationId else {
                    return true
                }
                if subField == 5 {
                    directParent = str
                    return false
                } else if rootId == nil {
                    rootId = str
                }
                return true
            }
            if let directParent {
                recovered = directParent
                return false
            }
            if let rootId {
                recovered = rootId
            }
            return true
        }
        return recovered
    }

    /// Minimal, bounds-checked protobuf wire-format scanner. Stops cleanly on any
    /// truncated or malformed tag so untrusted blobs can never trap.
    @discardableResult
    private static func forEachProtobufField(
        in data: Data,
        _ body: (_ fieldNumber: UInt64, _ wireType: UInt8, _ payload: Data) -> Bool
    ) -> Bool {
        var idx = data.startIndex
        let end = data.endIndex

        func readVarint() -> UInt64? {
            var value: UInt64 = 0
            var shift: UInt64 = 0
            for _ in 0..<10 {
                guard idx < end else { return nil }
                let byte = data[idx]
                idx = data.index(after: idx)
                value |= UInt64(byte & 0x7F) << shift
                if (byte & 0x80) == 0 {
                    return value
                }
                shift += 7
            }
            return nil
        }

        while idx < end {
            guard let tag = readVarint() else { return false }
            let fieldNumber = tag >> 3
            let wireType = UInt8(tag & 0x07)
            guard fieldNumber > 0 else { return false }

            switch wireType {
            case 0: // varint
                guard readVarint() != nil else { return false }
            case 1: // 64-bit
                guard data.distance(from: idx, to: end) >= 8 else { return false }
                idx = data.index(idx, offsetBy: 8)
            case 2: // length-delimited
                guard let lenU64 = readVarint(),
                      lenU64 <= UInt64(data.distance(from: idx, to: end)) else {
                    return false
                }
                let length = Int(lenU64)
                let sliceEnd = data.index(idx, offsetBy: length)
                let slice = data[idx..<sliceEnd]
                idx = sliceEnd
                if !body(fieldNumber, wireType, slice) {
                    return true
                }
            case 5: // 32-bit
                guard data.distance(from: idx, to: end) >= 4 else { return false }
                idx = data.index(idx, offsetBy: 4)
            default:
                return false
            }
        }
        return true
    }

    static func firstWorkspacePath(from rawURIs: String) -> String? {
        let trimmed = rawURIs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [String] else {
            return nil
        }
        for uri in array {
            let cleaned = uri.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            if cleaned.hasPrefix("file://"), let url = URL(string: cleaned) {
                let path = url.path
                if !path.isEmpty { return path }
            } else if cleaned.hasPrefix("/") {
                return cleaned
            }
        }
        return nil
    }

    /// Parses Go/SQLite timestamp strings such as `2026-12-02 02:05:27.013814+00:00`
    /// as well as standard RFC 3339 timestamps.
    static func parseSQLiteDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let iso = TranscriptParserCommons.parseISOTimestamp(trimmed) {
            return iso
        }
        let normalized = trimmed.replacingOccurrences(of: " ", with: "T")
        return TranscriptParserCommons.parseISOTimestamp(normalized)
    }

    private struct FileStatInfo {
        let size: Int64
        let mtime: Date?
    }

    private static func fileStat(at path: String) -> FileStatInfo? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        let sec = TimeInterval(st.st_mtimespec.tv_sec)
        let nsec = TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
        return FileStatInfo(size: Int64(st.st_size), mtime: Date(timeIntervalSince1970: sec + nsec))
    }
}
