import Foundation
import CryptoKit
import ClaudeStatisticsKit

final class GeminiSessionScanner {
    static let shared = GeminiSessionScanner()

    private let tmpDirectory: String
    private let historyDirectory: String
    private let cacheLock = NSLock()
    private var cachedRootFilesSignature: [String: Date] = [:]
    private var cachedProjectRootsByHash: [String: String] = [:]
    private struct Metadata {
        let sessionId: String
        let projectHash: String?
        let startTime: Date?
    }
    private struct CachedMetadata {
        let snapshot: TranscriptFileSnapshot
        let metadata: Metadata
    }
    private var metadataCache: [String: CachedMetadata] = [:]
    private var metadataReads = 0

    init(tmpDirectory: String = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/tmp"),
         historyDirectory: String = (NSHomeDirectory() as NSString).appendingPathComponent(".gemini/history")) {
        self.tmpDirectory = tmpDirectory
        self.historyDirectory = historyDirectory
    }

    var metadataReadCount: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return metadataReads
    }

    func sessionId(at path: String) -> String? {
        metadata(at: path)?.metadata.sessionId
    }

    func shouldRescan(for paths: Set<String>) -> Bool {
        // Unknown IDs are promoted to a scan by the host. Deletions also need
        // a scan so old live rows can be retired; normal appends do not.
        paths.contains { !FileManager.default.fileExists(atPath: $0) }
    }

    private func metadata(at path: String) -> CachedMetadata? {
        cacheLock.lock()
        let cached = metadataCache[path]
        cacheLock.unlock()
        guard let snapshot = try? TranscriptFileSnapshot.read(at: path) else { return cached }
        if cached?.snapshot == snapshot { return cached }
        let fields: [String: String]
        do {
            if path.hasSuffix(".jsonl") {
                let reader = try TranscriptFileReader(path: path, includeFinalLine: true)
                var header: [String: String] = [:]
                while let data = try reader.readNext() {
                    guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let id = json["sessionId"] as? String else { continue }
                    header = ["sessionId": id]
                    for key in ["projectHash", "startTime"] { header[key] = json[key] as? String }
                    break
                }
                fields = header
            } else {
                fields = try JSONMetadataReader(path: path).readStringFields(["sessionId", "projectHash", "startTime", "lastUpdated"])
            }
            guard try TranscriptFileSnapshot.read(at: path) == snapshot else { return cached }
        } catch { return cached }
        let fallback = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        guard !path.hasSuffix(".jsonl") || fields["sessionId"] != nil else { return cached }
        let value = CachedMetadata(snapshot: snapshot,
                                   metadata: Metadata(sessionId: fields["sessionId"] ?? fallback,
                                                      projectHash: fields["projectHash"],
                                                      startTime: TranscriptParserCommons.parseISOTimestamp(fields["startTime"])))
        cacheLock.lock()
        metadataCache[path] = value
        metadataReads += 1
        cacheLock.unlock()
        return value
    }

    func scanSessions() -> [Session] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: tmpDirectory) else { return [] }

        let projectRootsByHash = loadProjectRootsByHash()
        let bucketURLs = (try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: tmpDirectory),
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        var sessionsById: [String: Session] = [:]
        var seenPaths: Set<String> = []

        for bucketURL in bucketURLs {
            let chatsURL = bucketURL.appendingPathComponent("chats", isDirectory: true)
            guard fm.fileExists(atPath: chatsURL.path) else { continue }

            let chatFiles = (try? fm.contentsOfDirectory(
                at: chatsURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []

            let supportedExtensions: Set<String> = ["json", "jsonl"]
            for chatFile in chatFiles where supportedExtensions.contains(chatFile.pathExtension) {
                seenPaths.insert(chatFile.path)
                guard let cached = metadata(at: chatFile.path) else { continue }
                let stored = cached.metadata

                let fileSize = cached.snapshot.size
                guard fileSize > 0 else { continue }

                let bucketName = bucketURL.lastPathComponent
                let projectPath = resolveProjectPath(
                    bucketName: bucketName,
                    projectHash: stored.projectHash,
                    projectRootsByHash: projectRootsByHash
                )
                let lastModified = cached.snapshot.modifiedAt
                let cwd = projectPath.hasPrefix("/") ? projectPath : nil

                let session = Session(
                    id: stored.sessionId,
                    externalID: stored.sessionId,
                    provider: "gemini",
                    projectPath: projectPath,
                    filePath: chatFile.path,
                    startTime: stored.startTime,
                    lastModified: lastModified,
                    fileSize: fileSize,
                    cwd: cwd
                )

                if let existing = sessionsById[stored.sessionId] {
                    if shouldReplace(existing: existing, with: session) {
                        sessionsById[stored.sessionId] = session
                    }
                } else {
                    sessionsById[stored.sessionId] = session
                }
            }
        }

        cacheLock.lock()
        metadataCache = metadataCache.filter { seenPaths.contains($0.key) }
        cacheLock.unlock()
        return sessionsById.values.sorted { $0.lastModified > $1.lastModified }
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

    private func loadProjectRootsByHash() -> [String: String] {
        let fm = FileManager.default
        guard let directories = try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: historyDirectory),
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return [:]
        }

        var signature: [String: Date] = [:]
        var rootFiles: [(String, URL)] = []
        for directory in directories {
            let rootFile = directory.appendingPathComponent(".project_root")
            guard fm.fileExists(atPath: rootFile.path) else { continue }
            let modifiedAt = (try? rootFile.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? ((try? fm.attributesOfItem(atPath: rootFile.path)[.modificationDate]) as? Date)
                ?? .distantPast
            signature[rootFile.path] = modifiedAt
            rootFiles.append((rootFile.path, rootFile))
        }

        cacheLock.lock()
        if signature == cachedRootFilesSignature {
            let cached = cachedProjectRootsByHash
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var roots: [String: String] = [:]
        for (_, rootFile) in rootFiles {
            guard let data = fm.contents(atPath: rootFile.path),
                  let rawRoot = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawRoot.isEmpty else {
                continue
            }
            roots[sha256(rawRoot)] = rawRoot
        }

        cacheLock.lock()
        cachedRootFilesSignature = signature
        cachedProjectRootsByHash = roots
        cacheLock.unlock()
        return roots
    }

    private func resolveProjectPath(bucketName: String, projectHash: String?, projectRootsByHash: [String: String]) -> String {
        if let projectHash, let root = projectRootsByHash[projectHash] {
            return root
        }

        let historyRootFile = ((historyDirectory as NSString).appendingPathComponent(bucketName) as NSString)
            .appendingPathComponent(".project_root")
        if let data = FileManager.default.contents(atPath: historyRootFile),
           let root = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty {
            return root
        }

        return bucketName
    }

    private func sha256(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
