import Foundation
import XCTest
@testable import DesertAntCLI

final class IntegrationSpecParityTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-integration-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPathsCommandResolvesSchemaCompliantPayload() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let report = PathsCommand.resolve(dir: dir.path, noDir: false)
        XCTAssertEqual(report.schemaVersion, 1)
        XCTAssertEqual(report.cliVersion, Version.cli)
        let ws = try XCTUnwrap(report.workspace)
        XCTAssertTrue(ws.locksFile.hasSuffix("/locks.json"))
        XCTAssertTrue(ws.permissionsFile.hasSuffix("/permissions.json"))
        XCTAssertTrue(ws.historyIndexFile.hasSuffix("/history/index.json"))
        XCTAssertTrue(ws.historyBlobsDir.hasSuffix("/history/blobs"))
        XCTAssertTrue(ws.commandsDir.hasSuffix("/.desertant/commands"))
        XCTAssertTrue(ws.sessionFolderKey.hasPrefix("--"))
        XCTAssertTrue(ws.sessionFolderKey.hasSuffix("--"))

        // `--no-dir` must explicitly emit `"workspace": null`.
        let noDirReport = PathsCommand.resolve(dir: nil, noDir: true)
        XCTAssertNil(noDirReport.workspace)
        let encoded = try JSONEncoder().encode(noDirReport)
        let jsonStr = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(jsonStr.contains("\"workspace\":null"))
    }

    func testCheckEndListsWhatTheCheckIsNotSureAbout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("da-check-end-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = ChatTranscript.Writer(sessionId: "check123", cwd: "/tmp/check", sessionsDirectory: dir.path)
        let long = String(repeating: "x", count: 500)
        let unsure = writer.writeCheckEnd(turnId: "t_1", outcome: "unsure", files: ["out.json"], unsure: [.init(file: "out.json", key: "total", values: ["1", long])])
        XCTAssertEqual(unsure.unsure?.first?.key, "total")
        XCTAssertEqual(unsure.unsure?.first?.values.first, "1")
        XCTAssertLessThanOrEqual(unsure.unsure?.first?.values.last?.count ?? 0, 200)
        XCTAssertNil(writer.writeCheckEnd(turnId: "t_2", outcome: "stopped", files: ["out.json"], reason: "declined").unsure)
    }

    func testLocksEnvelopeUnknownFieldPreservationAndContentAnchoredMatching() throws {
        let stateDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let locksFile = stateDir.appendingPathComponent("locks.json")
        // External client writes versioned envelope with unknown top-level and entry fields.
        let externalJSON: [String: Any] = [
            "schemaVersion": 1,
            "clientMeta": ["owner": "swarm", "revision": 42],
            "locks": [
                [
                    "id": "lock_ext00001",
                    "relativePath": "draft.md",
                    "startLine": 1,
                    "endLine": 1,
                    "label": "Lead",
                    "anchorText": "Locked opening sentence.",
                    "lockedText": "Locked opening sentence.",
                    "source": "user",
                    "createdAt": "2026-12-23T09:00:00Z",
                    "clientColor": "#ffaa00",
                ]
            ],
        ]
        try IntegrationFileIO.writeJSONObject(externalJSON, to: locksFile)

        let store = WorkspaceLockStore(storageDirectory: stateDir)
        let loaded = store.allUserLocks()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded.first?.id, "lock_ext00001")

        // Adding another lock via CLI must re-read and preserve BOTH the external lock and unknown keys.
        _ = store.addLock(
            relativePath: "other.md",
            startLine: 2,
            endLine: 2,
            label: "Quote",
            fileContent: "line 1\nkeep me verbatim\nline 3"
        )
        let rawObj = IntegrationFileIO.readJSONObject(from: locksFile)
        XCTAssertEqual(rawObj["schemaVersion"] as? Int, 1)
        let meta = try XCTUnwrap(rawObj["clientMeta"] as? [String: Any])
        XCTAssertEqual(meta["owner"] as? String, "swarm")
        let rawLocks = try XCTUnwrap(rawObj["locks"] as? [[String: Any]])
        XCTAssertEqual(rawLocks.count, 2)
        let extEntry = rawLocks.first { ($0["id"] as? String) == "lock_ext00001" }
        XCTAssertEqual(extEntry?["clientColor"] as? String, "#ffaa00")

        // Content-anchored matching prefers lockedText even when external edits shifted lines above the lock!
        let beforeShifted = "Inserted line A\nInserted line B\nLocked opening sentence.\nBody text."
        let afterWritingAround = "Inserted line A\nInserted line B\nInserted line C\nLocked opening sentence.\nEdited body text."
        let afterMutatingLocked = "Inserted line A\nInserted line B\nChanged opening sentence.\nBody text."
        XCTAssertTrue(
            store.overlappingLocks(relativePath: "draft.md", beforeText: beforeShifted, afterText: afterWritingAround).isEmpty,
            "Writing around shifted lockedText must not trigger a lock conflict"
        )
        XCTAssertEqual(
            store.overlappingLocks(relativePath: "draft.md", beforeText: beforeShifted, afterText: afterMutatingLocked).count,
            1,
            "Modifying shifted lockedText must trigger a lock conflict"
        )
    }

    func testPermissionsUnknownFieldPreservationAndForbiddenRuleSanitization() throws {
        let stateDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: stateDir) }

        let permFile = stateDir.appendingPathComponent("permissions.json")
        let rawExternal: [String: Any] = [
            "schemaVersion": 1,
            "version": 1,
            "autoEdit": false,
            "allowWeb": true,
            "clientBadge": "swarm-v2",
            "rules": [
                ["kind": "write", "pattern": "docs/*.md", "addedBy": "swarm"],
                ["kind": "write", "pattern": "git:commit"],
                ["kind": "command", "pattern": "run:*"],
                ["kind": "write", "pattern": "../escape.txt"],
                ["kind": "command", "pattern": "run:swift test"],
            ],
            "protectedPaths": ["pricing.md"],
        ]
        try IntegrationFileIO.writeJSONObject(rawExternal, to: permFile)

        let loaded = PermissionStore.loadProject(from: permFile)
        XCTAssertEqual(loaded.rules.map(\.pattern), ["docs/*.md", "run:swift test"])
        XCTAssertEqual(loaded.protectedPaths, ["pricing.md"])

        var updated = loaded
        updated.protectedPaths.append("chapters/final/**")
        try PermissionStore.saveProject(updated, to: permFile)

        let afterObj = IntegrationFileIO.readJSONObject(from: permFile)
        XCTAssertEqual(afterObj["schemaVersion"] as? Int, 1)
        XCTAssertEqual(afterObj["version"] as? Int, 1)
        XCTAssertEqual(afterObj["clientBadge"] as? String, "swarm-v2")
        let rules = try XCTUnwrap(afterObj["rules"] as? [[String: Any]])
        let docsRule = rules.first { ($0["pattern"] as? String) == "docs/*.md" }
        XCTAssertEqual(docsRule?["addedBy"] as? String, "swarm")
    }

    func testLiveIntegrationCoordinatorUpdatesStatusFileOnExternalWrite() throws {
        let rootDir = try makeTempDir()
        let statusDir = try makeTempDir()
        let globalDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: statusDir)
            try? FileManager.default.removeItem(at: globalDir)
        }

        let ws = try WorkspaceScope(directory: rootDir.path, writable: true)
        let lockStore = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
        let perms = ToolPermissions(autoEdit: false, alwaysAllowWeb: false, projectRules: [], ask: { _ in .deny })
        let statusWriter = ChatStatusFile.Writer(
            pid: 999991,
            directory: statusDir.path,
            minStreamingIntervalMs: 0,
            heartbeatSeconds: 0,
            installSignalCleanup: false
        )
        defer { statusWriter.remove() }
        statusWriter.updateMetadata(
            sessionId: "live01",
            transcript: "/tmp/live01.jsonl",
            thinking: true,
            hasSystemPrompt: true,
            mode: "ask"
        )

        let globalPermsFile = globalDir.appendingPathComponent("permissions.json")
        let globalCmdsDir = globalDir.appendingPathComponent("commands", isDirectory: true)

        let coord = LiveIntegrationCoordinator(
            workspace: ws,
            lockStore: lockStore,
            toolPermissions: perms,
            statusWriter: statusWriter,
            initialGlobalPerms: PermissionStore.GlobalSettings(),
            initialProjectPerms: PermissionStore.ProjectSettings(),
            initialSkills: SkillRegistry.builtIn,
            globalPermissionsURL: globalPermsFile,
            globalCommandsDir: globalCmdsDir,
            pollIntervalSeconds: 0.10
        )
        defer { coord.stop() }

        // External client writes a lock AND updates permissions.json (autoEdit: true, protectedPaths: ["README.md"]).
        let extLocks: [String: Any] = [
            "schemaVersion": 1,
            "locks": [[
                "id": "lock_live01",
                "relativePath": "README.md",
                "startLine": 1,
                "endLine": 1,
                "label": "Title",
                "anchorText": "# Hello",
                "lockedText": "# Hello",
                "source": "user",
                "createdAt": "2026-12-23T10:00:00Z",
            ]]
        ]
        try IntegrationFileIO.writeJSONObject(extLocks, to: ws.stateDirectory.appendingPathComponent("locks.json"))
        try PermissionStore.saveProject(
            PermissionStore.ProjectSettings(autoEdit: true, allowWeb: false, rules: [], protectedPaths: ["README.md"]),
            in: ws
        )

        // Wait up to 1s for the watcher (normally < 200ms).
        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline {
            let snap = statusWriter.currentSnapshot()
            if snap.autoEdit == true && snap.locks?.count == 1 && snap.protectedPaths == ["README.md"] {
                break
            }
            Thread.sleep(forTimeInterval: 0.03)
        }

        let snap = statusWriter.currentSnapshot()
        XCTAssertEqual(snap.schemaVersion, 1)
        XCTAssertEqual(snap.schema, 1)
        XCTAssertEqual(snap.cliVersion, Version.cli)
        XCTAssertEqual(snap.capabilities, ChatSlashCommands.integrationCapabilities)
        XCTAssertEqual(snap.thinking, true)
        XCTAssertEqual(snap.hasSystemPrompt, true)
        XCTAssertEqual(snap.transcriptPath, "/tmp/live01.jsonl")
        XCTAssertEqual(snap.autoEdit, true)
        XCTAssertEqual(snap.mode, "auto-edit")
        XCTAssertEqual(snap.protectedPaths, ["README.md"])
        XCTAssertEqual(snap.locks?.count, 1)
        XCTAssertEqual(snap.locks?.first?.id, "lock_live01")

        // syncNow() must STILL observe the pending diskAutoEdit toggle even after the background
        // watcher already reconciled once, so ChatREPL's local autoEditEnabled stays in sync.
        let synced = coord.syncNow()
        XCTAssertTrue(synced.diskAutoEditChanged)
        XCTAssertTrue(synced.diskAutoEditValue)

        // A second syncNow() with no new disk change must not re-fire diskAutoEditChanged.
        let syncedAgain = coord.syncNow()
        XCTAssertFalse(syncedAgain.diskAutoEditChanged)

        // When the CLI itself saves autoEdit=false and calls recordCLIAutoEditWrite(false),
        // syncNow() must not treat the CLI's own write as an external toggle.
        try PermissionStore.saveProject(
            PermissionStore.ProjectSettings(autoEdit: false, allowWeb: false, rules: [], protectedPaths: ["README.md"]),
            in: ws
        )
        coord.recordCLIAutoEditWrite(false)
        let afterSelfWrite = coord.syncNow()
        XCTAssertFalse(afterSelfWrite.diskAutoEditChanged)
    }

    func testWorkspaceEditHistoryPreservesExternalEntriesAndSkillEncodesSchemaVersion() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let wsDir = dir.appendingPathComponent("proj", isDirectory: true)
        let stateDir = dir.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: wsDir, withIntermediateDirectories: true)
        let fileURL = wsDir.appendingPathComponent("notes.md")
        try Data("v1\n".utf8).write(to: fileURL)

        let history = WorkspaceEditHistory(storageDirectory: stateDir, workspaceRoot: wsDir)
        history.recordDirect(
            url: fileURL,
            relativePath: "notes.md",
            toolName: "workspace_edit_file",
            summary: "edit 1",
            existedBefore: true,
            beforeBytes: Data("v1\n".utf8),
            afterBytes: Data("v2\n".utf8),
            addedLines: 1,
            removedLines: 1
        )

        // External client appends a `client_restore` entry to history/index.json.
        let idxURL = stateDir.appendingPathComponent("history/index.json")
        var root = IntegrationFileIO.readJSONObject(from: idxURL)
        var entries = (root["entries"] as? [[String: Any]]) ?? []
        entries.append([
            "id": "ext_restore_01",
            "relativePath": "notes.md",
            "toolName": "client_restore",
            "summary": "restored by Swarm",
            "existedBefore": true,
            "addedLines": 1,
            "removedLines": 1,
            "beforeBytesCount": 3,
            "afterBytesCount": 3,
            "timestamp": "2026-12-23T12:00:00Z",
        ])
        root["entries"] = entries
        try IntegrationFileIO.writeJSONObject(root, to: idxURL)

        // CLI records another edit; external entry must survive in history/index.json!
        history.recordDirect(
            url: fileURL,
            relativePath: "notes.md",
            toolName: "workspace_edit_file",
            summary: "edit 2",
            existedBefore: true,
            beforeBytes: Data("v2\n".utf8),
            afterBytes: Data("v3\n".utf8),
            addedLines: 1,
            removedLines: 1
        )
        let afterRoot = IntegrationFileIO.readJSONObject(from: idxURL)
        let afterEntries = (afterRoot["entries"] as? [[String: Any]]) ?? []
        XCTAssertTrue(afterEntries.contains { ($0["id"] as? String) == "ext_restore_01" }, "External history entry must be preserved across CLI writes")
        XCTAssertEqual(afterEntries.count, 3)

        // Skill JSON encodes schemaVersion == 1 per skill.schema.json.
        let skill = try XCTUnwrap(SkillRegistry.builtIn.first)
        let encoded = try JSONEncoder().encode(skill)
        let skillObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(skillObj["schemaVersion"] as? Int, 1)
    }

    func testCapabilitiesParityAcrossStatusCommandsAndCapabilities() {
        let expected = ChatSlashCommands.integrationCapabilities
        XCTAssertEqual(expected, expected.sorted(), "Capabilities array must stay sorted")
        let cmdPayload = ChatSlashCommands.CommandsPayload(commands: ChatSlashCommands.all)
        let capPayload = ChatSlashCommands.capabilities()
        XCTAssertEqual(cmdPayload.schemaVersion, 1)
        XCTAssertEqual(cmdPayload.capabilities, expected)
        XCTAssertEqual(capPayload.schemaVersion, 1)
        XCTAssertEqual(capPayload.capabilities, expected)
    }
}
