import Foundation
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
}
