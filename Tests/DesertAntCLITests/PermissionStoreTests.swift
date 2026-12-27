import ArgumentParser
import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class PermissionStoreTests: XCTestCase {
    func testParseRuleNormalizesPathsGlobsURLsAndBlocksUnsafeGit() throws {
        XCTAssertEqual(try PermissionStore.parseRule("docs/*.md"), .init(kind: .write, pattern: "docs/*.md"))
        XCTAssertEqual(try PermissionStore.parseRule("./src/"), .init(kind: .write, pattern: "src/**"))
        XCTAssertEqual(try PermissionStore.parseRule("edit:README.md"), .init(kind: .write, pattern: "README.md"))
        XCTAssertEqual(try PermissionStore.parseRule("web:docs.swift.org"), .init(kind: .network, pattern: "docs.swift.org"))
        XCTAssertEqual(try PermissionStore.parseRule("https://Docs.GitHub.com/en/guide"), .init(kind: .network, pattern: "docs.github.com"))
        XCTAssertEqual(try PermissionStore.parseRule("web:*.Apple.com"), .init(kind: .network, pattern: "*.apple.com"))
        XCTAssertEqual(try PermissionStore.parseRule("web:*"), .init(kind: .network, pattern: "*"))
        XCTAssertEqual(try PermissionStore.parseRule("git:stage"), .init(kind: .write, pattern: "git:stage"))
        XCTAssertEqual(try PermissionStore.parseRule("git:unstage"), .init(kind: .write, pattern: "git:unstage"))

        XCTAssertThrowsError(try PermissionStore.parseRule(""))
        XCTAssertThrowsError(try PermissionStore.parseRule("../secret.txt"))
        XCTAssertThrowsError(try PermissionStore.parseRule("git:commit"))
        XCTAssertThrowsError(try PermissionStore.parseRule("git:discard"))
        XCTAssertThrowsError(try PermissionStore.parseRule("git:checkout"))
        XCTAssertThrowsError(try PermissionStore.parseRule("git:stash"))
    }

    func testRuleMatchingCoversGlobsWildcardDomainsAndEnforcesForcePrompt() {
        let mdRule = PermissionStore.Rule(kind: .write, pattern: "docs/**/*.md")
        let editA = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit docs/a.md", scope: "docs/a.md")
        let editNested = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit docs/api/b.md", scope: "docs/api/b.md")
        let editSwift = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit docs/a.swift", scope: "docs/a.swift")
        let lockedEdit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit docs/a.md", scope: "docs/a.md", forcePrompt: true)

        XCTAssertTrue(PermissionStore.matches(mdRule, action: editA))
        XCTAssertTrue(PermissionStore.matches(mdRule, action: editNested))
        XCTAssertFalse(PermissionStore.matches(mdRule, action: editSwift))
        XCTAssertFalse(PermissionStore.matches(mdRule, action: lockedEdit))

        // Bare `*` write rule matches file edits only, never Git staging or commits.
        let starWrite = PermissionStore.Rule(kind: .write, pattern: "*")
        let gitStage = ToolAction(kind: .write, tool: "workspace_git", summary: "Stage README.md", scope: "git:stage")
        XCTAssertTrue(PermissionStore.matches(starWrite, action: editA))
        XCTAssertFalse(PermissionStore.matches(starWrite, action: gitStage))

        let gitRule = PermissionStore.Rule(kind: .write, pattern: "git:stage")
        XCTAssertTrue(PermissionStore.matches(gitRule, action: gitStage))
        XCTAssertFalse(PermissionStore.matches(gitRule, action: editA))

        let domainRule = PermissionStore.Rule(kind: .network, pattern: "*.github.com")
        let ghRoot = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch github.com", scope: "github.com")
        let ghDocs = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch docs.github.com", scope: "docs.github.com")
        let evilHost = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch evilgithub.com", scope: "evilgithub.com")
        XCTAssertTrue(PermissionStore.matches(domainRule, action: ghRoot))
        XCTAssertTrue(PermissionStore.matches(domainRule, action: ghDocs))
        XCTAssertFalse(PermissionStore.matches(domainRule, action: evilHost))
    }

    func testGlobalAndProjectSettingsPersistCleanly() throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("da-perms-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let globalURL = tmp.appendingPathComponent("global-perms.json")
        try PermissionStore.saveGlobal(.init(alwaysAllowWeb: true), to: globalURL)
        XCTAssertTrue(PermissionStore.loadGlobal(from: globalURL).alwaysAllowWeb)

        let projURL = tmp.appendingPathComponent("project-perms.json")
        let savedProj = PermissionStore.ProjectSettings(
            autoEdit: true,
            allowWeb: false,
            rules: [
                .init(kind: .write, pattern: "docs/*.md"),
                .init(kind: .network, pattern: "docs.swift.org"),
            ]
        )
        try PermissionStore.saveProject(savedProj, to: projURL)
        XCTAssertEqual(PermissionStore.loadProject(from: projURL), savedProj)
    }

    func testAutoEditAllowsUnlockedEditsButStillPromptsLockedLinesAndGit() {
        var asked: [String] = []
        let perms = ToolPermissions(autoEdit: true) { action in
            asked.append(action.scope)
            return .deny
        }

        let edit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit a.md", scope: "a.md")
        let write = ToolAction(kind: .write, tool: "workspace_write_file", summary: "Create b.md", scope: "b.md")
        let locked = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit locked.md", scope: "locked.md", forcePrompt: true)
        let gitStage = ToolAction(kind: .write, tool: "workspace_git", summary: "Stage a.md", scope: "git:stage")
        let gitCommit = ToolAction(kind: .write, tool: "workspace_git", summary: "Commit", scope: "git:commit", forcePrompt: true)
        let webFetch = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch example.com", scope: "example.com")

        XCTAssertEqual(perms.authorize(edit), .allowed)
        XCTAssertEqual(perms.authorize(write), .allowed)
        XCTAssertTrue(perms.authorize(locked).isDeclined)
        XCTAssertTrue(perms.authorize(gitStage).isDeclined)
        XCTAssertTrue(perms.authorize(gitCommit).isDeclined)
        XCTAssertTrue(perms.authorize(webFetch).isDeclined)
        XCTAssertEqual(asked, ["locked.md", "git:stage", "git:commit", "example.com"])
    }

    func testAlwaysAllowWebApprovesNetworkCallsOnly() {
        var asked: [String] = []
        let perms = ToolPermissions(alwaysAllowWeb: true) { action in
            asked.append(action.scope)
            return .deny
        }

        let search = ToolAction(kind: .network, tool: "web_search", summary: "Search", scope: "mcp.tavily.com")
        let fetch = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch", scope: "docs.swift.org")
        let edit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit a.md", scope: "a.md")

        XCTAssertEqual(perms.authorize(search), .allowed)
        XCTAssertEqual(perms.authorize(fetch), .allowed)
        XCTAssertTrue(perms.authorize(edit).isDeclined)
        XCTAssertEqual(asked, ["a.md"])
    }

    func testInlineProjectAndAlwaysWebApprovalsPersistAndRespectForcePrompt() {
        var savedRules: [PermissionStore.Rule] = []
        var webEnabledCount = 0
        var askCount = 0

        let perms = ToolPermissions(
            canSaveProjectRule: true,
            onSaveProjectRule: { savedRules.append($0) },
            onEnableAlwaysWeb: { webEnabledCount += 1 }
        ) { action in
            askCount += 1
            if action.kind == .network {
                return ToolApprovalOutcome(approval: .alwaysWeb, key: "w")
            }
            return ToolApprovalOutcome(approval: .project, key: "p")
        }

        let edit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit docs/a.md", scope: "docs/a.md")
        XCTAssertEqual(perms.authorize(edit), .allowed)
        XCTAssertEqual(perms.authorize(edit), .allowed)
        XCTAssertEqual(askCount, 1)
        XCTAssertEqual(savedRules, [.init(kind: .write, pattern: "docs/a.md")])

        let fetch1 = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch a.com", scope: "a.com")
        let fetch2 = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch b.com", scope: "b.com")
        XCTAssertEqual(perms.authorize(fetch1), .allowed)
        XCTAssertEqual(perms.authorize(fetch2), .allowed)
        XCTAssertEqual(askCount, 2)
        XCTAssertEqual(webEnabledCount, 1)

        // Locked lines downgrade `.project` to `.once` and never persist or skip future prompts.
        let locked = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit lock.md", scope: "lock.md", forcePrompt: true)
        XCTAssertEqual(perms.authorize(locked), .allowed)
        XCTAssertEqual(perms.authorize(locked), .allowed)
        XCTAssertEqual(askCount, 4)
        XCTAssertEqual(savedRules.count, 1)
    }

    func testTerminalApprovalChoicesAndSingleKeysForProjectAndAlwaysWeb() {
        let edit = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit a.md", scope: "a.md")
        let editChoices = TerminalApprovalPrompt.choices(for: edit, canExpand: false, allowProject: true, allowAlwaysWeb: false)
        XCTAssertEqual(editChoices.map(\.key), ["y", "a", "p", "n"])

        let fetch = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch a.com", scope: "a.com")
        let webChoices = TerminalApprovalPrompt.choices(for: fetch, canExpand: false, allowProject: true, allowAlwaysWeb: true)
        XCTAssertEqual(webChoices.map(\.key), ["y", "a", "p", "w", "n"])

        let locked = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit a.md", scope: "a.md", forcePrompt: true)
        let lockedChoices = TerminalApprovalPrompt.choices(for: locked, canExpand: false, allowProject: true, allowAlwaysWeb: true)
        XCTAssertEqual(lockedChoices.map(\.key), ["y", "n"])

        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "p"), allowAlways: true, allowProject: true, allowAlwaysWeb: false, allowExpand: false),
            .answer(ToolApprovalOutcome(approval: .project, key: "p"))
        )
        XCTAssertNil(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "p"), allowAlways: true, allowProject: false, allowAlwaysWeb: false, allowExpand: false)
        )
        XCTAssertEqual(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "w"), allowAlways: true, allowProject: false, allowAlwaysWeb: true, allowExpand: false),
            .answer(ToolApprovalOutcome(approval: .alwaysWeb, key: "w"))
        )
        XCTAssertNil(
            TerminalApprovalPrompt.interpretSingleKeyByte(UInt8(ascii: "w"), allowAlways: true, allowProject: false, allowAlwaysWeb: false, allowExpand: false)
        )
    }

    func testCapabilitiesAndStatusFileExposePermissionsMetadata() {
        let caps = ChatSlashCommands.capabilities()
        XCTAssertTrue(caps.flags.contains("--web"))
        XCTAssertTrue(caps.flags.contains("--auto-edit"))
        XCTAssertTrue(caps.flags.contains("--allow-web"))
        XCTAssertTrue(caps.flags.contains("--allow"))
        XCTAssertTrue(caps.approval.keys.contains("p"))
        XCTAssertTrue(caps.approval.keys.contains("w"))
        XCTAssertTrue(caps.features.autoEdit)
        XCTAssertTrue(caps.features.projectAllowList)
        XCTAssertTrue(caps.features.webAlwaysAllow)
        XCTAssertTrue(ChatSlashCommands.all.contains { $0.name == "/auto-edit" })
        XCTAssertTrue(ChatSlashCommands.all.contains { $0.name == "/allow" })

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("da-status-perms-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let writer = ChatStatusFile.Writer(directory: dir, installSignalCleanup: false)
        writer.updateMetadata(
            contextMode: "128k",
            webEnabled: true,
            toolsEnabled: false,
            maxTokens: .some(4096),
            temperature: 0.25,
            autoEdit: true,
            autoEditScope: "project",
            webAlwaysAllow: true,
            projectAllowCount: 2,
            projectAllowRules: ["edit:docs/*.md", "web:docs.swift.org"]
        )
        let snap = writer.currentSnapshot()
        XCTAssertEqual(snap.contextMode, "128k")
        XCTAssertEqual(snap.webEnabled, true)
        XCTAssertEqual(snap.toolsEnabled, false)
        XCTAssertEqual(snap.maxTokens, 4096)
        XCTAssertEqual(snap.temperature, 0.25)
        XCTAssertEqual(snap.autoEdit, true)
        XCTAssertEqual(snap.autoEditScope, "project")
        XCTAssertEqual(snap.webAlwaysAllow, true)
        XCTAssertEqual(snap.projectAllowCount, 2)
        XCTAssertEqual(snap.projectAllowRules, ["edit:docs/*.md", "web:docs.swift.org"])

        writer.updateMetadata(maxTokens: .some(nil))
        XCTAssertNil(writer.currentSnapshot().maxTokens)
        writer.remove()
    }

    func testOneKeyAutoEditSessionAndReadOnlyZeroPromptCommands() throws {
        var enabledSessionAutoEdit = 0
        var askCount = 0
        let perms = ToolPermissions(autoEdit: false) { _ in
            askCount += 1
            return .autoEditSession
        }
        perms.setPersistenceHooks(
            onSaveProjectRule: nil,
            onEnableAlwaysWeb: nil,
            onEnableAutoEditSession: { enabledSessionAutoEdit += 1 }
        )

        // First unlocked edit prompts; user presses 'e' once -> enables auto-edit for the session.
        let edit1 = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit a.swift", scope: "Sources/a.swift")
        let edit2 = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit b.swift", scope: "Sources/b.swift")
        let safeTest = ToolAction(
            kind: .command,
            tool: WorkspaceRunner.toolName,
            summary: "Run swift test",
            scope: "run:swift test",
            matchTarget: "run:swift test --filter Foo"
        )
        let unsafeShell = ToolAction(
            kind: .command,
            tool: WorkspaceRunner.toolName,
            summary: "Run rm -rf build",
            scope: "run:rm",
            forcePrompt: true
        )

        XCTAssertEqual(perms.authorize(edit1), .allowed)
        XCTAssertEqual(enabledSessionAutoEdit, 1)
        XCTAssertTrue(perms.isAutoEditEnabled)

        // Subsequent unlocked edits AND safe build/test commands run without prompting.
        XCTAssertEqual(perms.authorize(edit2), .allowed)
        XCTAssertEqual(perms.authorize(safeTest), .allowed)
        XCTAssertEqual(askCount, 1)

        // Unsafe shell commands STILL force a prompt even with auto-edit on.
        XCTAssertEqual(perms.authorize(unsafeShell), .allowed)
        XCTAssertEqual(askCount, 2)

        // Pure read-only inspection commands need zero prompt at all (action == nil).
        XCTAssertTrue(WorkspaceRunner.isReadOnlySafeCommand(["git", "status"]))
        XCTAssertTrue(WorkspaceRunner.isReadOnlySafeCommand(["git", "diff", "--stat"]))
        XCTAssertTrue(WorkspaceRunner.isReadOnlySafeCommand(["ls", "Sources"]))
        XCTAssertTrue(WorkspaceRunner.isReadOnlySafeCommand(["swift", "--version"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["ls", "/etc"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["head", "../secret.txt"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["git", "branch", "-D", "old"]))
        XCTAssertFalse(WorkspaceRunner.isReadOnlySafeCommand(["swift", "test"]))
    }

    func testAllowAllApprovesForcePromptAndHeadlessActionsWithoutPrompting() throws {
        var askCount = 0
        let perms = ToolPermissions(allowAll: true) { _ in
            askCount += 1
            return nil // Simulates non-TTY / headless container with nobody to ask
        }
        XCTAssertTrue(perms.isAllowAllEnabled)

        let actions = [
            ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit Makefile", scope: "Makefile", forcePrompt: true),
            ToolAction(kind: .write, tool: "workspace_git", summary: "Commit changes", scope: "git:commit", forcePrompt: true),
            ToolAction(kind: .command, tool: WorkspaceRunner.toolName, summary: "Run bash -c 'pytest -q'", scope: "run:bash", forcePrompt: true),
            ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com", scope: "example.com"),
        ]
        for action in actions {
            XCTAssertEqual(perms.authorize(action), .allowed, "Expected allowAll to approve \(action.summary)")
        }
        XCTAssertEqual(askCount, 0)
        XCTAssertTrue(ToolPermissions.allowAll.isAllowAllEnabled)
        XCTAssertEqual(ToolPermissions.allowAll.authorize(actions[2]), .allowed)
    }

    func testAllowAllYoloMaxRoundsAndCommandTimeoutCLIFlags() throws {
        let runAllowAll = try Run.parse(["qwen3.5-4b", "fix tests", "--dir", "/tmp", "--allow-all", "--max-rounds", "250", "--command-timeout", "300"])
        XCTAssertTrue(runAllowAll.allowAll)
        XCTAssertEqual(runAllowAll.maxRounds, 250)
        XCTAssertEqual(runAllowAll.commandTimeout, 300)

        let runYolo = try Run.parse(["qwen3.5-4b", "fix tests", "--yolo"])
        XCTAssertTrue(runYolo.allowAll)
        XCTAssertEqual(runYolo.maxRounds, 0)
        XCTAssertNil(runYolo.commandTimeout)

        let chatYolo = try Chat.parse(["qwen3.5-4b", "--yolo", "--max-rounds", "0", "--command-timeout", "600"])
        XCTAssertTrue(chatYolo.allowAll)
        XCTAssertEqual(chatYolo.maxRounds, 0)
        XCTAssertEqual(chatYolo.commandTimeout, 600)

        XCTAssertThrowsError(try Run.parse(["qwen3.5-4b", "hi", "--dir", "/tmp", "--allow-all", "--read-only"]))
        XCTAssertThrowsError(try Chat.parse(["qwen3.5-4b", "--yolo", "--read-only"]))
        XCTAssertThrowsError(try Run.parse(["qwen3.5-4b", "hi", "--max-rounds", "-1"]))
        XCTAssertThrowsError(try Chat.parse(["qwen3.5-4b", "--command-timeout", "0"]))
        XCTAssertThrowsError(try Run.parse(["qwen3.5-4b", "hi", "--command-timeout", "601"]))

        let caps = ChatSlashCommands.capabilities()
        XCTAssertTrue(caps.flags.contains("--allow-all"))
        XCTAssertTrue(caps.flags.contains("--yolo"))
        XCTAssertTrue(caps.flags.contains("--max-rounds"))
        XCTAssertTrue(caps.flags.contains("--command-timeout"))
    }

    func testAllowAllNeverPersistsPlanModeStillBlocksAndSingleTurnCompactionPreservesPrompt() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("da-allow-all-invariants-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("hello\n".utf8).write(to: root.appendingPathComponent("note.txt"))

        let ws = try WorkspaceScope(directory: root.path, writable: true)
        let permsFile = PermissionStore.projectFile(in: ws)
        XCTAssertFalse(fm.fileExists(atPath: permsFile.path))

        // 1. Authorizing under allowAll must never write permissions.json.
        let perms = ToolPermissions(allowAll: true, canSaveProjectRule: true) { _ in nil }
        let editAction = ToolAction(kind: .write, tool: "workspace_edit_file", summary: "Edit note.txt", scope: "note.txt", forcePrompt: true)
        XCTAssertEqual(perms.authorize(editAction), .allowed)
        XCTAssertFalse(fm.fileExists(atPath: permsFile.path))

        // 2. Plan mode still blocks mutating tool calls even under allowAll.
        let planExecutor = ToolExecutor(specialists: false, mode: .plan, workspace: ws, web: false, permissions: perms)
        let writeCall = ParsedToolCall(
            id: "c1",
            name: "workspace_write_file",
            arguments: .object(["path": .string("blocked.txt"), "content": .string("nope")])
        )
        let planResult = await planExecutor.execute(writeCall)
        XCTAssertTrue(planResult.isError)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("blocked.txt").path))

        // 3. Single-turn compaction in da run preserves the full original prompt verbatim.
        let longSpec = "ORIGINAL_TASK_SPEC_HEADER " + String(repeating: "Detailed requirement sentence for SWE task. ", count: 30) + "UNIQUE_TAIL_MARKER_9876"
        var msgs: [LLMMessage] = [
            .system("You are a coding assistant."),
            .user(longSpec),
        ]
        for i in 1...14 {
            msgs.append(.assistant("<tool_call>{\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"f\(i).swift\"}}</tool_call>"))
            msgs.append(.user("<tool_response name=\"workspace_read_file\" id=\"c\(i)\">\n{\"content\":\"\(String(repeating: "code line \(i) ", count: 200))\"}\n</tool_response>"))
        }
        LLMRun.compactSingleTurnMessages(
            &msgs,
            modelID: "qwen3.5-4b",
            contextWindow: 4096,
            prompt: longSpec,
            artifactStore: nil,
            overheadTokens: 0
        )
        XCTAssertEqual(msgs.first?.role, .system)
        XCTAssertEqual(msgs[1].role, .user)
        XCTAssertTrue(msgs[1].content.contains("UNIQUE_TAIL_MARKER_9876"), "Full original prompt must survive mid-turn compaction")
        for idx in 1..<msgs.count {
            XCTAssertNotEqual(msgs[idx - 1].role, msgs[idx].role, "Compacted messages must preserve strict role alternation")
        }

        // 4. BasicToolLoopGuard hard circuit breaker trips at 8 identical repeats and resets after a successful edit.
        let guardObj = BasicToolLoopGuard()
        let readCall = ParsedToolCall(id: "r1", name: "workspace_read_file", arguments: .object(["path": .string("note.txt")]))
        let okRead = ToolExecutionResult(toolName: "workspace_read_file", specialistID: "workspace_read_file", summary: "ok", jsonPayload: #"{"content":"hello"}"#, elapsedMs: 1, isError: false)
        for _ in 1..<(BasicToolLoopGuard.hardRepeatLimit) {
            _ = guardObj.recordAndEvaluate(call: readCall, result: okRead)
            XCTAssertNil(guardObj.hardLoopReason)
        }
        _ = guardObj.recordAndEvaluate(call: readCall, result: okRead)
        XCTAssertNotNil(guardObj.hardLoopReason)
        let okEdit = ToolExecutionResult(toolName: "workspace_edit_file", specialistID: "workspace_edit_file", summary: "ok", jsonPayload: #"{"ok":true}"#, elapsedMs: 1, isError: false)
        _ = guardObj.recordAndEvaluate(call: ParsedToolCall(id: "e1", name: "workspace_edit_file", arguments: .object(["path": .string("note.txt")])), result: okEdit)
        XCTAssertNil(guardObj.hardLoopReason)
    }

    func testMultilineCommandConfirmationPreservesNewlinesAndIndentation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-multiline-cmd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let script = """
        python3 - <<'EOF'
        import csv
        for r in [1, 2]:
            print(r)
        EOF
        """
        let planned = try WorkspaceRunner.plan(
            call: ParsedToolCall(
                id: "c1",
                name: WorkspaceRunner.toolName,
                arguments: .object(["command": .string(script)])
            ),
            in: ws
        )
        let action = try XCTUnwrap(planned.action)
        // Headline summary must be concise single-line (first line only), never flattened body text.
        XCTAssertFalse(action.summary.contains("\n"))
        XCTAssertTrue(action.summary.contains("python3 - <<'EOF'"))
        XCTAssertFalse(action.summary.contains("import csv"))

        // Context lines preserve each script line and leading Python indentation.
        let context = try XCTUnwrap(ChatStatusFile.makeContextLines(from: [], fallbackPreview: action.preview))
        XCTAssertTrue(context.contains("import csv"))
        XCTAssertTrue(context.contains("    print(r)"))
        XCTAssertTrue(context.contains("EOF"))

        // Single-line sanitize turns newlines into spaces rather than gluing adjacent tokens.
        let flat = TerminalApprovalPrompt.sanitize("import csv\nfrom decimal import Decimal", allowNewlines: false)
        XCTAssertEqual(flat, "import csv from decimal import Decimal")
    }

    func testWildcardCommandAllowlistRulesAndDefaultAutoEditAndAskFlag() throws {
        // 1. Safe wildcard `run:` rules parse and match cleanly.
        let swiftWild = try PermissionStore.parseRule("run:swift test *")
        XCTAssertEqual(swiftWild.pattern, "run:swift test *")
        let swiftFilterWild = try PermissionStore.parseRule("run:swift test --filter Foo*")
        let pytestWild = try PermissionStore.parseRule("run:pytest *")
        let readOnly = try PermissionStore.parseRule("run:read-only")
        XCTAssertEqual(readOnly.pattern, "run:read-only")

        let actSwiftBare = ToolAction(kind: .command, tool: WorkspaceRunner.toolName, summary: "Run swift test", scope: "run:swift test", matchTarget: "run:swift test")
        let actSwiftFiltered = ToolAction(kind: .command, tool: WorkspaceRunner.toolName, summary: "Run swift test", scope: "run:swift test", matchTarget: "run:swift test --filter FooBar --parallel")
        let actSwiftOther = ToolAction(kind: .command, tool: WorkspaceRunner.toolName, summary: "Run swift test", scope: "run:swift test", matchTarget: "run:swift test --filter Other")
        let actPytest = ToolAction(kind: .command, tool: WorkspaceRunner.toolName, summary: "Run pytest", scope: "run:pytest", matchTarget: "run:pytest -q tests/")

        XCTAssertTrue(PermissionStore.matches(swiftWild, action: actSwiftBare))
        XCTAssertTrue(PermissionStore.matches(swiftWild, action: actSwiftFiltered))
        XCTAssertTrue(PermissionStore.matches(swiftFilterWild, action: actSwiftFiltered))
        XCTAssertFalse(PermissionStore.matches(swiftFilterWild, action: actSwiftOther))
        XCTAssertTrue(PermissionStore.matches(pytestWild, action: actPytest))
        XCTAssertFalse(PermissionStore.matches(readOnly, action: actSwiftBare))

        // Unsafe wildcards remain strictly rejected.
        for bad in [
            "run:*", "run:**", "run:py*", "run:git *", "run:swift *",
            "run:python3 *", "run:python3 -m *", "run:rm *", "run:sudo *",
            "run:bash *", "run:git diff --output=*", "run:go test -exec *",
        ] {
            XCTAssertThrowsError(try PermissionStore.parseRule(bad), "Expected reject for \(bad)")
        }

        // 2. Default auto-edit for new writable folder sessions + `--ask` opt-out + saved project preference.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-default-autoedit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let writableWS = try WorkspaceScope(directory: dir.path, writable: true)
        let readOnlyWS = try WorkspaceScope(directory: dir.path, writable: false)

        XCTAssertTrue(PermissionStore.defaultAutoEdit(for: writableWS, explicitAutoEdit: false, explicitAsk: false, projectPerms: .init()))
        XCTAssertFalse(PermissionStore.defaultAutoEdit(for: writableWS, explicitAutoEdit: false, explicitAsk: true, projectPerms: .init()))
        XCTAssertFalse(PermissionStore.defaultAutoEdit(for: readOnlyWS, explicitAutoEdit: false, explicitAsk: false, projectPerms: .init()))
        XCTAssertFalse(PermissionStore.defaultAutoEdit(for: nil, explicitAutoEdit: false, explicitAsk: false, projectPerms: .init()))

        // When permissions.json explicitly saves autoEdit=false, defaultAutoEdit respects it unless --auto-edit is passed.
        try PermissionStore.saveProject(.init(autoEdit: false), in: writableWS)
        let loadedOff = PermissionStore.loadProject(in: writableWS)
        XCTAssertFalse(PermissionStore.defaultAutoEdit(for: writableWS, explicitAutoEdit: false, explicitAsk: false, projectPerms: loadedOff))
        XCTAssertTrue(PermissionStore.defaultAutoEdit(for: writableWS, explicitAutoEdit: true, explicitAsk: false, projectPerms: loadedOff))

        // 3. CLI `--ask` parsing and mutual-exclusion validation.
        let chatAsk = try Chat.parse(["qwen3.5-4b", "--ask"])
        XCTAssertTrue(chatAsk.ask)
        let runAsk = try Run.parse(["qwen3.5-4b", "hi", "--dir", "/tmp", "--ask"])
        XCTAssertTrue(runAsk.ask)
        XCTAssertThrowsError(try Chat.parse(["qwen3.5-4b", "--ask", "--auto-edit"]))
        XCTAssertThrowsError(try Chat.parse(["qwen3.5-4b", "--ask", "--allow-all"]))
        XCTAssertThrowsError(try Run.parse(["qwen3.5-4b", "hi", "--dir", "/tmp", "--ask", "--auto-edit"]))
        XCTAssertThrowsError(try Run.parse(["qwen3.5-4b", "hi", "--dir", "/tmp", "--ask", "--yolo"]))
        XCTAssertTrue(ChatSlashCommands.capabilities().flags.contains("--ask"))
    }

    func testInterruptedTurnWithToolProgressIsPreservedForContinue() throws {
        // Empty input returns nil; stopping before any tool call still preserves the user's prompt so "continue" works.
        XCTAssertNil(ChatREPL.interruptedTurnMessages(from: [], finalReply: ""))
        let earlyStop = try XCTUnwrap(ChatREPL.interruptedTurnMessages(from: [.user("Write a blog outline")], finalReply: ""))
        XCTAssertEqual(earlyStop.map(\.role), [.user, .assistant])
        XCTAssertEqual(earlyStop[0].content, "Write a blog outline")
        XCTAssertEqual(earlyStop[1].content, ChatREPL.interruptedPlaceholder)

        // Stop after tool progress keeps user request + tool trace and closes cleanly with an assistant message.
        let raw: [LLMMessage] = [
            .user("Write a blog outline for CLI 1.5"),
            .assistant("<tool_call>{\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"CLAUDE.md\"}}</tool_call>"),
            .user("<tool_response name=\"workspace_read_file\" id=\"c1\">\n{\"content\":\"rules\"}\n</tool_response>"),
        ]
        let preserved = try XCTUnwrap(ChatREPL.interruptedTurnMessages(from: raw, finalReply: ""))
        XCTAssertEqual(preserved.count, 4)
        XCTAssertEqual(preserved.first?.role, .user)
        XCTAssertEqual(preserved.first?.content, "Write a blog outline for CLI 1.5")
        XCTAssertEqual(preserved.last?.role, .assistant)
        XCTAssertEqual(preserved.last?.content, ChatREPL.interruptedPlaceholder)

        // Dangling tool call without response is balanced before ending on assistant.
        let dangling: [LLMMessage] = [
            .user("Inspect repo"),
            .assistant("<tool_call>{\"name\":\"workspace_run\",\"arguments\":{\"command\":\"ls\"}}</tool_call>"),
        ]
        let balanced = try XCTUnwrap(ChatREPL.interruptedTurnMessages(from: dangling, finalReply: ""))
        XCTAssertEqual(balanced.map(\.role), [.user, .assistant, .user, .assistant])

        // Transcript load preserves BOTH new (`kept: true`) and legacy (`stopReason: stopped, kept: false`) stopped turns with tool progress,
        // and balances dangling tool calls on resume.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-interrupted-load-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = ChatTranscript.Writer(sessionId: "int01", cwd: "/tmp/dal", sessionsDirectory: dir.path)
        writer.writeSessionHeader(
            name: nil, cwd: "/tmp/dal", workspace: "/tmp/dal", workspaceMode: "rw",
            model: "qwen3.5-35b-a3b", displayName: "Qwen", edition: "silver",
            thinkingLevel: "on", thinkingVisible: false, contextWindow: 65536,
            toolsEnabled: true, webEnabled: false, pid: 123, systemPrompt: nil, serverURL: nil
        )
        writer.writeUser(text: "Write a blog outline")
        writer.writeToolCall(callId: "c1", tool: "workspace_read_file", arguments: .object(["path": .string("CLAUDE.md")]))
        writer.writeToolResult(callId: "c1", tool: "workspace_read_file", text: "ok", payload: "{\"content\":\"rules\"}", isError: false, declined: false, elapsedMs: 5)
        writer.writeTurnEnd(
            stopReason: "stopped",
            kept: false, // Legacy CLI wrote kept: false on interrupted tool turns
            usage: ChatTranscript.Usage(promptTokens: 0, completionTokens: 0, totalTokens: 0, contextUsed: 100, contextWindow: 65536),
            metrics: nil
        )
        writer.writeUser(text: "Continue")
        writer.writeToolCall(callId: "c2", tool: "workspace_list_files", arguments: .object([:]))
        writer.writeTurnEnd(
            stopReason: "stopped",
            kept: true,
            usage: ChatTranscript.Usage(promptTokens: 0, completionTokens: 0, totalTokens: 0, contextUsed: 200, contextWindow: 65536),
            metrics: nil
        )

        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: writer.filePath))
        XCTAssertEqual(loaded.turns.count, 2)
        XCTAssertEqual(loaded.turns[0].userText, "Write a blog outline")
        XCTAssertEqual(loaded.turns[0].transcriptMessages.last?.role, .assistant)
        XCTAssertEqual(loaded.turns[1].userText, "Continue")
        XCTAssertEqual(loaded.turns[1].transcriptMessages.map(\.role), [.user, .assistant, .user, .assistant])
    }
}
