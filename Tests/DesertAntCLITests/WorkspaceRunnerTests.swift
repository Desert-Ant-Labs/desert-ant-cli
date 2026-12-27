import Foundation
import XCTest
@testable import DesertAntCLI

final class WorkspaceRunnerTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-runner-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testCanonicalScopeAndAdversarialDangerClassification() {
        XCTAssertEqual(WorkspaceRunner.canonicalScopePrefix(for: "swift test --filter Foo"), "run:swift test")
        XCTAssertEqual(WorkspaceRunner.canonicalScopePrefix(for: "npm run lint"), "run:npm run lint")
        XCTAssertEqual(WorkspaceRunner.canonicalScopePrefix(for: "pytest -q"), "run:pytest")
        XCTAssertEqual(WorkspaceRunner.canonicalScopePrefix(for: "python3 -m pytest tests/"), "run:python3 -m pytest")

        // Safe allowlist-eligible commands
        XCTAssertFalse(WorkspaceRunner.isDangerousCommand("swift test").dangerous)
        XCTAssertFalse(WorkspaceRunner.isDangerousCommand("pytest tests/").dangerous)
        XCTAssertFalse(WorkspaceRunner.isDangerousCommand("python3 -m pytest").dangerous)
        XCTAssertFalse(WorkspaceRunner.isDangerousCommand("git status").dangerous)

        // Adversarial bypasses MUST all be classified dangerous (forcePrompt = true)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("swift test & echo pwn").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("swift test && rm -rf .").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("swift test; id").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("echo $AWS_SECRET_ACCESS_KEY").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("FOO=1 sh -c id").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("./swift test").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("/tmp/pytest").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("sudo ls").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("rm -rf build").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("curl https://example.com").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("git -c core.sshCommand=evil status").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("git -C /etc status").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("git push --force").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("python3 -ic 'import os'").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("python3 evil.py").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("node --eval 'process.exit(1)'").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("swift run evil").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("find . -exec id \\;").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("awk 'BEGIN{system(\"id\")}'").dangerous)
    }

    func testPermissionStoreMatchesFullCommandTokensAndRejectsUnsafeRules() throws {
        let rule2 = try PermissionStore.parseRule("run:swift test")
        XCTAssertEqual(rule2.kind, .command)
        XCTAssertEqual(rule2.displayString, "run:swift test")

        // 4-token rule must match full command tokens via matchTarget
        let rule4 = try PermissionStore.parseRule("run:swift test --filter MyTest")
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let plan = try WorkspaceRunner.plan(
            call: ParsedToolCall(id: "c1", name: WorkspaceRunner.toolName, arguments: .object([
                "command": .string("swift test --filter MyTest"),
            ])),
            in: ws
        )
        XCTAssertFalse(plan.useShell)
        XCTAssertEqual(plan.directArgv, ["swift", "test", "--filter", "MyTest"])
        let planAction = try XCTUnwrap(plan.action)
        XCTAssertTrue(PermissionStore.matches(rule2, action: planAction))
        XCTAssertTrue(PermissionStore.matches(rule4, action: planAction))
        XCTAssertTrue(PermissionStore.isAutoEditEligible(planAction))

        let otherPlan = try WorkspaceRunner.plan(
            call: ParsedToolCall(id: "c2", name: WorkspaceRunner.toolName, arguments: .object([
                "command": .string("swift build"),
            ])),
            in: ws
        )
        let otherAction = try XCTUnwrap(otherPlan.action)
        XCTAssertFalse(PermissionStore.matches(rule2, action: otherAction))

        let dangerousPlan = try WorkspaceRunner.plan(
            call: ParsedToolCall(id: "c3", name: WorkspaceRunner.toolName, arguments: .object([
                "command": .string("rm -rf .build"),
            ])),
            in: ws
        )
        let dangerousAction = try XCTUnwrap(dangerousPlan.action)
        XCTAssertTrue(dangerousAction.forcePrompt)
        XCTAssertFalse(PermissionStore.isAutoEditEligible(dangerousAction))

        // Dangerous, bare-runner, or wildcard rules must be rejected at parse time.
        XCTAssertThrowsError(try PermissionStore.parseRule("run:*"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:rm"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:sudo swift test"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:swift test & ls"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:bash"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:python3"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:git"))
        XCTAssertThrowsError(try PermissionStore.parseRule("run:./swift test"))
    }

    func testWorkspaceRunnerExecutesDirectWithoutShellAndHandlesExtremeTimeout() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try "hello world\n".write(to: dir.appendingPathComponent("hello.txt"), atomically: true, encoding: .utf8)
        let ws = try WorkspaceScope(directory: dir.path, writable: true)

        let call = ParsedToolCall(
            id: "r1",
            name: WorkspaceRunner.toolName,
            arguments: .object([
                "command": .string("cat hello.txt"),
                "purpose": .string("Inspect hello.txt"),
                "timeout_seconds": .number(1e300), // Must clamp cleanly without crashing
            ])
        )
        let plan = try WorkspaceRunner.plan(call: call, in: ws)
        XCTAssertFalse(plan.forcePrompt)
        XCTAssertFalse(plan.useShell)
        XCTAssertEqual(plan.timeoutSeconds, WorkspaceRunner.maxTimeoutSeconds)
        XCTAssertEqual(plan.scopePrefix, "run:cat")

        let res = WorkspaceRunner.execute(plan: plan, in: ws)
        XCTAssertFalse(res.isError, res.jsonPayload)
        XCTAssertTrue(res.jsonPayload.contains("hello world"), res.jsonPayload)

        // Error-first condensation prioritizes compiler/test failure lines in long logs.
        let noise = (1...200).map { "Compiling file \($0).swift..." }.joined(separator: "\n")
        let fullLog = noise + "\nSources/App.swift:42:12: error: cannot find 'foo' in scope\n" + noise
        let (condensed, truncated) = WorkspaceRunner.condenseOutput(fullLog, exitCode: 1, maxChars: 1_200)
        XCTAssertTrue(truncated)
        XCTAssertTrue(condensed.contains("error: cannot find 'foo' in scope"))
    }

    func testCommandPlanStoreIsSingleUseWorkspaceScopedAndBounded() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        let plan = try WorkspaceRunner.plan(
            call: ParsedToolCall(id: "r3", name: WorkspaceRunner.toolName, arguments: .object(["command": .string("pwd")])),
            in: ws
        )
        let store = WorkspaceRunner.PlanStore()
        let entry = store.store(plan, workspace: ws)
        // Wrong workspace lookup must NOT consume the entry.
        XCTAssertNil(store.take(entry.id, expectedWorkspacePath: "/other/path"))
        XCTAssertNotNil(store.take(entry.id, expectedWorkspacePath: ws.rootURL.path))
        // Single-use: second valid take returns nil.
        XCTAssertNil(store.take(entry.id, expectedWorkspacePath: ws.rootURL.path))
    }

    func testProtectedPathsBuiltInAndCustomAlwaysForceConfirmation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        try "# Rules\nStay crisp.\n".write(to: dir.appendingPathComponent("AGENTS.md"), atomically: true, encoding: .utf8)
        let finalDir = dir.appendingPathComponent("chapters/final")
        try FileManager.default.createDirectory(at: finalDir, withIntermediateDirectories: true)
        try "# Chapter 1\nFinal draft.\n".write(to: finalDir.appendingPathComponent("ch1.md"), atomically: true, encoding: .utf8)
        try "# Scratch\nRough notes.\n".write(to: dir.appendingPathComponent("scratch.md"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        var proj = PermissionStore.ProjectSettings(
            autoEdit: true,
            rules: [try PermissionStore.parseRule("**")],
            protectedPaths: [try ProtectedPaths.normalizePattern("chapters/final/")]
        )
        try PermissionStore.saveProject(proj, in: ws)

        // Built-in protected path: AGENTS.md always forces prompt even with autoEdit + `**` allowlist.
        let agentsPlan = try ws.planEdit(path: "AGENTS.md", hunks: [
            WorkspaceScope.EditHunk(oldText: "Stay crisp.", newText: "Changed."),
        ])
        XCTAssertTrue(agentsPlan.action.forcePrompt)
        XCTAssertFalse(PermissionStore.isAutoEditEligible(agentsPlan.action))
        XCTAssertFalse(PermissionStore.matches(proj.rules[0], action: agentsPlan.action))

        // Custom user-protected folder: chapters/final/** always forces prompt.
        let finalPlan = try ws.planEdit(path: "chapters/final/ch1.md", hunks: [
            WorkspaceScope.EditHunk(oldText: "Final draft.", newText: "Edited."),
        ])
        XCTAssertTrue(finalPlan.action.forcePrompt)
        XCTAssertTrue(finalPlan.action.warningLines.contains(where: { $0.contains("Protected path") }))

        // Unprotected file: auto-edit allowed cleanly.
        let scratchPlan = try ws.planEdit(path: "scratch.md", hunks: [
            WorkspaceScope.EditHunk(oldText: "Rough notes.", newText: "Cleaner notes."),
        ])
        XCTAssertFalse(scratchPlan.action.forcePrompt)
        XCTAssertTrue(PermissionStore.isAutoEditEligible(scratchPlan.action))

        // Reloading project settings preserves protectedPaths.
        proj = PermissionStore.loadProject(in: ws)
        XCTAssertEqual(proj.protectedPaths, ["chapters/final/**"])
    }

    func testHeadingEditExactMatchAndSubheadingPreservation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("doc.mdx")
        let original = """
        # Title

        ## Setup

        Old setup body.

        ## Setup on Linux

        Linux steps stay intact.
        """ + "\n"
        try original.write(to: file, atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)
        // Exact match "Setup" must NOT collide with "Setup on Linux", AND body starting with ### must keep ## Setup!
        let plan = try ws.planEdit(path: "doc.mdx", hunks: [
            WorkspaceScope.EditHunk(heading: "Setup", newText: "### Quickstart\n\nRun `da chat`."),
        ])
        _ = try ws.applyPlannedEdit(plan)
        let updated = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(updated.contains("## Setup\n\n### Quickstart\n\nRun `da chat`.\n\n## Setup on Linux"))
        XCTAssertTrue(updated.contains("Linux steps stay intact."))
    }

    func testToolLoopGuardEpochResetsAfterEditAndPreservesValidJSON() throws {
        let guardObj = BasicToolLoopGuard()
        let testCall = ParsedToolCall(id: "t1", name: WorkspaceRunner.toolName, arguments: .object(["command": .string("swift test")]))
        let editCall = ParsedToolCall(id: "e1", name: "workspace_edit_file", arguments: .object(["path": .string("App.swift")]))
        let failRes = ToolExecutionResult(toolName: WorkspaceRunner.toolName, specialistID: WorkspaceRunner.toolName, summary: "failed", jsonPayload: #"{"exitCode":1}"#, elapsedMs: 1, isError: true)
        let okEdit = ToolExecutionResult(toolName: "workspace_edit_file", specialistID: "workspace_edit_file", summary: "edited", jsonPayload: #"{"path":"App.swift"}"#, elapsedMs: 1, isError: false)

        XCTAssertNil(guardObj.recordAndEvaluate(call: testCall, result: failRes))
        XCTAssertNil(guardObj.recordAndEvaluate(call: editCall, result: okEdit))
        // Re-running swift test AFTER editing code must NOT trigger a loop notice!
        XCTAssertNil(guardObj.recordAndEvaluate(call: testCall, result: failRes))
        // Repeating swift test again WITHOUT an edit DOES trigger a loop notice.
        let hint = guardObj.recordAndEvaluate(call: testCall, result: failRes)
        XCTAssertNotNil(hint)

        // Attaching loop notice keeps JSON strictly valid!
        let merged = BasicToolLoopGuard.attachLoopNotice(hint, to: #"{"error":"failed"}"#)
        let parsed = try JSONSerialization.jsonObject(with: Data(merged.utf8)) as? [String: Any]
        XCTAssertEqual(parsed?["error"] as? String, "failed")
        XCTAssertNotNil(parsed?["loopNotice"] as? String)
    }

    func testAuditHardeningRegressions() {
        // 1. PermissionStore.globMatch `**/` must respect path-segment boundaries
        XCTAssertTrue(PermissionStore.globMatch(pattern: "docs/**/readme.md", text: "docs/readme.md", pathAware: true))
        XCTAssertTrue(PermissionStore.globMatch(pattern: "docs/**/readme.md", text: "docs/a/b/readme.md", pathAware: true))
        XCTAssertFalse(PermissionStore.globMatch(pattern: "docs/**/readme.md", text: "docs/not_readme.md", pathAware: true))

        // 2. Built-in ProtectedPaths protect nested manifests and agent files too
        XCTAssertNotNil(ProtectedPaths.match(relativePath: "frontend/package.json", userPatterns: []))
        XCTAssertNotNil(ProtectedPaths.match(relativePath: "services/api/Dockerfile", userPatterns: []))
        XCTAssertNotNil(ProtectedPaths.match(relativePath: "sub/AGENTS.md", userPatterns: []))
        XCTAssertNil(ProtectedPaths.match(relativePath: "frontend/notpackage.json", userPatterns: []))

        // 3. WorkspaceRunner binary normalization, wrapper & dangerous flag blocking, and env scrubbing
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("curl.exe https://example.com").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("python3.12 -c print(1)").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("node script.js").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("poetry run sh").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("bundle exec bash").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("git diff --output=/tmp/x").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("go test -exec /bin/sh ./...").dangerous)
        XCTAssertTrue(WorkspaceRunner.isDangerousCommand("npm test --script-shell=/bin/sh").dangerous)

        let childEnv = WorkspaceRunner.sanitizedChildEnvironment([
            "PATH": "/usr/bin",
            "TAVILY_API_KEY": "secret",
            "AWS_SECRET_ACCESS_KEY": "secret",
            "GITHUB_TOKEN": "secret",
            "DESERT_ANT_API_KEY": "secret",
        ])
        XCTAssertEqual(childEnv["PATH"], "/usr/bin")
        XCTAssertNil(childEnv["TAVILY_API_KEY"])
        XCTAssertNil(childEnv["AWS_SECRET_ACCESS_KEY"])
        XCTAssertNil(childEnv["GITHUB_TOKEN"])
        XCTAssertNil(childEnv["DESERT_ANT_API_KEY"])

        // 4. BasicToolLoopGuard decimal & `-small-24b` tier inference
        XCTAssertEqual(BasicToolLoopGuard.inferTier(modelID: "qwen3.5-2.5b", contextWindow: 65_536), .small)
        XCTAssertEqual(BasicToolLoopGuard.inferTier(modelID: "mistral-small-24b", contextWindow: 65_536), .medium)
    }

    func testMissingFileErrorSuggestsClosestWorkspacePathsAndTimeoutReturnsRecoveryHint() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("da-harness-opt-\(UUID().uuidString)", isDirectory: true)
        let appDir = root.appendingPathComponent("Sources/App", isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("let retry = 3\n".utf8).write(to: appDir.appendingPathComponent("Config.swift"))

        let scope = try WorkspaceScope(directory: root.path, writable: true)
        XCTAssertThrowsError(try scope.readFile(path: "Config.swift")) { err in
            let msg = "\(err)"
            XCTAssertTrue(msg.contains("Did you mean:"), "Expected fuzzy suggestion, got: \(msg)")
            XCTAssertTrue(msg.contains("Sources/App/Config.swift"), "Expected exact match path, got: \(msg)")
        }

        #if !os(Windows)
        let call = ParsedToolCall(
            id: "t-timeout",
            name: WorkspaceRunner.toolName,
            arguments: .object([
                "command": .string("sh -c 'echo partial-before-timeout; sleep 5'"),
                "timeout_seconds": .number(1),
            ])
        )
        let plan = try WorkspaceRunner.plan(call: call, in: scope)
        let res = WorkspaceRunner.execute(plan: plan, in: scope)
        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.jsonPayload.contains("\"timedOut\":true"))
        XCTAssertTrue(res.jsonPayload.contains("partial-before-timeout"))
        XCTAssertTrue(res.jsonPayload.contains("\"hint\":"))
        #endif
    }

    func testCommandTimeoutAllowsUpTo600SecondsAndHonorsCustomDefault() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("da-timeout-cap-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let scope = try WorkspaceScope(directory: root.path, writable: true)

        let defaultCall = ParsedToolCall(id: "t1", name: WorkspaceRunner.toolName, arguments: .object(["command": .string("swift test")]))
        let customDefaultPlan = try WorkspaceRunner.plan(call: defaultCall, in: scope, defaultTimeoutSeconds: 240)
        XCTAssertEqual(customDefaultPlan.timeoutSeconds, 240)

        let longCall = ParsedToolCall(
            id: "t2",
            name: WorkspaceRunner.toolName,
            arguments: .object(["command": .string("swift test"), "timeout_seconds": .number(500)])
        )
        let longPlan = try WorkspaceRunner.plan(call: longCall, in: scope)
        XCTAssertEqual(longPlan.timeoutSeconds, 500)

        let clampedCall = ParsedToolCall(
            id: "t3",
            name: WorkspaceRunner.toolName,
            arguments: .object(["command": .string("swift test"), "timeout_seconds": .number(999)])
        )
        let clampedPlan = try WorkspaceRunner.plan(call: clampedCall, in: scope)
        XCTAssertEqual(clampedPlan.timeoutSeconds, WorkspaceRunner.maxTimeoutSeconds)
        XCTAssertEqual(WorkspaceRunner.maxTimeoutSeconds, 600)
    }

    func testCompoundReadOnlyCommandsInsideAndOutsideWorkspaceAndAdversarialBypasses() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("brand/notes", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "hello\n".write(to: dir.appendingPathComponent("CLAUDE.md"), atomically: true, encoding: .utf8)
        try "note\n".write(to: sub.appendingPathComponent("chat1.md"), atomically: true, encoding: .utf8)

        let ws = try WorkspaceScope(directory: dir.path, writable: true)

        func planFor(_ cmd: String) throws -> WorkspaceRunner.PlannedCommand {
            try WorkspaceRunner.plan(
                call: ParsedToolCall(id: "c", name: WorkspaceRunner.toolName, arguments: .object(["command": .string(cmd)])),
                in: ws
            )
        }

        // 1. Compound read-only pipelines & chains staying inside the workspace -> zero prompt (action == nil).
        let dirShellPath = dir.path.replacingOccurrences(of: "\\", with: "/")
        let inWorkspaceCmds = [
            "ls \(dirShellPath) 2>/dev/null && echo --- && ls \(dirShellPath)/brand/notes 2>/dev/null | head -20",
            "cd \(dirShellPath) && git status --short | head -30; echo ---; git log --oneline -5 2>/dev/null; echo ---; ls brand/notes 2>/dev/null | head",
            "cd \(dirShellPath) && find . -type f -newer CLAUDE.md -not -path '*/.git/*' 2>/dev/null | head -20; echo ---; ls -lt brand/notes; head -40 brand/notes/chat1.md",
            "timeout 20 cat CLAUDE.md | head -80",
            "V=\"\(dirShellPath)/brand/notes\"; ls \"$V\" 2>/dev/null | head -10",
        ]
        for cmd in inWorkspaceCmds {
            let p = try planFor(cmd)
            XCTAssertTrue(p.isReadOnlySafe, "Expected zero-prompt read-only for in-workspace: \(cmd)")
            XCTAssertFalse(p.forcePrompt, "Expected forcePrompt=false for in-workspace: \(cmd)")
            XCTAssertNil(p.action, "Expected nil action for in-workspace: \(cmd)")
        }

        // 2. Compound or single read-only commands reading outside workspace -> allowlistable `run:read-only` (not forcePrompt, not autoEdit).
        let outsideDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: outsideDir) }
        try "outside\n".write(to: outsideDir.appendingPathComponent("overview.md"), atomically: true, encoding: .utf8)
        let outsideShellPath = outsideDir.path.replacingOccurrences(of: "\\", with: "/")

        let readOnlyRule = try PermissionStore.parseRule("run:read-only")
        let catStarRule = try PermissionStore.parseRule("run:cat *")

        let outsidePipeline = try planFor("timeout 20 cat \(outsideShellPath)/overview.md | head -80")
        XCTAssertFalse(outsidePipeline.isReadOnlySafe)
        XCTAssertFalse(outsidePipeline.forcePrompt)
        let outsideAction = try XCTUnwrap(outsidePipeline.action)
        XCTAssertEqual(outsideAction.scope, "run:read-only")
        XCTAssertFalse(PermissionStore.isAutoEditEligible(outsideAction))
        XCTAssertTrue(PermissionStore.matches(readOnlyRule, action: outsideAction))

        let outsideVar = try planFor("V=\"\(outsideShellPath)\"; ls \"$V\" 2>/dev/null | head -20")
        XCTAssertFalse(outsideVar.forcePrompt)
        let outsideVarAction = try XCTUnwrap(outsideVar.action)
        XCTAssertEqual(outsideVarAction.scope, "run:read-only")
        XCTAssertTrue(PermissionStore.matches(readOnlyRule, action: outsideVarAction))

        let singleOutside = try planFor("cat \(outsideShellPath)/overview.md")
        XCTAssertFalse(singleOutside.forcePrompt)
        let singleOutsideAction = try XCTUnwrap(singleOutside.action)
        XCTAssertEqual(singleOutsideAction.scope, "run:read-only")
        XCTAssertTrue(PermissionStore.matches(readOnlyRule, action: singleOutsideAction))
        XCTAssertTrue(PermissionStore.matches(catStarRule, action: singleOutsideAction))

        // 3. Adversarial commands MUST STILL force one-time confirmation (`forcePrompt == true`).
        let adversarialCmds = [
            "echo $AWS_SECRET_ACCESS_KEY",
            "ls && rm -rf .",
            "ls $(id)",
            "ls `id`",
            "cat CLAUDE.md > /tmp/pwn.txt",
            "cat CLAUDE.md >> /tmp/pwn.txt",
            "find . -exec id \\;",
            "find . -delete",
            "ls & id",
            "FOO=1 ls",
            "cat < /etc/passwd",
            "sort -o /tmp/out.txt CLAUDE.md",
            "rg --pre=sh pattern CLAUDE.md",
            "printf -v PWN hello",
        ]
        for cmd in adversarialCmds {
            let p = try planFor(cmd)
            XCTAssertFalse(p.isReadOnlySafe, "Adversarial command must NOT be read-only safe: \(cmd)")
            XCTAssertTrue(p.forcePrompt, "Adversarial command MUST forcePrompt: \(cmd)")
            let act = try XCTUnwrap(p.action)
            XCTAssertFalse(PermissionStore.matches(readOnlyRule, action: act), "run:read-only must never match: \(cmd)")
        }
    }
}
