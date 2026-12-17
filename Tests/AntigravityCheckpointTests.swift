import ClaudeStatisticsKit
import Foundation
import SQLite3
import XCTest

private struct StubHookHelper: HookHelperContext {
    func canonicalTerminalName(_ raw: String?) -> String? { raw }
    func resolvedHookCWD(payload: [String: Any]) -> String? { payload["cwd"] as? String }
    func detectTerminalContext(
        event: String,
        terminalName: String?,
        cwd: String?,
        ghosttyFrontmostEvents: Set<String>
    ) -> HookTerminalContext {
        HookTerminalContext()
    }
    func baseMessage(
        providerId: String,
        event: String,
        status: String,
        notificationType: String?,
        payload: [String: Any],
        cwd: String?,
        terminalName: String?,
        terminalContext: HookTerminalContext
    ) -> [String: Any] {
        var msg: [String: Any] = [
            "provider": providerId,
            "event": event,
            "status": status,
        ]
        if let cwd { msg["cwd"] = cwd }
        return msg
    }
}

final class AntigravityCheckpointTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("antigravity-plugin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testScannerReadsSQLiteSummariesAndSubagentHierarchy() throws {
        let desktopRoot = tempDir.appendingPathComponent("antigravity", isDirectory: true)
        let cliRoot = tempDir.appendingPathComponent("antigravity-cli", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cliRoot, withIntermediateDirectories: true)

        let dbPath = desktopRoot.appendingPathComponent("conversation_summaries.db").path
        try createSummariesDB(at: dbPath, rows: [
            (
                id: "parent-1",
                title: "Refactor Parser",
                uris: #"["file:///Users/dev/project-a"]"#,
                modified: "2026-12-02 02:05:27.013814+00:00",
                parentId: "",
                depth: 0,
                agentName: ""
            ),
            (
                id: "child-1",
                title: "",
                uris: #"["file:///Users/dev/project-a"]"#,
                modified: "2026-12-02 02:04:00+00:00",
                parentId: "parent-1",
                depth: 1,
                agentName: "Codebase Researcher"
            ),
        ])

        try writeTranscript(root: desktopRoot, sessionID: "parent-1", lines: [sampleUserLine(step: 0, text: "Hi")])
        try writeTranscript(root: desktopRoot, sessionID: "child-1", lines: [sampleUserLine(step: 0, text: "Research")])
        try writeTranscript(root: cliRoot, sessionID: "cli-only-1", lines: [sampleUserLine(step: 0, text: "CLI task")])

        let scanner = AntigravitySessionScanner(roots: [desktopRoot.path, cliRoot.path])
        let sessions = scanner.scanSessions()
        XCTAssertEqual(sessions.count, 3)

        let parent = try XCTUnwrap(sessions.first(where: { $0.id == "parent-1" }))
        XCTAssertEqual(parent.provider, "antigravity")
        XCTAssertEqual(parent.projectPath, "/Users/dev/project-a")
        XCTAssertEqual(parent.cwd, "/Users/dev/project-a")
        XCTAssertEqual(parent.metadata["antigravity.surface"], "desktop")
        XCTAssertEqual(scanner.title(forSessionID: "parent-1"), "Refactor Parser")

        let child = try XCTUnwrap(sessions.first(where: { $0.id == "child-1" }))
        XCTAssertEqual(child.metadata["session.relationship.parentID"], "parent-1")
        XCTAssertEqual(child.metadata["session.relationship.agentDepth"], "1")
        XCTAssertEqual(child.metadata["session.relationship.agentNickname"], "Codebase Researcher")

        let cliSession = try XCTUnwrap(sessions.first(where: { $0.id == "cli-only-1" }))
        XCTAssertEqual(cliSession.metadata["antigravity.surface"], "cli")
        XCTAssertEqual(cliSession.projectPath, "Antigravity")

        // Unchanged DB should not trigger a rescan.
        XCTAssertFalse(scanner.shouldRescan(for: [dbPath + "-wal"]))
    }

    func testScannerReadsWALModeInheritsWorkspaceAndRetainsLastGoodSummaries() throws {
        let desktopRoot = tempDir.appendingPathComponent("antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: desktopRoot, withIntermediateDirectories: true)

        let dbPath = desktopRoot.appendingPathComponent("conversation_summaries.db").path
        try createSummariesDB(at: dbPath, walMode: true, rows: [
            (
                id: "root-1",
                title: "Audit Workspace",
                uris: #"["file:///Users/dev/project-b"]"#,
                modified: "2026-12-14 08:40:00+00:00",
                parentId: "",
                depth: 0,
                agentName: ""
            ),
            (
                id: "sub-1",
                title: "",
                uris: "",
                modified: "2026-12-14 08:41:00+00:00",
                parentId: "root-1",
                depth: 1,
                agentName: "research"
            ),
        ])

        // Keep an active WAL writer open with an uncheckpointed write, matching Antigravity.app.
        var writerDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &writerDB), SQLITE_OK)
        defer { if let writerDB { sqlite3_close(writerDB) } }
        XCTAssertEqual(sqlite3_exec(writerDB, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK)
        let insertLiveSQL = """
            INSERT INTO conversation_summaries
            (conversation_id, title, workspace_uris, last_modified_time, parent_conversation_id, nesting_depth, agent_name)
            VALUES ('sub-2', '', '', '2026-12-14 08:42:00+00:00', 'sub-1', 2, 'security-audit-reader');
        """
        XCTAssertEqual(sqlite3_exec(writerDB, insertLiveSQL, nil, nil, nil), SQLITE_OK)

        try writeTranscript(root: desktopRoot, sessionID: "root-1", lines: [sampleUserLine(step: 0, text: "Start")])
        try writeTranscript(root: desktopRoot, sessionID: "sub-1", lines: [sampleUserLine(step: 0, text: "Child")])
        try writeTranscript(root: desktopRoot, sessionID: "sub-2", lines: [sampleUserLine(step: 0, text: "Grandchild")])

        let scanner = AntigravitySessionScanner(roots: [desktopRoot.path])
        let sessions = scanner.scanSessions()
        XCTAssertEqual(sessions.count, 3)

        let sub1 = try XCTUnwrap(sessions.first(where: { $0.id == "sub-1" }))
        XCTAssertEqual(sub1.projectPath, "/Users/dev/project-b")
        XCTAssertEqual(sub1.cwd, "/Users/dev/project-b")
        XCTAssertEqual(sub1.metadata["session.relationship.parentID"], "root-1")
        XCTAssertEqual(scanner.agentName(forSessionID: "sub-1"), "research")

        let sub2 = try XCTUnwrap(sessions.first(where: { $0.id == "sub-2" }))
        XCTAssertEqual(sub2.projectPath, "/Users/dev/project-b")
        XCTAssertEqual(sub2.metadata["session.relationship.parentID"], "sub-1")
        XCTAssertEqual(sub2.metadata["session.relationship.agentDepth"], "2")
        XCTAssertEqual(scanner.agentName(forSessionID: "sub-2"), "security-audit-reader")

        // Close writer and simulate a corrupted/unreadable DB: scanner must keep last-known-good
        // summaries rather than wiping workspaces/subagent parent links, and shouldRescan must not thrash.
        sqlite3_close(writerDB)
        writerDB = nil
        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        try Data("not-a-sqlite-file".utf8).write(to: URL(fileURLWithPath: dbPath))

        XCTAssertFalse(scanner.shouldRescan(for: [dbPath + "-wal"]))
        let retained = scanner.scanSessions()
        let retainedSub1 = try XCTUnwrap(retained.first(where: { $0.id == "sub-1" }))
        XCTAssertEqual(retainedSub1.projectPath, "/Users/dev/project-b")
        XCTAssertEqual(retainedSub1.metadata["session.relationship.parentID"], "root-1")
    }

    func testCheckpointIncrementalMatchesWholeParseAndPaging() throws {
        let root = tempDir.appendingPathComponent("antigravity", isDirectory: true)
        let initialLines = [
            sampleUserLine(step: 0, text: "Fix the bug in parser"),
            samplePlannerLine(
                step: 1,
                model: "gemini-4-neon-high",
                inputTokens: 1200,
                cacheReadTokens: 300,
                outputTokens: 180,
                content: "Checking the file now.",
                thinking: "Need to inspect parser.",
                toolCalls: [
                    #"{"name":"read_file","args":{"Path":"\"/tmp/foo.swift\""}}"#,
                    #"{"name":"edit_file","args":{"Path":"\"/tmp/foo.swift\"","Target":"\"old\"","Replacement":"\"new\""}}"#,
                ]
            ),
            #"{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-02T01:38:45Z","content":"OK"}"#,
            #"{"step_index":3,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-02T01:38:46Z","content":"internal system notice"}"#,
        ]
        let transcriptPath = try writeTranscript(root: root, sessionID: "sess-1", lines: initialLines)

        let parser = AntigravityTranscriptParser.shared
        let firstUpdate = try XCTUnwrap(parser.parseCheckpoint(at: transcriptPath, checkpoint: nil))
        XCTAssertEqual(firstUpdate.stats.userMessageCount, 1)
        XCTAssertEqual(firstUpdate.stats.assistantMessageCount, 1)
        XCTAssertEqual(firstUpdate.stats.totalInputTokens, 1200)
        XCTAssertEqual(firstUpdate.stats.cacheReadTokens, 300)
        XCTAssertEqual(firstUpdate.stats.totalOutputTokens, 180)
        XCTAssertEqual(firstUpdate.stats.model, "gemini-4-neon-high")
        XCTAssertEqual(firstUpdate.stats.lastPrompt, "Fix the bug in parser")
        XCTAssertEqual(firstUpdate.stats.lastToolName, "Edit")
        XCTAssertEqual(firstUpdate.stats.lastToolSummary, "/tmp/foo.swift")

        // Unchanged file returns nil.
        XCTAssertNil(try parser.parseCheckpoint(at: transcriptPath, checkpoint: firstUpdate.checkpoint))

        // Append a second turn and verify incremental checkpoint matches fresh full parse.
        let appendedLines = [
            sampleUserLine(step: 4, text: "Now run tests"),
            samplePlannerLine(
                step: 5,
                model: "gemini-4-hydrogen-tiered-high",
                inputTokens: 500,
                cacheReadTokens: 1000,
                outputTokens: 90,
                content: "All tests pass.",
                thinking: nil,
                toolCalls: [
                    #"{"name":"run_command","args":{"CommandLine":"\"swift test\""}}"#,
                ]
            ),
        ]
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: transcriptPath))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((appendedLines.joined(separator: "\n") + "\n").utf8))
        try handle.close()

        let incrementalUpdate = try XCTUnwrap(parser.parseCheckpoint(at: transcriptPath, checkpoint: firstUpdate.checkpoint))
        let legacyStats = parser.parseSession(at: transcriptPath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        XCTAssertEqual(try encoder.encode(incrementalUpdate.stats), try encoder.encode(legacyStats))
        XCTAssertEqual(incrementalUpdate.stats.userMessageCount, 2)
        XCTAssertEqual(incrementalUpdate.stats.assistantMessageCount, 2)
        XCTAssertEqual(incrementalUpdate.stats.totalInputTokens, 1700)
        XCTAssertEqual(incrementalUpdate.stats.cacheReadTokens, 1300)
        XCTAssertEqual(incrementalUpdate.stats.totalOutputTokens, 270)
        XCTAssertGreaterThan(incrementalUpdate.quickStats.estimatedCost, 0)

        // Verify paged transcript outline + page materialization equals whole-file parseMessages.
        let wholeMessages = parser.parseMessages(at: transcriptPath)
        let outline = try parser.loadTranscriptOutline(at: transcriptPath)
        let pagedMessages = try parser.loadTranscriptPage(at: transcriptPath, entries: outline.entries)
        XCTAssertEqual(pagedMessages.map(\.id), wholeMessages.map(\.id))
        XCTAssertEqual(pagedMessages.map(\.text), wholeMessages.map(\.text))
        XCTAssertEqual(pagedMessages.map(\.toolName), wholeMessages.map(\.toolName))
        let editRow = try XCTUnwrap(pagedMessages.first(where: { $0.toolName == "Edit" }))
        XCTAssertEqual(editRow.editOldString, "old")
        XCTAssertEqual(editRow.editNewString, "new")
    }

    func testHookInstallerPreservesExistingHooksAndUninstallsCleanly() throws {
        let hooksURL = tempDir.appendingPathComponent("hooks.json")
        let existing: [String: Any] = [
            "user-lint": [
                "PostToolUse": [[
                    "matcher": "edit_file",
                    "hooks": [["type": "command", "command": "./lint.sh"]],
                ]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: existing).write(to: hooksURL)

        let installer = AntigravityHookInstaller(
            hooksConfigPath: hooksURL.path,
            baseCommandOverride: "/tmp/claude-stats-hook --claude-stats-hook-provider antigravity"
        )
        XCTAssertFalse(installer.isInstalled)

        let installed = expectation(description: "install")
        Task {
            _ = try await installer.install()
            installed.fulfill()
        }
        wait(for: [installed], timeout: 5)
        XCTAssertTrue(installer.isInstalled)

        let afterInstall = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any]
        )
        XCTAssertNotNil(afterInstall["user-lint"])
        XCTAssertNotNil(afterInstall[AntigravityHookInstaller.hookEntryName])

        let uninstalled = expectation(description: "uninstall")
        Task {
            _ = try await installer.uninstall()
            uninstalled.fulfill()
        }
        wait(for: [uninstalled], timeout: 5)
        XCTAssertFalse(installer.isInstalled)

        let afterUninstall = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: hooksURL)) as? [String: Any]
        )
        XCTAssertNotNil(afterUninstall["user-lint"])
        XCTAssertNil(afterUninstall[AntigravityHookInstaller.hookEntryName])
    }

    func testHookNormalizerMapsCamelCasePayloadsAndTailScansTranscript() throws {
        let root = tempDir.appendingPathComponent("antigravity", isDirectory: true)
        let transcriptPath = try writeTranscript(root: root, sessionID: "conv-42", lines: [
            sampleUserLine(step: 0, text: "Check status"),
            samplePlannerLine(
                step: 1,
                model: "gemini-4-neon-high",
                inputTokens: 100,
                cacheReadTokens: 0,
                outputTokens: 50,
                content: "Everything is green.",
                thinking: nil,
                toolCalls: []
            ),
        ])

        let helper = StubHookHelper()
        let preEnv = try XCTUnwrap(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "PreInvocation",
                "conversationId": "conv-42",
                "workspacePaths": ["/Users/dev/app"],
                "lastUserInput": "<USER_REQUEST>\nDeploy now\n</USER_REQUEST>",
            ],
            helper: helper
        ))
        XCTAssertEqual(preEnv.message["event"] as? String, "UserPromptSubmit")
        XCTAssertEqual(preEnv.message["session_id"] as? String, "conv-42")
        XCTAssertEqual(preEnv.message["prompt_text"] as? String, "Deploy now")
        XCTAssertEqual(preEnv.message["cwd"] as? String, "/Users/dev/app")

        let toolEnv = try XCTUnwrap(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "PostToolUse",
                "conversationId": "conv-42",
                "cwd": "/Users/dev/app",
                "transcriptPath": transcriptPath,
                "toolCall": [
                    "id": "tc-1",
                    "name": "run_command",
                    "args": ["CommandLine": "npm test"],
                ],
            ],
            helper: helper
        ))
        XCTAssertEqual(toolEnv.message["event"] as? String, "PostToolUse")
        XCTAssertEqual(toolEnv.message["tool_name"] as? String, "bash")
        XCTAssertEqual(toolEnv.message["tool_use_id"] as? String, "tc-1")
        XCTAssertEqual(toolEnv.message["commentary_text"] as? String, "Everything is green.")

        let stopEnv = try XCTUnwrap(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "Stop",
                "conversationId": "conv-42",
                "cwd": "/Users/dev/app",
                "transcriptPath": transcriptPath,
                "terminationReason": "NO_TOOL_CALL",
            ],
            helper: helper
        ))
        XCTAssertEqual(stopEnv.message["event"] as? String, "Stop")
        XCTAssertEqual(stopEnv.message["status"] as? String, "waiting_for_input")
        XCTAssertEqual(stopEnv.message["commentary_text"] as? String, "Everything is green.")
    }

    func testHookNormalizerDropsSubagentsAndReplacesInternalConfigCWD() throws {
        let root = tempDir.appendingPathComponent("antigravity", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dbPath = root.appendingPathComponent("conversation_summaries.db").path
        try createSummariesDB(at: dbPath, walMode: true, rows: [
            (
                id: "root-conv",
                title: "Main Scan",
                uris: "",
                modified: "2026-12-15 02:30:00+00:00",
                parentId: "",
                depth: 0,
                agentName: ""
            ),
            (
                id: "db-subagent",
                title: "",
                uris: "",
                modified: "2026-12-15 02:31:00+00:00",
                parentId: "root-conv",
                depth: 1,
                agentName: "security-audit-reader"
            ),
        ])
        let subagentTranscript = try writeTranscript(root: root, sessionID: "db-subagent", lines: [
            samplePlannerLine(
                step: 0,
                model: "gemini-4-neon-high",
                inputTokens: 100,
                cacheReadTokens: 0,
                outputTokens: 20,
                content: "Scanning...",
                thinking: nil,
                toolCalls: []
            ),
        ])

        let helper = StubHookHelper()

        // 1. Direct parentConversationId in payload is dropped immediately.
        XCTAssertNil(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "SessionStart",
                "conversationId": "sub-inline",
                "parentConversationId": "root-conv",
                "cwd": "/Users/dev/.gemini/config",
            ],
            helper: helper
        ))

        // 2. rootConversationId != conversationId is dropped immediately.
        XCTAssertNil(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "PreToolUse",
                "conversationId": "sub-root-mismatch",
                "rootConversationId": "root-conv",
            ],
            helper: helper
        ))

        // 3. Payload omitting parent fields falls back to sibling conversation_summaries.db lookup.
        XCTAssertNil(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "Stop",
                "conversationId": "db-subagent",
                "transcriptPath": subagentTranscript,
                "cwd": "/Users/dev/.gemini/config",
            ],
            helper: helper
        ))

        // 4. Root conversation with internal ~/.gemini/config cwd falls back to "Antigravity".
        let rootEnv = try XCTUnwrap(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "PreInvocation",
                "conversationId": "root-conv",
                "cwd": "/Users/dev/.gemini/config",
                "lastUserInput": "继续扫描吧",
            ],
            helper: helper
        ))
        XCTAssertEqual(rootEnv.message["cwd"] as? String, "Antigravity")

        // 5. workspacePaths takes precedence over internal ~/.gemini/config cwd.
        let workspaceEnv = try XCTUnwrap(AntigravityHookNormalizer.shared.normalize(
            payload: [
                "hookEventName": "PreInvocation",
                "conversationId": "root-conv",
                "cwd": "/Users/dev/.gemini/config",
                "workspacePaths": ["/Users/dev/Signatures-Next"],
                "lastUserInput": "ok",
            ],
            helper: helper
        ))
        XCTAssertEqual(workspaceEnv.message["cwd"] as? String, "/Users/dev/Signatures-Next")
        if let resolvedPID = AntigravityHookNormalizer.resolveLongLivedHostPID() {
            XCTAssertGreaterThan(resolvedPID, 1)
            XCTAssertEqual(workspaceEnv.message["pid"] as? Int, Int(resolvedPID))
        }
    }

    func testUsageServiceParsesAgyUsageJSONAndOrdersBuckets() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.8245,
                      "reset_time": "2026-12-21T01:26:11Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.4196,
                      "reset_time": "2026-12-14T11:11:15Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.3011,
                      "reset_time": "2026-12-18T02:26:59Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1.0
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let usage = try AntigravityUsageService.parseUsageResponse(Data(json.utf8))
        let buckets = try XCTUnwrap(usage.providerBuckets)
        XCTAssertEqual(buckets.map(\.id), ["gemini-5h", "gemini-weekly", "3p-5h", "3p-weekly"])
        XCTAssertEqual(buckets.map(\.title), ["Gemini 5h", "Gemini 7d", "Claude & GPT 5h", "Claude & GPT 7d"])
        XCTAssertEqual(buckets[0].remainingPercentage, 41.96, accuracy: 0.01)
        XCTAssertEqual(buckets[0].resetsAt, "2026-12-14T11:11:15Z")
        XCTAssertEqual(buckets[2].remainingPercentage, 100.0, accuracy: 0.01)
        XCTAssertNil(buckets[2].resetsAt)

        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).utilization, 58.04, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(usage.fiveHour).resetsAt, "2026-12-14T11:11:15Z")
        XCTAssertEqual(try XCTUnwrap(usage.sevenDay).utilization, 17.55, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(usage.sevenDay).resetsAt, "2026-12-21T01:26:11Z")

        let segments = AntigravityProvider.shared.menuBarStripSegments(from: usage)
        XCTAssertEqual(segments.map(\.prefix), ["5h", "7d", "3P"])
        XCTAssertEqual(segments.map(\.value), ["58%", "18%", "70%"])

        // Auth failure payload maps to AntigravityUsageError.notLoggedIn with recovery guidance
        let authErrorJSON = #"{"status":"ERROR","error":"Not logged in. Please run agy login."}"#
        XCTAssertThrowsError(try AntigravityUsageService.parseUsageResponse(Data(authErrorJSON.utf8))) { err in
            XCTAssertEqual(err as? AntigravityUsageError, .notLoggedIn)
            XCTAssertNotNil((err as? LocalizedError)?.recoverySuggestion)
        }
        XCTAssertNotNil(AntigravityUsageError.cliNotFound.recoverySuggestion)
    }

    func testWorkflowSubagentParentRecoveredFromRawSummary() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ag-workflow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let parentID = "7ff8e29f-d1a3-4ea5-bec9-d1c9afeedb7a"
        let workerID = "7381a0d7-2d7a-4301-aa62-0a417b138e06"
        let directChildID = "f308e185-8c0e-447c-8660-8fbbd67daaa5"

        _ = try writeTranscript(root: root, sessionID: parentID, lines: [
            sampleUserLine(step: 0, text: "Security audit"),
        ])
        let workerTranscript = try writeTranscript(root: root, sessionID: workerID, lines: [
            sampleUserLine(step: 0, text: "# Cross-unit pass of a security audit"),
        ])
        _ = try writeTranscript(root: root, sessionID: directChildID, lines: [
            sampleUserLine(step: 0, text: "Inspect module"),
        ])

        // Root conversation has field 17.6 == self; workflow worker leaves SQL parent empty
        // and encodes root ID in field 17.6; nested child sets field 17.5 (direct parent)
        // distinct from field 17.6 (root).
        let rootRaw = makeRawSummaryBlob(field5: nil, field6: parentID)
        let workerRaw = makeRawSummaryBlob(field5: nil, field6: parentID)
        let nestedRaw = makeRawSummaryBlob(field5: workerID, field6: parentID)

        let dbPath = root.appendingPathComponent("conversation_summaries.db").path
        try createSummariesDBWithRawSummary(at: dbPath, rows: [
            (parentID, "安全扫描", #"["file:///Users/dev/audit-repo"]"#, "2026-12-17 02:30:00+00:00", "", 0, "", rootRaw),
            (workerID, "", "", "2026-12-17 02:32:00+00:00", "", 0, "security-audit-reader", workerRaw),
            (directChildID, "", "", "2026-12-17 02:33:00+00:00", "", 0, "", nestedRaw),
        ])

        let scanner = AntigravitySessionScanner(roots: [root.path])
        let sessions = scanner.scanSessions()
        let byID = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })

        let parent = try XCTUnwrap(byID[parentID])
        XCTAssertNil(parent.metadata["session.relationship.parentID"])
        XCTAssertNil(parent.metadata["session.relationship.agentDepth"])
        XCTAssertEqual(parent.projectPath, "/Users/dev/audit-repo")

        let worker = try XCTUnwrap(byID[workerID])
        XCTAssertEqual(worker.metadata["session.relationship.parentID"], parentID)
        XCTAssertEqual(worker.metadata["session.relationship.agentDepth"], "1")
        XCTAssertEqual(worker.metadata["session.relationship.agentNickname"], "security-audit-reader")
        XCTAssertEqual(worker.projectPath, "/Users/dev/audit-repo")

        let nested = try XCTUnwrap(byID[directChildID])
        XCTAssertEqual(nested.metadata["session.relationship.parentID"], workerID)
        XCTAssertEqual(nested.metadata["session.relationship.agentDepth"], "1")
        XCTAssertEqual(nested.projectPath, "/Users/dev/audit-repo")

        // Hook subagent lookup also catches workflow subagents while keeping root intact
        XCTAssertFalse(AntigravitySessionScanner.isSubagentConversation(id: parentID, roots: [root.path]))
        XCTAssertTrue(AntigravitySessionScanner.isSubagentConversation(id: workerID, transcriptPath: workerTranscript, roots: [root.path]))
        XCTAssertTrue(AntigravitySessionScanner.isSubagentConversation(id: directChildID, roots: [root.path]))

        // Truncated/corrupt protobuf blobs must return nil safely
        XCTAssertNil(AntigravitySessionScanner.extractParentId(fromRawSummary: Data([0x8A, 0x01, 0xFF]), conversationId: workerID))
    }

    // MARK: - Helpers

    private func encodeProtobufVarint(_ value: UInt64) -> Data {
        var out = Data()
        var v = value
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    private func encodeProtobufBytes(field: UInt64, payload: Data) -> Data {
        var out = encodeProtobufVarint((field << 3) | 2)
        out.append(encodeProtobufVarint(UInt64(payload.count)))
        out.append(payload)
        return out
    }

    private func makeRawSummaryBlob(field5: String?, field6: String?) -> Data {
        var inner = Data()
        inner.append(encodeProtobufBytes(field: 3, payload: Data("step-uuid".utf8)))
        if let field5 {
            inner.append(encodeProtobufBytes(field: 5, payload: Data(field5.utf8)))
        }
        if let field6 {
            inner.append(encodeProtobufBytes(field: 6, payload: Data(field6.utf8)))
        }
        var outer = Data()
        outer.append(encodeProtobufBytes(field: 1, payload: Data("title".utf8)))
        outer.append(encodeProtobufVarint((2 << 3) | 0))
        outer.append(encodeProtobufVarint(42))
        outer.append(encodeProtobufBytes(field: 17, payload: inner))
        return outer
    }

    private func createSummariesDBWithRawSummary(
        at path: String,
        rows: [(id: String, title: String, uris: String, modified: String, parentId: String, depth: Int, agentName: String, rawSummary: Data?)]
    ) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        let createSQL = """
            CREATE TABLE conversation_summaries (
                conversation_id text PRIMARY KEY,
                title text NOT NULL DEFAULT "",
                workspace_uris text NOT NULL DEFAULT "",
                last_modified_time datetime NOT NULL,
                parent_conversation_id text NOT NULL DEFAULT "",
                nesting_depth integer NOT NULL DEFAULT 0,
                agent_name text NOT NULL DEFAULT "",
                raw_summary blob
            );
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for row in rows {
            var stmt: OpaquePointer?
            let insertSQL = """
                INSERT INTO conversation_summaries
                (conversation_id, title, workspace_uris, last_modified_time, parent_conversation_id, nesting_depth, agent_name, raw_summary)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
            XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
            sqlite3_bind_text(stmt, 1, row.id, -1, transient)
            sqlite3_bind_text(stmt, 2, row.title, -1, transient)
            sqlite3_bind_text(stmt, 3, row.uris, -1, transient)
            sqlite3_bind_text(stmt, 4, row.modified, -1, transient)
            sqlite3_bind_text(stmt, 5, row.parentId, -1, transient)
            sqlite3_bind_int(stmt, 6, Int32(row.depth))
            sqlite3_bind_text(stmt, 7, row.agentName, -1, transient)
            if let blob = row.rawSummary {
                blob.withUnsafeBytes { raw in
                    _ = sqlite3_bind_blob(stmt, 8, raw.baseAddress, Int32(blob.count), transient)
                }
            } else {
                sqlite3_bind_null(stmt, 8)
            }
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
    }

    private func writeTranscript(root: URL, sessionID: String, lines: [String]) throws -> String {
        let logsDir = root
            .appendingPathComponent("brain", isDirectory: true)
            .appendingPathComponent(sessionID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let fileURL = logsDir.appendingPathComponent("transcript.jsonl")
        let body = lines.joined(separator: "\n") + "\n"
        try Data(body.utf8).write(to: fileURL)
        return fileURL.path
    }

    private func sampleUserLine(step: Int, text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\"", with: "\\\"")
        return #"{"step_index":\#(step),"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-02T01:38:39Z","content":"<USER_REQUEST>\n\#(escaped)\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\nlocal time\n</ADDITIONAL_METADATA>"}"#
    }

    private func samplePlannerLine(
        step: Int,
        model: String,
        inputTokens: Int,
        cacheReadTokens: Int,
        outputTokens: Int,
        content: String,
        thinking: String?,
        toolCalls: [String]
    ) -> String {
        var parts = [
            #""step_index":\#(step)"#,
            #""source":"MODEL""#,
            #""type":"PLANNER_RESPONSE""#,
            #""status":"DONE""#,
            #""created_at":"2026-12-02T01:38:44Z""#,
            #""model":"\#(model)""#,
            #""input_tokens":\#(inputTokens)"#,
            #""cache_read_tokens":\#(cacheReadTokens)"#,
            #""output_tokens":\#(outputTokens)"#,
            #""content":"\#(content)""#,
        ]
        if let thinking {
            parts.append(#""thinking":"\#(thinking)""#)
        }
        if !toolCalls.isEmpty {
            parts.append(#""tool_calls":[\#(toolCalls.joined(separator: ","))]"#)
        }
        return "{\(parts.joined(separator: ","))}"
    }

    private func createSummariesDB(
        at path: String,
        walMode: Bool = false,
        rows: [(id: String, title: String, uris: String, modified: String, parentId: String, depth: Int, agentName: String)]
    ) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        if walMode {
            XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK)
        }
        let createSQL = """
            CREATE TABLE conversation_summaries (
                conversation_id text PRIMARY KEY,
                title text NOT NULL DEFAULT "",
                workspace_uris text NOT NULL DEFAULT "",
                last_modified_time datetime NOT NULL,
                parent_conversation_id text NOT NULL DEFAULT "",
                nesting_depth integer NOT NULL DEFAULT 0,
                agent_name text NOT NULL DEFAULT ""
            );
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        for row in rows {
            var stmt: OpaquePointer?
            let insertSQL = """
                INSERT INTO conversation_summaries
                (conversation_id, title, workspace_uris, last_modified_time, parent_conversation_id, nesting_depth, agent_name)
                VALUES (?, ?, ?, ?, ?, ?, ?);
            """
            XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil), SQLITE_OK)
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(stmt, 1, row.id, -1, transient)
            sqlite3_bind_text(stmt, 2, row.title, -1, transient)
            sqlite3_bind_text(stmt, 3, row.uris, -1, transient)
            sqlite3_bind_text(stmt, 4, row.modified, -1, transient)
            sqlite3_bind_text(stmt, 5, row.parentId, -1, transient)
            sqlite3_bind_int(stmt, 6, Int32(row.depth))
            sqlite3_bind_text(stmt, 7, row.agentName, -1, transient)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
    }
}
