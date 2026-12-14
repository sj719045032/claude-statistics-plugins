import XCTest
import CryptoKit
import Darwin
import Foundation
import ClaudeStatisticsKit

// Run each mode in a separate process with /usr/bin/time -l to compare peak
// memory and CPU for equivalent stats + quick + index work on the same file.
if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--measure" {
    let provider = CommandLine.arguments[2]
    let mode = CommandLine.arguments[3]
    let path = CommandLine.arguments[4]
    precondition(["gemini", "codex"].contains(provider) && ["legacy", "checkpoint"].contains(mode))
    do {
        let snapshot = try TranscriptFileSnapshot.read(at: path)
        let start = Date()
        let stats: SessionStats
        let quick: SessionQuickStats
        let indexCount: Int
        var stateBytes = 0
        if mode == "checkpoint" {
            let result = provider == "gemini"
                ? try GeminiTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: nil)
                : try CodexTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: nil)
            guard let result else { throw NSError(domain: "Missing result", code: 1) }
            stats = result.stats
            quick = result.quickStats
            if case .replaceIdentified(let entries) = result.searchIndex { indexCount = entries.count } else { indexCount = 0 }
            stateBytes = result.checkpoint.state.count
        } else if provider == "gemini" {
            quick = GeminiTranscriptParser.shared.parseSessionQuick(at: path)
            stats = GeminiTranscriptParser.shared.parseSession(at: path)
            indexCount = GeminiTranscriptParser.shared.parseSearchIndexMessages(at: path).count
        } else {
            quick = CodexTranscriptParser.shared.parseSessionQuick(at: path)
            stats = CodexTranscriptParser.shared.parseSession(at: path)
            indexCount = CodexTranscriptParser.shared.parseSearchIndexMessages(at: path).count
        }
        guard try TranscriptFileSnapshot.read(at: path) == snapshot else { throw TranscriptFileReader.ReadError.changedDuringRead }
        print("provider=\(provider) mode=\(mode) bytes=\(snapshot.size) elapsed=\(Date().timeIntervalSince(start)) tokens=\(stats.totalTokens) quick_tokens=\(quick.totalTokens) index_rows=\(indexCount) state_bytes=\(stateBytes)")
        exit(0)
    } catch {
        print("FAIL measure error=\(type(of: error))")
        exit(1)
    }
}

// Content-free digest of the transcript rows a provider produces, so the same
// files can be compared across two builds of the parser. Prints a hash, never
// transcript text. Run with: --messages <gemini|codex> <file...>
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--messages" {
    let provider = CommandLine.arguments[2]
    precondition(provider == "gemini" || provider == "codex")
    for path in CommandLine.arguments.dropFirst(3) {
        guard let snapshot = try? TranscriptFileSnapshot.read(at: path) else {
            print("FAIL missing \(path)")
            continue
        }
        let start = Date()
        let messages = provider == "gemini"
            ? GeminiTranscriptParser.shared.parseMessages(at: path)
            : CodexTranscriptParser.shared.parseMessages(at: path)
        let elapsed = Date().timeIntervalSince(start)
        var hasher = SHA256()
        var retained = 0
        for message in messages {
            let line = [message.id, message.role, message.text, message.toolName ?? "",
                        message.toolDetail ?? "", message.editOldString ?? "",
                        message.editNewString ?? "",
                        message.timestamp.map { String($0.timeIntervalSince1970) } ?? "",
                        message.imagePaths.joined(separator: ",")].joined(separator: "\u{1}")
            hasher.update(data: Data(line.utf8))
            retained += message.text.utf8.count + (message.toolDetail?.utf8.count ?? 0)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        print("MESSAGES \(URL(fileURLWithPath: path).lastPathComponent) bytes=\(snapshot.size) rows=\(messages.count) retained=\(retained) elapsed=\(elapsed) digest=\(digest)")
    }
    exit(0)
}

// Isolate the shared record reader: drain it and discard, so a peak-memory
// measurement attributes cost to reading versus to a provider's accumulation.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--scan" {
    let path = CommandLine.arguments[2]
    do {
        let reader = try CheckpointedJSONLReader(path: path, checkpoint: nil)
        var records = 0
        var keys = 0
        while let record = try reader.readNext() {
            records += 1
            keys += record.value.count
        }
        print("SCAN records=\(records) keys=\(keys)")
        exit(0)
    } catch {
        print("FAIL scan error=\(type(of: error))")
        exit(1)
    }
}

// Reader only, no JSON: separates record IO from decoding in a peak measurement.
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--scanraw" {
    let path = CommandLine.arguments[2]
    do {
        let reader = try TranscriptFileReader(path: path, includeFinalLine: true)
        var records = 0
        var bytes = 0
        while let record = try reader.readNext() {
            records += 1
            bytes += record.count
        }
        print("SCANRAW records=\(records) bytes=\(bytes)")
        exit(0)
    } catch {
        print("FAIL scanraw error=\(type(of: error))")
        exit(1)
    }
}

// Cost of what a Codex state-database change triggers, on the real database,
// read-only: a full scan versus the consumed-column digest that now gates it.
// Run with: --codex-metadata [iterations]
if CommandLine.arguments.count >= 2, CommandLine.arguments[1] == "--codex-metadata" {
    let iterations = CommandLine.arguments.count >= 3 ? Int(CommandLine.arguments[2]) ?? 50 : 50
    let scanner = CodexSessionScanner.shared
    let sessions = scanner.scanSessions()   // warm the cached handle
    let digestRows = scanner.metadataDigest()?.rows ?? -1
    var start = Date()
    for _ in 0..<iterations { _ = scanner.scanSessions() }
    let scanMs = Date().timeIntervalSince(start) * 1000 / Double(iterations)
    start = Date()
    for _ in 0..<iterations { _ = scanner.metadataDigest() }
    let digestMs = Date().timeIntervalSince(start) * 1000 / Double(iterations)
    print("CODEX-METADATA sessions=\(sessions.count) rows=\(digestRows) iterations=\(iterations) " +
          "scan_ms=\(String(format: "%.3f", scanMs)) digest_ms=\(String(format: "%.3f", digestMs)) " +
          "unchanged_rescan=\(scanner.needsRescan(for: [CodexSessionScanner.codexStateDBPath + "-wal"]))")
    exit(0)
}

// Outline cost alone — no whole-file parse in the same process — so a peak
// measurement attributes only the paging path. Run with:
//   --outline <gemini|codex> <file>
if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--outline" {
    let provider = CommandLine.arguments[2]
    let path = CommandLine.arguments[3]
    precondition(provider == "gemini" || provider == "codex")
    do {
        let bytes = try TranscriptFileSnapshot.read(at: path).size
        let start = Date()
        let outline = provider == "gemini" ? try GeminiTranscriptParser.shared.loadTranscriptOutline(at: path)
                                           : try CodexTranscriptParser.shared.loadTranscriptOutline(at: path)
        let outlineSeconds = Date().timeIntervalSince(start)
        let page = Array(outline.entries.prefix(40))
        let pageStart = Date()
        let rows = provider == "gemini" ? try GeminiTranscriptParser.shared.loadTranscriptPage(at: path, entries: page)
                                        : try CodexTranscriptParser.shared.loadTranscriptPage(at: path, entries: page)
        let pageMs = Date().timeIntervalSince(pageStart) * 1000
        print("OUTLINE bytes=\(bytes) rows=\(outline.entries.count) outline_seconds=\(String(format: "%.3f", outlineSeconds)) " +
              "first_page_rows=\(rows.count) first_page_ms=\(String(format: "%.1f", pageMs)) " +
              "first_page_bytes=\(page.reduce(Int64(0)) { $0 + $1.locator.byteCount })")
        exit(0)
    } catch {
        print("FAIL outline error=\(type(of: error))")
        exit(1)
    }
}

// Transcript paging against the whole-file parse on real files: row digests
// must match, and the report shows what one page costs versus the file.
// Run with: --paging <gemini|codex> <file...>
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--paging" {
    let provider = CommandLine.arguments[2]
    precondition(provider == "gemini" || provider == "codex")
    func digest(_ messages: [TranscriptDisplayMessage]) -> String {
        var hasher = SHA256()
        for message in messages {
            let line = [message.id, message.role, message.text, message.toolName ?? "", message.toolDetail ?? "",
                        message.editOldString ?? "", message.editNewString ?? "",
                        message.timestamp.map { String($0.timeIntervalSince1970) } ?? "",
                        message.imagePaths.joined(separator: ",")].joined(separator: "\u{1}")
            hasher.update(data: Data(line.utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    var failures = 0
    for path in CommandLine.arguments.dropFirst(3) {
        let bytes = (try? TranscriptFileSnapshot.read(at: path).size) ?? 0
        let whole = provider == "gemini" ? GeminiTranscriptParser.shared.parseMessages(at: path)
                                         : CodexTranscriptParser.shared.parseMessages(at: path)
        let outlineStart = Date()
        let outline: TranscriptOutline
        do {
            outline = provider == "gemini" ? try GeminiTranscriptParser.shared.loadTranscriptOutline(at: path)
                                           : try CodexTranscriptParser.shared.loadTranscriptOutline(at: path)
        } catch {
            print("FALLBACK \(URL(fileURLWithPath: path).lastPathComponent) bytes=\(bytes) error=\(type(of: error))")
            continue
        }
        let outlineSeconds = Date().timeIntervalSince(outlineStart)
        var rebuilt: [TranscriptDisplayMessage] = []
        for start in stride(from: 0, to: outline.entries.count, by: 40) {
            let slice = Array(outline.entries[start..<min(start + 40, outline.entries.count)])
            rebuilt += (try? (provider == "gemini"
                ? GeminiTranscriptParser.shared.loadTranscriptPage(at: path, entries: slice)
                : CodexTranscriptParser.shared.loadTranscriptPage(at: path, entries: slice))) ?? []
        }
        let firstPage = outline.entries.prefix(40).reduce(Int64(0)) { $0 + $1.locator.byteCount }
        let equal = digest(rebuilt) == digest(whole)
        if !equal { failures += 1 }
        print("\(equal ? "PASS" : "FAIL") \(URL(fileURLWithPath: path).lastPathComponent) bytes=\(bytes) rows=\(whole.count) " +
              "outline_seconds=\(String(format: "%.3f", outlineSeconds)) first_page_bytes=\(firstPage)")
    }
    exit(failures == 0 ? 0 : 1)
}

// Read-only real-data comparison. Print only metrics, never transcript text.
// Run the compiled executable with: --compare <gemini|codex> <file...>
if CommandLine.arguments.count >= 4, CommandLine.arguments[1] == "--compare" {
    let provider = CommandLine.arguments[2]
    precondition(provider == "gemini" || provider == "codex")
    var failures = 0
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    for path in CommandLine.arguments.dropFirst(3) {
        do {
            let snapshot = try TranscriptFileSnapshot.read(at: path)
            let start = Date()
            let parsed = provider == "gemini"
                ? try GeminiTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: nil)
                : try CodexTranscriptParser.shared.parseCheckpoint(at: path, checkpoint: nil)
            guard let parsed else { throw NSError(domain: "Missing result", code: 1) }
            let streamed = Date().timeIntervalSince(start)
            let legacyStart = Date()
            let legacy = provider == "gemini" ? GeminiTranscriptParser.shared.parseSession(at: path) : CodexTranscriptParser.shared.parseSession(at: path)
            let legacyTime = Date().timeIntervalSince(legacyStart)
            let legacyIndex = provider == "gemini" ? GeminiTranscriptParser.shared.parseSearchIndexMessages(at: path) : CodexTranscriptParser.shared.parseSearchIndexMessages(at: path)
            guard try TranscriptFileSnapshot.read(at: path) == snapshot else {
                print("SKIP changed source \(URL(fileURLWithPath: path).lastPathComponent)")
                continue
            }
            let statsMatch = try encoder.encode(parsed.stats) == encoder.encode(legacy)
            let entries: [IdentifiedSearchIndexMessage]
            if case .replaceIdentified(let values) = parsed.searchIndex { entries = values } else { entries = [] }
            let indexMatch = entries.map { $0.message.role + ":" + $0.message.content }.sorted() == legacyIndex.map { $0.role + ":" + $0.content }.sorted()
            if !statsMatch || !indexMatch { failures += 1 }
            print("\(statsMatch && indexMatch ? "PASS" : "FAIL") \(provider) bytes=\(snapshot.size) stream_seconds=\(streamed) legacy_stats_seconds=\(legacyTime) state_bytes=\(parsed.checkpoint.state.count) index_rows=\(entries.count) stats_equal=\(statsMatch) index_equal=\(indexMatch)")
        } catch {
            failures += 1
            print("FAIL \(provider) error=\(type(of: error))")
        }
    }
    exit(failures == 0 ? 0 : 1)
}

let suite = XCTestSuite(name: "ProviderParserTests")
suite.addTest(AntigravityCheckpointTests.defaultTestSuite)
suite.addTest(GeminiCheckpointTests.defaultTestSuite)
suite.addTest(CodexCheckpointTests.defaultTestSuite)
suite.addTest(CodexMetadataRescanTests.defaultTestSuite)
suite.addTest(ProviderTranscriptPagingTests.defaultTestSuite)
suite.run()
exit(suite.testRun?.hasSucceeded == true && suite.testRun!.executionCount > 0 ? 0 : 1)
