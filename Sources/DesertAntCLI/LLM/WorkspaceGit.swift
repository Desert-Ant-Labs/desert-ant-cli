import Foundation

/// Safe, structured local Git support for `WorkspaceScope` (`workspace_git` tool + fast repo queries).
///
/// Read-only actions (`status`, `diff`, `log`, `show`, `blame`, `branch`) run immediately with
/// bounded output (50 KB / 2000 lines) so large diffs never blow context.
/// Mutating local actions (`stage`, `unstage`, `commit`, `checkout`, `discard`) require explicit
/// user approval via `ToolPermissions` in `da chat` or inline confirmation in Web Chat, and
/// strictly reject destructive/remote operations (`push`, `reset --hard`, `clean`, `rebase`).
enum WorkspaceGit {
    static let toolName = "workspace_git"
    static let maxOutputBytes = 50 * 1024
    static let maxOutputLines = 2000
    static let defaultTimeoutSeconds: Double = 15.0

    static let readOnlyActions: Set<String> = ["status", "diff", "log", "show", "blame", "branch", "stash_list"]
    static let mutatingActions: Set<String> = ["stage", "add", "unstage", "commit", "checkout", "switch", "discard", "stash"]

    struct RepoSummary: Sendable, Equatable {
        let branch: String
        let dirtyCount: Int
        let ahead: Int
        let behind: Int
        let fileStatus: [String: String] // relPath -> "M" | "A" | "?"
    }

    struct CommandOutput: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool

        var stdoutText: String { String(decoding: stdout, as: UTF8.self) }
        var stderrText: String { String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    // MARK: - Git Discovery & Repo Detection

    private static let gitProbeLock = NSLock()
    nonisolated(unsafe) private static var didProbeGit = false
    nonisolated(unsafe) private static var cachedGitPath: String? = nil

    static func findGitBinary() -> String? {
        gitProbeLock.lock()
        if didProbeGit {
            let hit = cachedGitPath
            gitProbeLock.unlock()
            return hit
        }
        gitProbeLock.unlock()

        let found = probeGitBinary()
        gitProbeLock.lock()
        didProbeGit = true
        cachedGitPath = found
        gitProbeLock.unlock()
        return found
    }

    private static func probeGitBinary() -> String? {
        let fm = FileManager.default
        #if os(Windows)
        let exeName = "git.exe"
        let sep: Character = ";"
        let fallbacks = [
            "C:\\Program Files\\Git\\cmd\\git.exe",
            "C:\\Program Files\\Git\\bin\\git.exe",
        ]
        #else
        let exeName = "git"
        let sep: Character = ":"
        let fallbacks = [
            "/usr/bin/git",
            "/opt/homebrew/bin/git",
            "/usr/local/bin/git",
        ]
        #endif

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: sep) where !dir.isEmpty {
                let candidate = (String(dir) as NSString).appendingPathComponent(exeName)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        for candidate in fallbacks where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    /// Walks up from `directory` to check whether it sits inside a git working tree (fast, no subprocess).
    static func isGitRepository(at directory: URL) -> Bool {
        let fm = FileManager.default
        var current = directory.standardizedFileURL
        for _ in 0..<32 {
            let dotGit = current.appendingPathComponent(".git")
            if fm.fileExists(atPath: dotGit.path) {
                return true
            }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return false
    }

    /// Returns the active git branch name (or short HEAD SHA when detached), or nil if not a git repo.
    static func currentBranch(in workspace: WorkspaceScope) -> String? {
        guard isGitRepository(at: workspace.rootURL) else { return nil }
        let res = runGit(["symbolic-ref", "--short", "HEAD"], in: workspace.rootURL, timeoutSeconds: 3.0)
        if res.exitCode == 0 {
            let name = res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        let rev = runGit(["rev-parse", "--short", "HEAD"], in: workspace.rootURL, timeoutSeconds: 3.0)
        if rev.exitCode == 0 {
            let sha = rev.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sha.isEmpty { return "detached:\(sha)" }
        }
        return nil
    }

    /// Single-call summary of branch, ahead/behind, dirty count, and per-file status badges (`M`, `A`, `?`).
    static func repoSummary(in workspace: WorkspaceScope) -> RepoSummary? {
        guard isGitRepository(at: workspace.rootURL) else { return nil }
        let res = runGit(["status", "--porcelain=v2", "--branch", "-z"], in: workspace.rootURL, timeoutSeconds: 4.0)
        guard !res.timedOut, res.exitCode == 0 else {
            guard let br = currentBranch(in: workspace) else { return nil }
            return RepoSummary(branch: br, dirtyCount: 0, ahead: 0, behind: 0, fileStatus: [:])
        }

        var branch = "(detached)"
        var ahead = 0
        var behind = 0
        var fileStatus: [String: String] = [:]

        let tokens = res.stdout.split(separator: 0x00)
        var i = 0
        while i < tokens.count {
            let s = String(decoding: tokens[i], as: UTF8.self)
            i += 1
            if s.hasPrefix("# branch.head ") {
                branch = String(s.dropFirst("# branch.head ".count))
            } else if s.hasPrefix("# branch.ab ") {
                let parts = s.dropFirst("# branch.ab ".count).split(separator: " ")
                if parts.count >= 2 {
                    ahead = Int(parts[0].dropFirst()) ?? 0
                    behind = Int(parts[1].dropFirst()) ?? 0
                }
            } else if s.hasPrefix("? ") {
                let p = String(s.dropFirst(2))
                if !isHiddenOrSecretRelative(p) { fileStatus[p] = "?" }
            } else if s.hasPrefix("1 ") || s.hasPrefix("u ") {
                let cols = s.split(separator: " ", maxSplits: 8)
                guard cols.count >= 9 else { continue }
                let xy = Array(cols[1])
                let p = String(cols[8])
                if isHiddenOrSecretRelative(p) { continue }
                let badge = (xy.count == 2 && xy[0] == "A" && xy[1] == ".") ? "A" : "M"
                fileStatus[p] = badge
            } else if s.hasPrefix("2 ") {
                let cols = s.split(separator: " ", maxSplits: 9)
                if cols.count >= 10 {
                    let p = String(cols[9])
                    if !isHiddenOrSecretRelative(p) { fileStatus[p] = "M" }
                }
                // Rename entry in -z mode is followed by the original path token; skip it.
                if i < tokens.count { i += 1 }
            }
        }
        return RepoSummary(
            branch: branch,
            dirtyCount: fileStatus.count,
            ahead: ahead,
            behind: behind,
            fileStatus: fileStatus
        )
    }

    static func fileStatusMap(in workspace: WorkspaceScope) -> [String: String] {
        repoSummary(in: workspace)?.fileStatus ?? [:]
    }

    // MARK: - Subprocess Execution (Safe, Timeout-Guarded, No Shell)

    static func runGit(
        _ arguments: [String],
        in directory: URL,
        timeoutSeconds: Double = defaultTimeoutSeconds
    ) -> CommandOutput {
        guard let gitPath = findGitBinary() else {
            return CommandOutput(
                exitCode: 127,
                stdout: Data(),
                stderr: Data("git is not installed on this machine.".utf8),
                timedOut: false
            )
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gitPath)
        proc.arguments = arguments
        proc.currentDirectoryURL = directory

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_PAGER"] = "cat"
        env["LC_ALL"] = "C"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return CommandOutput(
                exitCode: 127,
                stdout: Data(),
                stderr: Data("Failed to run git: \(error.localizedDescription)".utf8),
                timedOut: false
            )
        }

        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            var finished = false
            var timedOut = false
            func markTimedOutIfRunning(_ proc: Process) {
                lock.lock()
                let shouldKill = !finished && proc.isRunning
                if shouldKill { timedOut = true }
                lock.unlock()
                if shouldKill { proc.terminate() }
            }
            func markFinished() -> Bool {
                lock.lock()
                finished = true
                let t = timedOut
                lock.unlock()
                return t
            }
        }
        final class DataBox: @unchecked Sendable { var data = Data() }

        let flag = FlagBox()
        let timer = DispatchWorkItem { flag.markTimedOutIfRunning(proc) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)

        let errBox = DataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        group.wait()
        proc.waitUntilExit()
        timer.cancel()
        let didTimeout = flag.markFinished()

        return CommandOutput(
            exitCode: proc.terminationStatus,
            stdout: outData,
            stderr: errBox.data,
            timedOut: didTimeout
        )
    }

    // MARK: - Tool Definition

    static func toolDefinition(for workspace: WorkspaceScope) -> ServeToolDefinition {
        let writeNote = workspace.writable
            ? "Mutating actions (stage, unstage, commit, checkout, discard) ask for user approval before running. Remote/destructive actions (push, reset --hard, clean, rebase) are intentionally disabled."
            : "Folder is read-only: only read actions (status, diff, log, show, blame, branch) are allowed."
        return ServeToolDefinition(
            name: toolName,
            description: "Inspect and manage the Git repository in '\(workspace.displayName)'. Read actions (status, diff, log, show, blame, branch) run immediately with bounded output. \(writeNote)",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "action": .object([
                        "type": .string("string"),
                        "enum": .array([
                            .string("status"), .string("diff"), .string("log"),
                            .string("show"), .string("blame"), .string("branch"),
                            .string("stash_list"),
                            .string("stage"), .string("unstage"), .string("commit"),
                            .string("checkout"), .string("discard"), .string("stash"),
                        ]),
                        "description": .string("Git operation to run."),
                    ]),
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Optional relative file or directory path for diff, log, show, or blame."),
                    ]),
                    "paths": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Relative file paths for stage, unstage, commit, or discard."),
                    ]),
                    "staged": .object([
                        "type": .string("boolean"),
                        "description": .string("For diff: show staged (--cached) changes instead of unstaged changes."),
                    ]),
                    "stat": .object([
                        "type": .string("boolean"),
                        "description": .string("For diff, log, or show: include or show compact --stat file summaries."),
                    ]),
                    "function_context": .object([
                        "type": .string("boolean"),
                        "description": .string("For diff: include whole enclosing function context (-W) around each changed hunk."),
                    ]),
                    "grep": .object([
                        "type": .string("string"),
                        "description": .string("For log: filter commits whose commit message matches this string."),
                    ]),
                    "search": .object([
                        "type": .string("string"),
                        "description": .string("For log: pickaxe search (-S) for commits that added or removed this exact string/symbol."),
                    ]),
                    "stash_action": .object([
                        "type": .string("string"),
                        "enum": .array([.string("push"), .string("pop")]),
                        "description": .string("For stash: 'push' (default) to stash working changes, or 'pop' to re-apply the latest stash."),
                    ]),
                    "ref": .object([
                        "type": .string("string"),
                        "description": .string("Commit hash, branch, tag, or range (e.g. HEAD~1, main..HEAD) for diff, log, or show."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("For log: maximum commits to return (1 to 50, default 15)."),
                    ]),
                    "start_line": .object([
                        "type": .string("integer"),
                        "description": .string("For blame: optional 1-based start line."),
                    ]),
                    "end_line": .object([
                        "type": .string("integer"),
                        "description": .string("For blame: optional 1-based inclusive end line."),
                    ]),
                    "message": .object([
                        "type": .string("string"),
                        "description": .string("For commit: commit message."),
                    ]),
                    "branch": .object([
                        "type": .string("string"),
                        "description": .string("For checkout: target branch name."),
                    ]),
                    "create": .object([
                        "type": .string("boolean"),
                        "description": .string("For checkout: create a new branch (-b)."),
                    ]),
                    "all": .object([
                        "type": .string("boolean"),
                        "description": .string("For stage/unstage: all changes; for branch: include remote branches."),
                    ]),
                ]),
                "required": .array([.string("action")]),
            ])
        )
    }

    // MARK: - Action Classification & Approval Planning

    static func normalizedAction(in args: ToolJSONValue) -> String {
        let raw = stringArg("action", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if raw == "add" { return "stage" }
        if raw == "switch" { return "checkout" }
        return raw
    }

    static func isMutatingAction(in args: ToolJSONValue) -> Bool {
        mutatingActions.contains(normalizedAction(in: args))
    }

    /// Builds a `ToolAction` for mutating `workspace_git` calls so `ToolPermissions` asks explicit approval.
    /// Returns `nil` for read-only actions. Throws on invalid arguments or read-only workspace.
    static func approvalAction(for call: ParsedToolCall, in workspace: WorkspaceScope) throws -> ToolAction? {
        let action = normalizedAction(in: call.arguments)
        guard !action.isEmpty else {
            throw RunError("Missing required 'action' argument for workspace_git.")
        }
        guard readOnlyActions.contains(action) || mutatingActions.contains(action) else {
            throw RunError("Unsupported git action '\(action)'. Allowed: status, diff, log, show, blame, branch, stage, unstage, commit, checkout, discard.")
        }
        guard isGitRepository(at: workspace.rootURL) else {
            throw RunError("'\(workspace.displayName)' is not a Git repository.")
        }
        guard mutatingActions.contains(action) else { return nil }
        guard workspace.writable else {
            throw RunError("Folder '\(workspace.displayName)' is read-only. Git write actions require write access.")
        }

        switch action {
        case "stage":
            let all = boolArg("all", in: call.arguments) ?? false
            let paths = try validatedGitPaths(in: call.arguments, workspace: workspace)
            guard all || !paths.isEmpty else {
                throw RunError("Specify 'paths' (e.g. [\"README.md\"]) or 'all: true' to stage files.")
            }
            let summary = all
                ? "Stage all modified and untracked files in \(workspace.displayName)"
                : "Stage \(paths.joined(separator: ", "))"
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: summary,
                scope: "git:stage",
                preview: all ? "git add -A (excluding secrets and ignored files)" : "git add -- \(paths.joined(separator: " "))"
            )

        case "unstage":
            let all = boolArg("all", in: call.arguments) ?? false
            let paths = try validatedGitPaths(in: call.arguments, workspace: workspace)
            guard all || !paths.isEmpty else {
                throw RunError("Specify 'paths' or 'all: true' to unstage files.")
            }
            let summary = all
                ? "Unstage all staged files in \(workspace.displayName)"
                : "Unstage \(paths.joined(separator: ", "))"
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: summary,
                scope: "git:unstage",
                preview: all ? "git reset HEAD" : "git reset HEAD -- \(paths.joined(separator: " "))"
            )

        case "commit":
            guard let msg = stringArg("message", in: call.arguments)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !msg.isEmpty else {
                throw RunError("Missing required 'message' argument for git commit.")
            }
            let paths = try validatedGitPaths(in: call.arguments, workspace: workspace)
            let statRes = runGit(["diff", "--cached", "--stat"], in: workspace.rootURL, timeoutSeconds: 5.0)
            let statText = statRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            let firstLine = msg.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? msg
            var previewLines: [String] = ["Message: \(firstLine)"]
            if !paths.isEmpty {
                previewLines.append("Stage + commit: \(paths.joined(separator: ", "))")
            }
            if !statText.isEmpty {
                previewLines.append(statText)
            }
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: "Git commit: \"\(firstLine.prefix(64))\"",
                scope: "git:commit",
                preview: previewLines.joined(separator: "\n"),
                forcePrompt: true
            )

        case "checkout":
            guard let branch = stringArg("branch", in: call.arguments)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !branch.isEmpty else {
                throw RunError("Missing required 'branch' argument for git checkout.")
            }
            try validateSafeRef(branch, label: "branch")
            let create = boolArg("create", in: call.arguments) ?? false
            let summary = create
                ? "Create and switch to git branch '\(branch)'"
                : "Switch to git branch '\(branch)'"
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: summary,
                scope: "git:checkout",
                preview: create ? "git checkout -b \(branch)" : "git checkout \(branch)",
                forcePrompt: true
            )

        case "discard":
            let paths = try validatedGitPaths(in: call.arguments, workspace: workspace)
            guard !paths.isEmpty else {
                throw RunError("Specify explicit 'paths' to discard unstaged changes (bulk discard is disabled for safety).")
            }
            let statRes = runGit(["diff", "--stat", "--"] + paths, in: workspace.rootURL, timeoutSeconds: 5.0)
            let statText = statRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: "Discard unstaged changes in \(paths.joined(separator: ", "))",
                scope: "git:discard",
                preview: statText.isEmpty ? "git checkout -- \(paths.joined(separator: " "))" : statText,
                forcePrompt: true
            )

        case "stash":
            let sub = (stringArg("stash_action", in: call.arguments)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "push"
            guard sub == "push" || sub == "pop" else {
                throw RunError("Unsupported stash_action '\(sub)'. Use 'push' or 'pop'.")
            }
            let msg = stringArg("message", in: call.arguments)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = sub == "pop"
                ? "Pop latest git stash in \(workspace.displayName)"
                : "Stash working changes in \(workspace.displayName)" + (msg.map { " (\($0.prefix(48)))" } ?? "")
            return ToolAction(
                kind: .write,
                tool: toolName,
                summary: summary,
                scope: "git:stash",
                preview: sub == "pop" ? "git stash pop" : "git stash push",
                forcePrompt: true
            )

        default:
            return nil
        }
    }

    // MARK: - Execution

    static func execute(call: ParsedToolCall, in workspace: WorkspaceScope) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        let ms = { (Date().timeIntervalSinceReferenceDate - start) * 1000.0 }

        do {
            let action = normalizedAction(in: call.arguments)
            guard !action.isEmpty else {
                throw RunError("Missing required 'action' argument for workspace_git.")
            }
            guard isGitRepository(at: workspace.rootURL) else {
                throw RunError("'\(workspace.displayName)' is not a Git repository.")
            }
            guard readOnlyActions.contains(action) || mutatingActions.contains(action) else {
                throw RunError("Unsupported git action '\(action)'.")
            }
            if mutatingActions.contains(action), !workspace.writable {
                throw RunError("Folder '\(workspace.displayName)' is read-only.")
            }

            switch action {
            case "status":
                return try runStatus(in: workspace, elapsedMs: ms)
            case "diff":
                return try runDiff(args: call.arguments, in: workspace, elapsedMs: ms)
            case "log":
                return try runLog(args: call.arguments, in: workspace, elapsedMs: ms)
            case "show":
                return try runShow(args: call.arguments, in: workspace, elapsedMs: ms)
            case "blame":
                return try runBlame(args: call.arguments, in: workspace, elapsedMs: ms)
            case "branch":
                return try runBranch(args: call.arguments, in: workspace, elapsedMs: ms)
            case "stash_list":
                return try runStashList(in: workspace, elapsedMs: ms)
            case "stage":
                return try runStage(args: call.arguments, in: workspace, elapsedMs: ms)
            case "unstage":
                return try runUnstage(args: call.arguments, in: workspace, elapsedMs: ms)
            case "commit":
                return try runCommit(args: call.arguments, in: workspace, elapsedMs: ms)
            case "checkout":
                return try runCheckout(args: call.arguments, in: workspace, elapsedMs: ms)
            case "discard":
                return try runDiscard(args: call.arguments, in: workspace, elapsedMs: ms)
            case "stash":
                return try runStash(args: call.arguments, in: workspace, elapsedMs: ms)
            default:
                throw RunError("Unsupported git action '\(action)'.")
            }
        } catch {
            let msg = "\(error)"
            struct ErrPayload: Encodable { let error: String }
            return ToolExecutionResult(
                toolName: toolName,
                specialistID: toolName,
                summary: msg,
                jsonPayload: encodeJSON(ErrPayload(error: msg)),
                elapsedMs: ms(),
                isError: true
            )
        }
    }

    // MARK: - Read-Only Handlers

    private static func runStatus(in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let res = runGit(["status", "--porcelain=v2", "--branch"], in: workspace.rootURL)
        try ensureSucceeded(res, context: "git status")

        var branch = "(unknown)"
        var upstream: String? = nil
        var ahead = 0
        var behind = 0
        var staged: [String] = []
        var unstaged: [String] = []
        var untracked: [String] = []

        for line in res.stdoutText.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let s = String(line)
            if s.hasPrefix("# branch.head ") {
                branch = String(s.dropFirst("# branch.head ".count))
            } else if s.hasPrefix("# branch.upstream ") {
                upstream = String(s.dropFirst("# branch.upstream ".count))
            } else if s.hasPrefix("# branch.ab ") {
                let parts = s.dropFirst("# branch.ab ".count).split(separator: " ")
                if parts.count >= 2 {
                    ahead = Int(parts[0].dropFirst()) ?? 0
                    behind = Int(parts[1].dropFirst()) ?? 0
                }
            } else if s.hasPrefix("? ") {
                let p = String(s.dropFirst(2))
                if !isHiddenOrSecretRelative(p) { untracked.append(p) }
            } else if s.hasPrefix("1 ") || s.hasPrefix("2 ") || s.hasPrefix("u ") {
                let cols = s.split(separator: " ", maxSplits: s.hasPrefix("2 ") ? 9 : 8)
                guard cols.count >= 9 else { continue }
                let xy = Array(cols[1])
                let rawPath = String(cols.last ?? "")
                let path = rawPath.split(separator: "\t").first.map(String.init) ?? rawPath
                if isHiddenOrSecretRelative(path) { continue }
                if xy.count == 2 {
                    if xy[0] != "." { staged.append("\(xy[0]) \(path)") }
                    if xy[1] != "." { unstaged.append("\(xy[1]) \(path)") }
                }
            }
        }

        let clean = staged.isEmpty && unstaged.isEmpty && untracked.isEmpty
        struct StatusPayload: Encodable {
            let action: String
            let branch: String
            let upstream: String?
            let ahead: Int
            let behind: Int
            let clean: Bool
            let staged: [String]
            let unstaged: [String]
            let untracked: [String]
        }
        let payload = encodeJSON(StatusPayload(
            action: "status",
            branch: branch,
            upstream: upstream,
            ahead: ahead,
            behind: behind,
            clean: clean,
            staged: Array(staged.prefix(200)),
            unstaged: Array(unstaged.prefix(200)),
            untracked: Array(untracked.prefix(200))
        ))
        let summary = clean
            ? "git status: \(branch) (clean)"
            : "git status: \(branch) (\(staged.count) staged, \(unstaged.count) modified, \(untracked.count) untracked)"
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: summary,
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runDiff(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let staged = boolArg("staged", in: args) ?? false
        let statOnly = boolArg("stat", in: args) ?? false
        let fnContext = boolArg("function_context", in: args) ?? false
        let ref = stringArg("ref", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathArg = stringArg("path", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var gitArgs = ["diff", "--no-color"]
        if staged { gitArgs.append("--cached") }
        if statOnly { gitArgs.append("--stat") }
        if fnContext && !statOnly { gitArgs.append("-W") }
        if let ref, !ref.isEmpty {
            try validateSafeRef(ref, label: "ref")
            gitArgs.append(ref)
        }
        if let pathArg, !pathArg.isEmpty {
            let safeRel = try resolveRelativeGitPath(pathArg, workspace: workspace)
            gitArgs.append("--")
            gitArgs.append(safeRel)
        }

        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git diff")
        let truncated = truncateOutput(res.stdoutText)

        struct DiffPayload: Encodable {
            let action: String
            let staged: Bool
            let ref: String?
            let path: String?
            let truncated: Bool
            let totalLines: Int
            let output: String
        }
        let payload = encodeJSON(DiffPayload(
            action: "diff",
            staged: staged,
            ref: (ref?.isEmpty == false) ? ref : nil,
            path: (pathArg?.isEmpty == false) ? pathArg : nil,
            truncated: truncated.truncated,
            totalLines: truncated.totalLines,
            output: truncated.text
        ))
        let label = staged ? "staged diff" : (ref.map { "diff \($0)" } ?? "diff")
        let summary = truncated.text.isEmpty
            ? "git \(label): no changes"
            : "git \(label) (\(truncated.totalLines) lines\(truncated.truncated ? ", truncated" : ""))"
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: summary,
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runLog(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let limit = max(1, min(50, intArg("limit", in: args) ?? 15))
        let stat = boolArg("stat", in: args) ?? false
        let ref = stringArg("ref", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pathArg = stringArg("path", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let grepQuery = stringArg("grep", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let pickaxe = stringArg("search", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var gitArgs = ["log", "--no-color", "-n", "\(limit)", "--format=%h %ad %an: %s", "--date=short"]
        if stat { gitArgs.append("--stat") }
        if let grepQuery, !grepQuery.isEmpty {
            gitArgs.append("--regexp-ignore-case")
            gitArgs.append("--fixed-strings")
            gitArgs.append("--grep=\(grepQuery)")
        }
        if let pickaxe, !pickaxe.isEmpty {
            gitArgs.append("-S")
            gitArgs.append(pickaxe)
        }
        if let ref, !ref.isEmpty {
            try validateSafeRef(ref, label: "ref")
            gitArgs.append(ref)
        }
        if let pathArg, !pathArg.isEmpty {
            let safeRel = try resolveRelativeGitPath(pathArg, workspace: workspace)
            gitArgs.append("--")
            gitArgs.append(safeRel)
        }

        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git log")
        let truncated = truncateOutput(res.stdoutText)

        struct LogPayload: Encodable {
            let action: String
            let limit: Int
            let truncated: Bool
            let output: String
        }
        let payload = encodeJSON(LogPayload(action: "log", limit: limit, truncated: truncated.truncated, output: truncated.text))
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: "git log (up to \(limit) commits)",
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runShow(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let ref = (stringArg("ref", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "HEAD"
        try validateSafeRef(ref, label: "ref")
        let statOnly = boolArg("stat", in: args) ?? false
        let pathArg = stringArg("path", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var gitArgs = ["show", "--no-color"]
        if statOnly { gitArgs.append("--stat") }
        gitArgs.append(ref)
        if let pathArg, !pathArg.isEmpty {
            let safeRel = try resolveRelativeGitPath(pathArg, workspace: workspace)
            gitArgs.append("--")
            gitArgs.append(safeRel)
        }

        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git show")
        let truncated = truncateOutput(res.stdoutText)

        struct ShowPayload: Encodable {
            let action: String
            let ref: String
            let truncated: Bool
            let totalLines: Int
            let output: String
        }
        let payload = encodeJSON(ShowPayload(action: "show", ref: ref, truncated: truncated.truncated, totalLines: truncated.totalLines, output: truncated.text))
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: "git show \(ref) (\(truncated.totalLines) lines\(truncated.truncated ? ", truncated" : ""))",
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runBlame(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        guard let rawPath = stringArg("path", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawPath.isEmpty else {
            throw RunError("Missing required 'path' argument for git blame.")
        }
        let resolved = try workspace.resolve(rawPath)
        let rel = workspace.relativePath(for: resolved)

        var gitArgs = ["blame", "--date=short"]
        if let s = intArg("start_line", in: args) {
            let startLine = max(1, s)
            let endLine = max(startLine, intArg("end_line", in: args) ?? (startLine + 120))
            gitArgs.append("-L")
            gitArgs.append("\(startLine),\(endLine)")
        }
        gitArgs.append("--")
        gitArgs.append(rel)

        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git blame")
        let truncated = truncateOutput(res.stdoutText)

        struct BlamePayload: Encodable {
            let action: String
            let path: String
            let truncated: Bool
            let output: String
        }
        let payload = encodeJSON(BlamePayload(action: "blame", path: rel, truncated: truncated.truncated, output: truncated.text))
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: "git blame \(rel)",
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runBranch(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let includeAll = boolArg("all", in: args) ?? false
        var gitArgs = ["branch", "--no-color", "-vv"]
        if includeAll { gitArgs.append("-a") }
        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git branch")
        let truncated = truncateOutput(res.stdoutText)

        struct BranchPayload: Encodable {
            let action: String
            let current: String?
            let output: String
        }
        let payload = encodeJSON(BranchPayload(
            action: "branch",
            current: currentBranch(in: workspace),
            output: truncated.text
        ))
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: "git branch (\(currentBranch(in: workspace) ?? "detached"))",
            jsonPayload: payload,
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runStashList(in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let res = runGit(["stash", "list"], in: workspace.rootURL)
        try ensureSucceeded(res, context: "git stash list")
        let truncated = truncateOutput(res.stdoutText)
        struct StashListPayload: Encodable {
            let action: String
            let output: String
        }
        let output = truncated.text
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: output.isEmpty ? "git stash list: empty" : "git stash list (\(truncated.totalLines) entries)",
            jsonPayload: encodeJSON(StashListPayload(action: "stash_list", output: output)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    // MARK: - Mutating Handlers (Approval Already Verified)

    private static func runStage(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let all = boolArg("all", in: args) ?? false
        let paths = try validatedGitPaths(in: args, workspace: workspace)
        guard all || !paths.isEmpty else {
            throw RunError("Specify 'paths' or 'all: true' to stage files.")
        }

        if all {
            // Stage tracked modifications and safe untracked files without ever staging secrets/hidden files.
            let st = runGit(["status", "--porcelain=v1", "-uall"], in: workspace.rootURL)
            try ensureSucceeded(st, context: "git status")
            var safePaths: [String] = []
            for line in st.stdoutText.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                guard line.count > 3 else { continue }
                let raw = String(line.dropFirst(3))
                let path = raw.components(separatedBy: " -> ").last ?? raw
                if !isHiddenOrSecretRelative(path) {
                    safePaths.append(path)
                }
            }
            if !safePaths.isEmpty {
                let res = runGit(["add", "--"] + safePaths, in: workspace.rootURL)
                try ensureSucceeded(res, context: "git add")
            }
            struct StagePayload: Encodable { let action: String; let stagedCount: Int; let paths: [String] }
            return ToolExecutionResult(
                toolName: toolName,
                specialistID: toolName,
                summary: "staged \(safePaths.count) \(safePaths.count == 1 ? "file" : "files")",
                jsonPayload: encodeJSON(StagePayload(action: "stage", stagedCount: safePaths.count, paths: Array(safePaths.prefix(100)))),
                elapsedMs: elapsedMs(),
                isError: false
            )
        } else {
            let res = runGit(["add", "--"] + paths, in: workspace.rootURL)
            try ensureSucceeded(res, context: "git add")
            struct StagePayload: Encodable { let action: String; let stagedCount: Int; let paths: [String] }
            return ToolExecutionResult(
                toolName: toolName,
                specialistID: toolName,
                summary: "staged \(paths.joined(separator: ", "))",
                jsonPayload: encodeJSON(StagePayload(action: "stage", stagedCount: paths.count, paths: paths)),
                elapsedMs: elapsedMs(),
                isError: false
            )
        }
    }

    private static func runUnstage(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let all = boolArg("all", in: args) ?? false
        let paths = try validatedGitPaths(in: args, workspace: workspace)
        guard all || !paths.isEmpty else {
            throw RunError("Specify 'paths' or 'all: true' to unstage files.")
        }
        let gitArgs = all ? ["reset", "HEAD"] : (["reset", "HEAD", "--"] + paths)
        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git reset HEAD")
        struct UnstagePayload: Encodable { let action: String; let paths: [String]; let all: Bool }
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: all ? "unstaged all files" : "unstaged \(paths.joined(separator: ", "))",
            jsonPayload: encodeJSON(UnstagePayload(action: "unstage", paths: paths, all: all)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runCommit(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        guard let msg = stringArg("message", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !msg.isEmpty else {
            throw RunError("Missing required 'message' argument for git commit.")
        }
        let paths = try validatedGitPaths(in: args, workspace: workspace)
        if !paths.isEmpty {
            let addRes = runGit(["add", "--"] + paths, in: workspace.rootURL)
            try ensureSucceeded(addRes, context: "git add")
        }
        let res = runGit(["commit", "-m", msg], in: workspace.rootURL)
        try ensureSucceeded(res, context: "git commit")
        let shaRes = runGit(["rev-parse", "--short", "HEAD"], in: workspace.rootURL)
        let sha = shaRes.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)

        struct CommitPayload: Encodable {
            let action: String
            let commit: String
            let output: String
        }
        let output = res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: sha.isEmpty ? "committed changes" : "committed \(sha)",
            jsonPayload: encodeJSON(CommitPayload(action: "commit", commit: sha, output: output)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runCheckout(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        guard let branch = stringArg("branch", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !branch.isEmpty else {
            throw RunError("Missing required 'branch' argument for git checkout.")
        }
        try validateSafeRef(branch, label: "branch")
        let create = boolArg("create", in: args) ?? false
        let gitArgs = create ? ["checkout", "-b", branch] : ["checkout", branch]
        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git checkout")

        struct CheckoutPayload: Encodable {
            let action: String
            let branch: String
            let created: Bool
        }
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: create ? "created and switched to \(branch)" : "switched to \(branch)",
            jsonPayload: encodeJSON(CheckoutPayload(action: "checkout", branch: branch, created: create)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runDiscard(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let paths = try validatedGitPaths(in: args, workspace: workspace)
        guard !paths.isEmpty else {
            throw RunError("Specify explicit 'paths' to discard unstaged changes.")
        }
        let res = runGit(["checkout", "--"] + paths, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git checkout --")
        struct DiscardPayload: Encodable { let action: String; let paths: [String] }
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: "discarded changes in \(paths.joined(separator: ", "))",
            jsonPayload: encodeJSON(DiscardPayload(action: "discard", paths: paths)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    private static func runStash(args: ToolJSONValue, in workspace: WorkspaceScope, elapsedMs: () -> Double) throws -> ToolExecutionResult {
        let sub = (stringArg("stash_action", in: args)?.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "push"
        guard sub == "push" || sub == "pop" else {
            throw RunError("Unsupported stash_action '\(sub)'. Use 'push' or 'pop'.")
        }
        var gitArgs = ["stash", sub]
        if sub == "push",
           let msg = stringArg("message", in: args)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !msg.isEmpty {
            gitArgs.append("-m")
            gitArgs.append(msg)
        }
        let res = runGit(gitArgs, in: workspace.rootURL)
        try ensureSucceeded(res, context: "git stash \(sub)")
        let output = res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        struct StashPayload: Encodable { let action: String; let stashAction: String; let output: String }
        return ToolExecutionResult(
            toolName: toolName,
            specialistID: toolName,
            summary: sub == "pop" ? "popped git stash" : "stashed working changes",
            jsonPayload: encodeJSON(StashPayload(action: "stash", stashAction: sub, output: output)),
            elapsedMs: elapsedMs(),
            isError: false
        )
    }

    // MARK: - Validation & Truncation Helpers

    private static func ensureSucceeded(_ res: CommandOutput, context: String) throws {
        if res.timedOut {
            throw RunError("\(context) timed out after \(Int(defaultTimeoutSeconds))s.")
        }
        guard res.exitCode == 0 else {
            let detail = res.stderrText.isEmpty ? res.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines) : res.stderrText
            throw RunError(detail.isEmpty ? "\(context) failed (exit \(res.exitCode))." : detail)
        }
    }

    private static func validateSafeRef(_ ref: String, label: String) throws {
        guard !ref.hasPrefix("-") else {
            throw RunError("Invalid \(label) '\(ref)': refs cannot start with '-'.")
        }
        guard !ref.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 }) else {
            throw RunError("Invalid \(label).")
        }
    }

    private static func isHiddenOrSecretRelative(_ relPath: String) -> Bool {
        let parts = relPath.split(whereSeparator: { $0 == "/" || $0 == "\\" })
        for part in parts {
            let s = String(part)
            if s == ".." || s.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(s) {
                return true
            }
        }
        return false
    }

    private static func resolveRelativeGitPath(_ rawPath: String, workspace: WorkspaceScope) throws -> String {
        // First try resolving an existing path; if deleted on disk, validate write-path containment.
        if let existing = try? workspace.resolve(rawPath) {
            return workspace.relativePath(for: existing)
        }
        let target = try workspace.resolveForWrite(rawPath)
        return workspace.relativePath(for: target)
    }

    private static func validatedGitPaths(in args: ToolJSONValue, workspace: WorkspaceScope) throws -> [String] {
        var rawList: [String] = []
        if case .object(let dict) = args {
            if case .array(let arr)? = dict["paths"] {
                for item in arr {
                    if case .string(let s) = item {
                        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !t.isEmpty { rawList.append(t) }
                    }
                }
            }
            if rawList.isEmpty, case .string(let single)? = dict["path"] {
                let t = single.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { rawList.append(t) }
            }
        }
        var out: [String] = []
        for raw in rawList {
            let rel = try resolveRelativeGitPath(raw, workspace: workspace)
            guard rel != "." else {
                throw RunError("Specify individual file or folder paths rather than '.'.")
            }
            out.append(rel)
        }
        return out
    }

    /// Pi-style head truncation: caps at `maxOutputLines` or `maxOutputBytes`, never cutting mid-line.
    static func truncateOutput(_ text: String, maxLines: Int = maxOutputLines, maxBytes: Int = maxOutputBytes) -> (text: String, totalLines: Int, truncated: Bool) {
        let lines = WorkspaceDiff.splitLines(text)
        let totalLines = lines.count
        if totalLines <= maxLines && text.utf8.count <= maxBytes {
            return (text.trimmingCharacters(in: .newlines), totalLines, false)
        }
        var kept: [String] = []
        var bytes = 0
        for (idx, line) in lines.enumerated() {
            if idx >= maxLines { break }
            let add = line.utf8.count + (kept.isEmpty ? 0 : 1)
            if bytes + add > maxBytes { break }
            kept.append(line)
            bytes += add
        }
        let body = kept.joined(separator: "\n")
        let note = "\n\n[Showing first \(kept.count) of \(totalLines) lines (50 KB limit). Narrow with path or stat: true.]"
        return (body + note, totalLines, true)
    }

    private static func stringArg(_ key: String, in args: ToolJSONValue) -> String? {
        guard case .object(let dict) = args, case .string(let s) = dict[key] else { return nil }
        return s
    }

    private static func intArg(_ key: String, in args: ToolJSONValue) -> Int? {
        guard case .object(let dict) = args, let val = dict[key] else { return nil }
        return val.intValue
    }

    private static func boolArg(_ key: String, in args: ToolJSONValue) -> Bool? {
        guard case .object(let dict) = args, case .bool(let b) = dict[key] else { return nil }
        return b
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(value), let s = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return s
    }
}
