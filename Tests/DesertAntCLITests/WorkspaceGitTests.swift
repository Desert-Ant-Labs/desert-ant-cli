import Foundation
import XCTest
@testable import DesertAntCLI

final class WorkspaceGitTests: XCTestCase {

    private func makeGitWorkspace(writable: Bool = true) throws -> (URL, WorkspaceScope) {
        guard WorkspaceGit.findGitBinary() != nil else {
            throw XCTSkip("git binary not installed")
        }
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-git-test-\(UUID().uuidString)")
        let dir = base.appendingPathComponent("repo", isDirectory: true)
        let state = base.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        XCTAssertEqual(WorkspaceGit.runGit(["init", "-q", "-b", "main"], in: dir).exitCode, 0)
        XCTAssertEqual(WorkspaceGit.runGit(["config", "user.name", "Test User"], in: dir).exitCode, 0)
        XCTAssertEqual(WorkspaceGit.runGit(["config", "user.email", "test@example.com"], in: dir).exitCode, 0)
        // Git for Windows can restore files with CRLF line endings.
        XCTAssertEqual(WorkspaceGit.runGit(["config", "core.autocrlf", "false"], in: dir).exitCode, 0)

        try "# Demo\nLine 2\nLine 3\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(WorkspaceGit.runGit(["add", "README.md"], in: dir).exitCode, 0)
        XCTAssertEqual(WorkspaceGit.runGit(["commit", "-q", "-m", "Initial commit"], in: dir).exitCode, 0)

        let ws = try WorkspaceScope(directory: dir.path, writable: writable, stateDirectory: state)
        return (dir, ws)
    }

    private func call(_ args: [String: ToolJSONValue]) -> ParsedToolCall {
        ParsedToolCall(id: "git_1", name: WorkspaceGit.toolName, arguments: .object(args))
    }

    func testReadOnlyGitActionsRunWithoutApprovalPrompt() async throws {
        let (dir, ws) = try makeGitWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        // Modify README.md so diff & status have real data.
        try "# Demo\nLine 2 edited\nLine 3\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        var promptsAsked = 0
        let executor = ToolExecutor(
            specialists: false,
            workspace: ws,
            web: false,
            permissions: ToolPermissions { _ in
                promptsAsked += 1
                return .deny
            }
        )

        XCTAssertTrue(executor.definitions().contains { $0.name == WorkspaceGit.toolName })
        XCTAssertEqual(WorkspaceGit.currentBranch(in: ws), "main")

        let status = await executor.execute(call(["action": .string("status")]))
        XCTAssertFalse(status.isError, status.summary)
        XCTAssertTrue(status.jsonPayload.contains("README.md"))

        let diff = await executor.execute(call(["action": .string("diff"), "path": .string("README.md")]))
        XCTAssertFalse(diff.isError, diff.summary)
        XCTAssertTrue(diff.jsonPayload.contains("Line 2 edited"))

        let log = await executor.execute(call(["action": .string("log"), "limit": .number(5)]))
        XCTAssertFalse(log.isError, log.summary)
        XCTAssertTrue(log.jsonPayload.contains("Initial commit"))

        let show = await executor.execute(call(["action": .string("show"), "ref": .string("HEAD"), "stat": .bool(true)]))
        XCTAssertFalse(show.isError, show.summary)
        XCTAssertTrue(show.jsonPayload.contains("README.md"))

        let blame = await executor.execute(call(["action": .string("blame"), "path": .string("README.md"), "start_line": .number(1), "end_line": .number(2)]))
        XCTAssertFalse(blame.isError, blame.summary)
        XCTAssertTrue(blame.jsonPayload.contains("Test User"))

        let branch = await executor.execute(call(["action": .string("branch")]))
        XCTAssertFalse(branch.isError, branch.summary)
        XCTAssertTrue(branch.jsonPayload.contains("main"))

        XCTAssertEqual(promptsAsked, 0, "Read-only git actions must not ask for approval")
    }

    func testMutatingGitActionsRequireApprovalAndWorkEndToEnd() async throws {
        let (dir, ws) = try makeGitWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        try "# Demo\nLine 2 updated\nLine 3\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        // 1. Denied under denyAll without touching repo state.
        let denyExec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: .denyAll)
        let deniedCommit = await denyExec.execute(call([
            "action": .string("commit"),
            "message": .string("Should not run"),
            "paths": .array([.string("README.md")]),
        ]))
        XCTAssertTrue(deniedCommit.isError)
        XCTAssertTrue(deniedCommit.declined)

        // 2. Approved workflow: stage -> unstage -> stage -> commit -> checkout -b -> discard.
        var askedScopes: [String] = []
        let allowExec = ToolExecutor(
            specialists: false,
            workspace: ws,
            web: false,
            permissions: ToolPermissions { action in
                askedScopes.append(action.scope)
                return .once
            }
        )

        let stage = await allowExec.execute(call(["action": .string("stage"), "paths": .array([.string("README.md")])]))
        XCTAssertFalse(stage.isError, stage.summary)

        let stagedDiff = await allowExec.execute(call(["action": .string("diff"), "staged": .bool(true)]))
        XCTAssertFalse(stagedDiff.isError)
        XCTAssertTrue(stagedDiff.jsonPayload.contains("Line 2 updated"))

        let unstage = await allowExec.execute(call(["action": .string("unstage"), "paths": .array([.string("README.md")])]))
        XCTAssertFalse(unstage.isError, unstage.summary)

        let commit = await allowExec.execute(call([
            "action": .string("commit"),
            "message": .string("docs: update README"),
            "paths": .array([.string("README.md")]),
        ]))
        XCTAssertFalse(commit.isError, commit.summary)
        XCTAssertTrue(commit.summary.hasPrefix("committed "))

        let checkoutNew = await allowExec.execute(call([
            "action": .string("checkout"),
            "branch": .string("feat/demo"),
            "create": .bool(true),
        ]))
        XCTAssertFalse(checkoutNew.isError, checkoutNew.summary)
        XCTAssertEqual(WorkspaceGit.currentBranch(in: ws), "feat/demo")

        // Edit README.md and discard via workspace_git.
        try "temporary edit\n".write(to: dir.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let discard = await allowExec.execute(call(["action": .string("discard"), "paths": .array([.string("README.md")])]))
        XCTAssertFalse(discard.isError, discard.summary)
        let restored = try String(contentsOf: dir.appendingPathComponent("README.md"), encoding: .utf8)
        XCTAssertEqual(restored, "# Demo\nLine 2 updated\nLine 3\n")

        XCTAssertEqual(askedScopes, ["git:stage", "git:unstage", "git:commit", "git:checkout", "git:discard"])
    }

    func testGitSecurityGuardrailsBlockReadOnlySecretsFlagInjectionAndUnsupportedActions() async throws {
        let (dir, roWs) = try makeGitWorkspace(writable: false)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        try "SECRET=1\n".write(to: dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)

        let roExec = ToolExecutor(specialists: false, workspace: roWs, web: false, permissions: ToolPermissions { _ in .once })

        // Read-only workspace blocks mutating git actions.
        let blocked = await roExec.execute(call(["action": .string("commit"), "message": .string("nope")]))
        XCTAssertTrue(blocked.isError)
        XCTAssertTrue(blocked.summary.contains("read-only"))

        // Unsupported destructive/remote actions are rejected.
        for forbidden in ["push", "reset", "clean", "rebase"] {
            let res = await roExec.execute(call(["action": .string(forbidden)]))
            XCTAssertTrue(res.isError, "Expected \(forbidden) to be rejected")
        }

        // Flag injection via ref or branch starting with '-' is rejected.
        let badRef = await roExec.execute(call(["action": .string("diff"), "ref": .string("--output=/tmp/pwn")]))
        XCTAssertTrue(badRef.isError)

        // Secret .env is hidden from status and cannot be staged even in writable workspace.
        let status = await roExec.execute(call(["action": .string("status")]))
        XCTAssertFalse(status.isError)
        XCTAssertFalse(status.jsonPayload.contains(".env"))

        let rwWs = try WorkspaceScope(directory: dir.path, writable: true, stateDirectory: dir.deletingLastPathComponent().appendingPathComponent("state2"))
        let rwExec = ToolExecutor(specialists: false, workspace: rwWs, web: false, permissions: ToolPermissions { _ in .once })
        let stageEnv = await rwExec.execute(call(["action": .string("stage"), "paths": .array([.string(".env")])]))
        XCTAssertTrue(stageEnv.isError)
    }

    func testGitLogSearchFunctionContextDiffRepoSummaryAndStash() async throws {
        let (dir, ws) = try makeGitWorkspace()
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }

        let exec = ToolExecutor(specialists: false, workspace: ws, web: false, permissions: ToolPermissions { _ in .once })

        // Commit a unique symbol so pickaxe (-S) and --grep find it.
        try "func uniquePickaxeSymbol() -> Int { return 7 }\n".write(to: dir.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        let c1 = await exec.execute(call([
            "action": .string("commit"),
            "message": .string("feat: add unique calculator helper"),
            "paths": .array([.string("Calc.swift")]),
        ]))
        XCTAssertFalse(c1.isError, c1.summary)

        let byGrep = await exec.execute(call(["action": .string("log"), "grep": .string("calculator")]))
        XCTAssertFalse(byGrep.isError)
        XCTAssertTrue(byGrep.jsonPayload.contains("unique calculator helper"))

        let byPickaxe = await exec.execute(call(["action": .string("log"), "search": .string("uniquePickaxeSymbol")]))
        XCTAssertFalse(byPickaxe.isError)
        XCTAssertTrue(byPickaxe.jsonPayload.contains("unique calculator helper"))

        // Modify Calc.swift and check repoSummary + function_context diff + stash push/list/pop.
        try "func uniquePickaxeSymbol() -> Int { return 99 }\n".write(to: dir.appendingPathComponent("Calc.swift"), atomically: true, encoding: .utf8)
        try "untracked note\n".write(to: dir.appendingPathComponent("Note.md"), atomically: true, encoding: .utf8)

        let summary = try XCTUnwrap(WorkspaceGit.repoSummary(in: ws))
        XCTAssertEqual(summary.branch, "main")
        XCTAssertEqual(summary.dirtyCount, 2)
        XCTAssertEqual(summary.fileStatus["Calc.swift"], "M")
        XCTAssertEqual(summary.fileStatus["Note.md"], "?")

        let fnDiff = await exec.execute(call(["action": .string("diff"), "path": .string("Calc.swift"), "function_context": .bool(true)]))
        XCTAssertFalse(fnDiff.isError)
        XCTAssertTrue(fnDiff.jsonPayload.contains("return 99"))

        let stashPush = await exec.execute(call(["action": .string("stash"), "stash_action": .string("push"), "message": .string("wip calc")]))
        XCTAssertFalse(stashPush.isError, stashPush.summary)

        let stashList = await exec.execute(call(["action": .string("stash_list")]))
        XCTAssertFalse(stashList.isError)
        XCTAssertTrue(stashList.jsonPayload.contains("wip calc"))

        let stashPop = await exec.execute(call(["action": .string("stash"), "stash_action": .string("pop")]))
        XCTAssertFalse(stashPop.isError, stashPop.summary)
        XCTAssertTrue(try String(contentsOf: dir.appendingPathComponent("Calc.swift"), encoding: .utf8).contains("return 99"))
    }
}
