import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
import CGlibcCompat
#endif

/// Sandboxed build, test, and lint command runner (`workspace_run`) scoped to the connected
/// working folder. Closes the edit -> verify -> fix loop for local coding models while staying
/// strictly approval-gated and safe for non-technical users.
///
/// Security & process-hygiene invariants:
/// - Only available when the working folder is mounted writable.
/// - Never auto-approved by `autoEdit`; requires explicit one-time confirmation or an explicit
///   `run:<prefix>` rule in the project/session allowlist.
/// - Direct exec without a shell (`/bin/sh -c`) for every allowlist-eligible (`forcePrompt == false`)
///   command: strict argv tokenization rejects all shell metacharacters (`&`, `;`, `|`, `$`, `` ` ``,
///   `<`, `>`, `(`, `)`, `{`, `}`, `\`, `*`, `?`, `[`, `]`, `~`, `#`, `%`, `!`, `^`, quotes, NUL,
///   newlines, and leading `VAR=val` assignments), resolves binaries strictly from `PATH` (never
///   relative/absolute paths like `./swift`), and spawns directly via `posix_spawn` with
///   `POSIX_SPAWN_SETPGROUP` so timeout/cancellation cleanly terminates the entire process tree.
/// - Any command requiring shell syntax, path binaries, or dangerous/network/indirection tools
///   sets `forcePrompt = true` and can NEVER be added to an allowlist or auto-approved.
enum WorkspaceRunner {
    static let toolName = "workspace_run"
    static let defaultTimeoutSeconds = 45
    static let maxTimeoutSeconds = 600
    static let maxCapturedBytes = 256 * 1024
    static let maxCondensedChars = 14_000
    /// Room for output that fits the window, just under what a tool result may take in total.
    static let maxWholeChars = 22_000

    struct PlannedCommand: Equatable, Sendable {
        let command: String
        /// Optional relative working subdirectory (validated inside workspace jail).
        let workdir: String?
        /// Strictly parsed direct-exec argv when `useShell == false`.
        let directArgv: [String]?
        let useShell: Bool
        let purpose: String?
        let timeoutSeconds: Int
        /// Short display/suggestion prefix (for example `run:swift test` or `run:pytest`).
        let scopePrefix: String
        /// Full tokenized command used for strict allowlist matching (`run:swift test --filter Foo`).
        let matchTokens: [String]
        let forcePrompt: Bool
        /// True when the user can grant session-only approval (`Allow "<cmd>" this chat`)
        /// even if `forcePrompt` blocks persistent disk allowlists. Always `false` for
        /// hard-destructive or privileged commands (`rm`, `sudo`, `git push`, `| sh`, etc.).
        let allowSessionGrant: Bool
        let isReadOnlySafe: Bool
        let warningLines: [String]
        let workspaceName: String

        var action: ToolAction? {
            if isReadOnlySafe && !forcePrompt {
                return nil
            }
            let location = workdir.map { "\(workspaceName)/\($0)" } ?? workspaceName
            let normalizedCmd = command
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
            let isMultiline = normalizedCmd.contains("\n")
            let headlineCmd: String = {
                if isMultiline, let firstLine = normalizedCmd.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first {
                    return String(firstLine).trimmingCharacters(in: .whitespaces)
                }
                return normalizedCmd
            }()
            let title: String = {
                if let purpose, !purpose.isEmpty {
                    return "Run \(purpose): `\(headlineCmd)` in \(location)"
                }
                return "Run `\(headlineCmd)` in \(location)"
            }()
            let previewText: String = {
                if isMultiline {
                    return "\(normalizedCmd)\n\nFolder: \(location)\nTimeout: \(timeoutSeconds)s"
                }
                return "Folder: \(location)\nTimeout: \(timeoutSeconds)s"
            }()
            return ToolAction(
                kind: .command,
                tool: WorkspaceRunner.toolName,
                summary: title,
                scope: scopePrefix,
                matchTarget: matchTokens.isEmpty ? nil : "run:\(matchTokens.joined(separator: " "))",
                preview: previewText,
                forcePrompt: forcePrompt,
                allowSessionGrant: allowSessionGrant,
                warningLines: warningLines
            )
        }
    }

    /// Tool definition exposed when a writable workspace is connected.
    static func definition(
        for workspace: WorkspaceScope,
        defaultTimeoutSeconds: Int = WorkspaceRunner.defaultTimeoutSeconds
    ) -> ServeToolDefinition {
        let effectiveDefault = max(1, min(maxTimeoutSeconds, defaultTimeoutSeconds))
        return ServeToolDefinition(
            name: toolName,
            description: "Run a bash command in '\(workspace.displayName)' (inspect files, search with rg/grep, run python/node scripts, tests, linters, git diff)." + WindowsShell.note,
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "command": .object(["type": .string("string"), "description": .string("Command to run (e.g. 'swift test', 'pytest', 'rg pattern src/').")]),
                    "workdir": .object(["type": .string("string"), "description": .string("Optional relative subfolder inside the workspace.")]),
                    "purpose": .object(["type": .string("string"), "description": .string("Short reason shown on approval prompt.")]),
                    "timeout_seconds": .object(["type": .string("integer"), "description": .string("Timeout 1-\(maxTimeoutSeconds)s (default \(effectiveDefault)).")]),
                ]),
                "required": .array([.string("command")]),
            ])
        )
    }

    // MARK: - Strict Safety Classification & Planning

    /// Characters that trigger shell execution and therefore require explicit one-time confirmation
    /// (`forcePrompt = true`) and are forbidden from allowlist rules.
    private static let shellMetaScalars: Set<Unicode.Scalar> = Set(
        [
            ";", "|", "&", "`", "$", ">", "<", "(", ")", "{", "}", "\\",
            "'", "\"", "*", "?", "[", "]", "~", "#", "%", "!", "^",
            "\n", "\r", "\0", "\u{0085}", "\u{2028}", "\u{2029}",
        ].compactMap { $0.unicodeScalars.first }
    )

    /// Executables that can never be placed into a standing `run:` allowlist rule.
    static let forbiddenAllowlistBinaries: Set<String> = [
        "sudo", "su", "doas", "rm", "rmdir", "dd", "mkfs", "fdisk", "diskutil",
        "chmod", "chown", "chgrp", "kill", "killall", "pkill", "shutdown", "reboot", "halt",
        "curl", "wget", "nc", "ncat", "socat", "ssh", "scp", "sftp", "rsync", "ftp", "telnet", "openssl",
        "bash", "sh", "zsh", "fish", "csh", "dash", "ksh", "eval", "exec", "env", "xargs",
        "command", "builtin", "nohup", "nice", "timeout", "time", "watch", "script", "tmux", "screen",
        "find", "awk", "gawk", "sed", "perl", "php", "lua", "tar", "zip", "unzip", "tee",
        "cp", "mv", "ln", "install", "security", "docker", "podman", "kubectl", "gh",
        "npx", "pip", "pip3", "uv", "osascript", "open", "launchctl", "crontab", "systemctl",
        "cmd", "cmd.exe", "powershell", "pwsh", "wscript", "cscript",
    ]

    /// Subcommand runners where bare binary allowlisting is forbidden (`run:git`, `run:python3`, `run:swift` are rejected).
    static let subcommandRunners: Set<String> = [
        "swift", "cargo", "npm", "pnpm", "yarn", "bun", "go", "dotnet", "gradle",
        "mvn", "poetry", "python", "python3", "node", "deno", "ruby", "bundle", "mix",
        "flutter", "dart", "zig", "git", "make", "cmake", "xcodebuild",
    ]

    /// Safe subcommands per runner that are eligible for standing `run:` allowlisting.
    /// Runners in `subcommandRunners` without an entry here always require one-time confirmation.
    private static let safeRunnerSubcommands: [String: Set<String>] = [
        "swift": ["test", "build", "package"],
        "cargo": ["test", "check", "build", "clippy", "fmt", "doc"],
        "npm": ["test", "run", "ci"],
        "pnpm": ["test", "run"],
        "yarn": ["test", "run"],
        "bun": ["test", "run"],
        "go": ["test", "vet", "build", "fmt"],
        "dotnet": ["test", "build"],
        "git": ["status", "diff", "log", "show", "branch", "blame", "rev-parse"],
        "flutter": ["test", "analyze"],
        "dart": ["test", "analyze", "format"],
        "zig": ["test", "build", "fmt"],
        "mix": ["test", "compile", "format"],
        "gradle": ["test", "check", "build"],
        "mvn": ["test", "compile", "verify"],
        "xcodebuild": ["test", "build"],
    ]

    /// Normalizes Windows extensions (`.exe`, `.cmd`, `.bat`, `.com`) and versioned script binaries
    /// (`python3.12` -> `python3`, `ruby3.2` -> `ruby`, `perl5` -> `perl`) for safety checks.
    static func normalizeBinaryName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for ext in [".exe", ".cmd", ".bat", ".com"] where name.hasSuffix(ext) {
            name = String(name.dropLast(ext.count))
            break
        }
        if name == "python3" { return "python3" }
        for prefix in ["python3", "python", "ruby", "perl", "php", "node"] where name.hasPrefix(prefix) && name.count > prefix.count {
            let tail = name.dropFirst(prefix.count)
            if tail.allSatisfy({ $0.isNumber || $0 == "." }) {
                return prefix
            }
        }
        return name
    }

    /// Subcommands that always force one-time confirmation even on known runners.
    private static let dangerousGitSubcommands: Set<String> = [
        "push", "reset", "clean", "checkout", "rebase", "filter-branch", "rm",
        "fetch", "pull", "clone", "commit", "restore", "am", "apply", "cherry-pick",
        "merge", "revert", "gc", "prune", "config", "remote", "submodule",
    ]

    static func containsShellMetacharacters(_ command: String) -> Bool {
        for scalar in command.unicodeScalars {
            if shellMetaScalars.contains(scalar) || (scalar.value < 0x20 && scalar != "\t") {
                return true
            }
        }
        return false
    }

    static func tokenizeWhitespace(_ raw: String) -> [String] {
        raw.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// Parses a strictly shell-free command into argv tokens. Returns `nil` if any shell syntax,
    /// control character, path-qualified binary, or leading `VAR=val` assignment is present.
    static func parseStrictDirectArgv(_ command: String) -> [String]? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsShellMetacharacters(trimmed) else { return nil }
        let tokens = tokenizeWhitespace(trimmed)
        guard let first = tokens.first, !first.isEmpty else { return nil }
        // Reject leading `FOO=bar` env assignments and relative/absolute path binaries (`./swift`, `/tmp/x`).
        if first.contains("=") || first.contains("/") || first.contains("\\") {
            return nil
        }
        return tokens
    }

    private static func hasInlineScriptFlag(binary: String, tokens: [String]) -> Bool {
        let scriptBins: Set<String> = ["python", "python3", "node", "ruby", "deno", "bun", "perl", "php"]
        guard scriptBins.contains(binary) else { return false }
        let longFlags: Set<String> = ["--eval", "--print", "--exec", "--command"]
        for tok in tokens.dropFirst() {
            let lower = tok.lowercased()
            if longFlags.contains(lower) || lower.hasPrefix("--eval=") || lower.hasPrefix("--print=") {
                return true
            }
            if binary == "deno" && lower == "eval" { return true }
            if lower.hasPrefix("-") && !lower.hasPrefix("--") && lower.count >= 2 {
                let chars = lower.dropFirst()
                // Catch `-c`, `-e`, `-p`, `-ic`, `-c"..."`, `-e"..."`
                if chars.contains("c") || chars.contains("e") || chars.contains("p") {
                    return true
                }
            }
        }
        return false
    }

    private static func hasDangerousGitFlags(_ tokens: [String]) -> Bool {
        guard let first = tokens.first, normalizeBinaryName(first) == "git" else { return false }
        for (idx, tok) in tokens.enumerated() where idx > 0 {
            let lower = tok.lowercased()
            if tok == "-C" || lower.hasPrefix("-c")
                || lower.hasPrefix("--git-dir") || lower.hasPrefix("--work-tree")
                || lower.hasPrefix("--exec-path") || lower == "--force" || lower == "-f"
                || lower == "-D" || lower == "--delete"
                || lower == "--output" || lower.hasPrefix("--output=")
                || lower == "--ext-diff" {
                return true
            }
            if idx == 1 && dangerousGitSubcommands.contains(lower) {
                return true
            }
            if idx >= 2 && tokens[1].lowercased() == "stash" && (lower == "drop" || lower == "clear") {
                return true
            }
        }
        return false
    }

    private static func hasDangerousRunnerFlags(binary: String, tokens: [String]) -> Bool {
        for tok in tokens.dropFirst() {
            let lower = tok.lowercased()
            if binary == "go" && (lower == "-exec" || lower.hasPrefix("-exec=") || lower == "--exec" || lower.hasPrefix("--exec=")) {
                return true
            }
            if (binary == "npm" || binary == "pnpm" || binary == "yarn" || binary == "bun")
                && (lower == "--script-shell" || lower.hasPrefix("--script-shell=")) {
                return true
            }
            if binary == "sort" && (lower == "-o" || lower.hasPrefix("-o") || lower.hasPrefix("--output")) {
                return true
            }
            if binary == "rg" && (lower == "--pre" || lower.hasPrefix("--pre=")) {
                return true
            }
            if binary == "printf" && (lower == "-v" || lower.hasPrefix("-v")) {
                return true
            }
        }
        return false
    }

    /// Extracts a canonical `run:<prefix>` scope for allowlisting, or `nil` if the command
    /// is not eligible for a standing allowlist rule.
    static func canonicalAllowlistScope(forStrictTokens tokens: [String]) -> String? {
        guard let rawFirst = tokens.first, !rawFirst.isEmpty else { return nil }
        let first = normalizeBinaryName(rawFirst)
        guard !first.isEmpty, !forbiddenAllowlistBinaries.contains(first) else { return nil }

        if first == "python" || first == "python3" {
            // Only `python3 -m <safe-module>` (for example `python3 -m pytest` or `python3 -m unittest`).
            guard tokens.count >= 3, tokens[1] == "-m" else { return nil }
            let mod = tokens[2].lowercased()
            let safeModules: Set<String> = ["pytest", "unittest", "mypy", "ruff", "flake8", "black", "isort", "py_compile"]
            guard safeModules.contains(mod) else { return nil }
            return "run:\(first) -m \(mod)"
        }

        if subcommandRunners.contains(first) {
            guard tokens.count >= 2 else { return nil }
            let second = tokens[1].lowercased()
            guard !second.hasPrefix("-") else { return nil }
            guard let allowedSubs = safeRunnerSubcommands[first], allowedSubs.contains(second) else {
                return nil
            }
            if (first == "npm" || first == "pnpm" || first == "yarn" || first == "bun") && second == "run" {
                guard tokens.count >= 3, !tokens[2].hasPrefix("-") else { return nil }
                return "run:\(first) run \(tokens[2].lowercased())"
            }
            if first == "swift" && second == "package" {
                guard tokens.count >= 3 else { return nil }
                let sub3 = tokens[2].lowercased()
                let safeSwiftPkg: Set<String> = ["describe", "show-dependencies", "dump-package"]
                guard safeSwiftPkg.contains(sub3) else { return nil }
                return "run:swift package \(sub3)"
            }
            return "run:\(first) \(second)"
        }

        return "run:\(first)"
    }

    static func canonicalScopePrefix(for command: String) -> String {
        if let tokens = parseStrictDirectArgv(command),
           let scope = canonicalAllowlistScope(forStrictTokens: tokens) {
            return scope
        }
        let tokens = tokenizeWhitespace(command)
        let first = tokens.first.map(normalizeBinaryName) ?? "command"
        return "run:\(first)"
    }

    /// Fail-closed gate for session-scoped approval (`Allow in this chat`) of shell-executed
    /// commands (`forcePrompt == true`). Returns a distinct `"shell:<bin>"` scope ONLY for
    /// single-command or safe read-only-filtered pipelines using an explicit allowlist of
    /// non-destructive binaries with zero command substitution, zero multi-command chaining,
    /// zero unsafe redirections, and zero destructive/network script calls.
    ///
    /// Returns `nil` (forcing strict `Run once`) for everything else so shell approvals can
    /// never collide with direct-exec `"run:<bin>"` grants or escalate via chaining/bypasses.
    static func sessionGrantShellScope(for command: String) -> String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar.value == 0 || (scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t") {
                return nil
            }
        }

        // Parse lines into shell command line(s) vs single heredoc body (if any).
        // Reject here-strings (`<<<`), multiple heredocs, unclosed heredocs, or multiple
        // shell command lines outside the heredoc body.
        let lines = trimmed
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        var heredocMarker: String? = nil
        var heredocStripTabs = false
        var sawHeredoc = false
        var heredocBodyLines: [String] = []
        var shellLines: [String] = []
        for line in lines {
            if let marker = heredocMarker {
                let candidate = heredocStripTabs ? String(line.drop(while: { $0 == "\t" })) : line
                if candidate == marker {
                    heredocMarker = nil
                    heredocStripTabs = false
                } else {
                    heredocBodyLines.append(line)
                }
                continue
            }
            let strippedLine = line.trimmingCharacters(in: .whitespaces)
            if strippedLine.isEmpty { continue }
            shellLines.append(line)

            // Scan line outside single/double quotes for `<<` / `<<<` heredoc operators.
            let lineChars = Array(line)
            var inS = false
            var inD = false
            var esc = false
            var idx = 0
            while idx < lineChars.count {
                let ch = lineChars[idx]
                if esc { esc = false; idx += 1; continue }
                if ch == "\\" && !inS { esc = true; idx += 1; continue }
                if ch == "'" && !inD { inS.toggle(); idx += 1; continue }
                if ch == "\"" && !inS { inD.toggle(); idx += 1; continue }
                if !inS && !inD && ch == "<" && idx + 1 < lineChars.count && lineChars[idx + 1] == "<" {
                    // Reject `<<<` (here-string) and multiple heredocs on the same line.
                    if idx + 2 < lineChars.count && lineChars[idx + 2] == "<" { return nil }
                    if sawHeredoc { return nil }
                    var j = idx + 2
                    var stripTabs = false
                    if j < lineChars.count && lineChars[j] == "-" {
                        stripTabs = true
                        j += 1
                    }
                    while j < lineChars.count && (lineChars[j] == " " || lineChars[j] == "\t") { j += 1 }
                    let delimStart = j
                    while j < lineChars.count && !lineChars[j].isWhitespace && lineChars[j] != ";" && lineChars[j] != "|" && lineChars[j] != "&" {
                        j += 1
                    }
                    let rawDelim = String(lineChars[delimStart..<j])
                    // Require a quoted or backslash-escaped delimiter (`<<'EOF'`, `<<"EOF"`, `<<\EOF`)
                    // so POSIX sh NEVER evaluates `$(...)`, backticks, or variables inside the body.
                    let isQuotedDelim =
                        (rawDelim.hasPrefix("'") && rawDelim.hasSuffix("'") && rawDelim.count >= 3) ||
                        (rawDelim.hasPrefix("\"") && rawDelim.hasSuffix("\"") && rawDelim.count >= 3) ||
                        (rawDelim.hasPrefix("\\") && rawDelim.count >= 2)
                    guard isQuotedDelim else { return nil }
                    let cleaned = rawDelim.trimmingCharacters(in: CharacterSet(charactersIn: "'\"\\"))
                    guard !cleaned.isEmpty,
                          cleaned.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else {
                        return nil
                    }
                    heredocMarker = cleaned
                    heredocStripTabs = stripTabs
                    sawHeredoc = true
                    idx = j
                    continue
                }
                idx += 1
            }
        }
        // Fail closed if a heredoc was never closed or if there are multiple shell command lines.
        guard heredocMarker == nil, shellLines.count == 1 else { return nil }
        let shellLine = shellLines[0]

        // Scan top-level shell syntax on the single command line.
        // Reject command substitution `$(`, backticks, process substitution `<(` / `>(`,
        // chaining (`;`, `&&`, `||`, `&`), subshells `(`, brace groups `{`, and unsafe redirections.
        var pipeStages: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        let chars = Array(shellLine)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                cur.append(ch)
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                cur.append(ch)
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                cur.append(ch)
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                cur.append(ch)
                i += 1
                continue
            }
            if !inSingle {
                // Command substitution is active both unquoted and inside double quotes.
                if ch == "`" { return nil }
                if ch == "$", i + 1 < chars.count, chars[i + 1] == "(" { return nil }
            }
            if !inSingle && !inDouble {
                if ch == ";" { return nil }
                if ch == "&" {
                    // Allow `&` ONLY in safe fd redirections `>&1` / `>&2` (not `&&`, `&>`, or background `&`).
                    let prevIsGt = i > 0 && chars[i - 1] == ">"
                    let nextIsFd = (i + 1 < chars.count) && (chars[i + 1] == "1" || chars[i + 1] == "2")
                    let afterFdOk = (i + 2 >= chars.count) || chars[i + 2].isWhitespace || chars[i + 2] == "|"
                    guard prevIsGt && nextIsFd && afterFdOk else { return nil }
                }
                if ch == "(" || ch == ")" || ch == "{" || ch == "}" { return nil }
                if (ch == "<" || ch == ">"), i + 1 < chars.count, chars[i + 1] == "(" { return nil }
                if ch == "|" {
                    // Reject `||` and `|&`.
                    if i + 1 < chars.count, (chars[i + 1] == "|" || chars[i + 1] == "&") {
                        return nil
                    }
                    pipeStages.append(cur)
                    cur = ""
                    i += 1
                    continue
                }
            }
            cur.append(ch)
            i += 1
        }
        if inSingle || inDouble || escaped { return nil }
        pipeStages.append(cur)
        guard !pipeStages.isEmpty else { return nil }

        // Reject unsafe output redirections anywhere on the shell line (outside quotes).
        if hasUnsafeOutputRedirection(shellLine) {
            return nil
        }

        // Strict allowlist of primary binaries eligible for `"shell:<bin>"` session grants.
        let safePrimaryBins: Set<String> = [
            "python", "python3", "node", "deno", "bun", "ruby", "perl", "php",
            "swift", "swiftc", "xcodebuild", "cargo", "rustc", "go", "make", "cmake", "ninja",
            "npm", "npx", "pnpm", "yarn", "uv", "pytest", "ruff", "mypy", "flake8", "black",
            "prettier", "eslint", "tsc", "tsx", "ts-node", "vitest", "jest",
            "clang", "gcc", "g++", "javac", "java", "gradle", "mvn",
            "git", "rg", "grep", "egrep", "fgrep", "ls", "find", "wc", "sort", "uniq",
            "head", "tail", "cat", "sed", "awk", "jq", "stat", "file", "du", "df",
            "tree", "diff", "md5", "shasum", "sha256sum", "echo", "printf", "cut", "tr",
        ]
        // Downstream pipeline stages may ONLY be pure read-only filters (no sed/awk).
        let safePipeFilterBins: Set<String> = [
            "head", "tail", "wc", "sort", "uniq", "grep", "egrep", "fgrep", "rg",
            "cut", "tr", "jq", "cat", "nl", "fmt", "fold", "column", "paste", "comm",
            "diff",
        ]
        let scriptInterpreterBins: Set<String> = [
            "python", "python3", "node", "deno", "bun", "ruby", "perl", "php", "tsx", "ts-node", "swift",
        ]

        var primaryBin: String? = nil
        for (stageIdx, stage) in pipeStages.enumerated() {
            let toks = tokenizeWhitespace(stage)
            guard let rawBin = toks.first, !rawBin.isEmpty else { return nil }
            // Reject quoted, escaped, path-qualified, env-assignment, or glob binary tokens.
            guard rawBin.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." || $0 == "+" }),
                  !rawBin.hasPrefix("."), !rawBin.hasPrefix("-") else {
                return nil
            }
            let baseBin = rawBin.lowercased()
            if stageIdx == 0 {
                guard safePrimaryBins.contains(baseBin) else { return nil }
                primaryBin = baseBin
            } else {
                guard safePipeFilterBins.contains(baseBin) else { return nil }
            }

            if !validateSafeShellStageArgs(bin: baseBin, toks: toks, rawStage: stage) {
                return nil
            }
        }

        guard let resolvedPrimary = primaryBin else { return nil }

        // If running an interpreter or heredoc script, inspect full script content
        // (normalized for whitespace before parentheses) for destructive, process-exec,
        // network/exfil, or outside-workspace sensitive path access.
        let isSwiftInline = resolvedPrimary == "swift" && (sawHeredoc || tokenizeWhitespace(pipeStages[0]).contains("-e"))
        if (scriptInterpreterBins.contains(resolvedPrimary) && (resolvedPrimary != "swift" || isSwiftInline)) || sawHeredoc {
            let fullBody = sawHeredoc ? (shellLine + "\n" + heredocBodyLines.joined(separator: "\n")) : shellLine
            if containsDestructiveScriptAPI(fullBody) {
                return nil
            }
        }

        return "shell:\(resolvedPrimary)"
    }

    private static func hasUnsafeOutputRedirection(_ shellLine: String) -> Bool {
        let chars = Array(shellLine)
        var inSingle = false
        var inDouble = false
        var escaped = false
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if escaped {
                escaped = false
                i += 1
                continue
            }
            if ch == "\\" && !inSingle {
                escaped = true
                i += 1
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                i += 1
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                i += 1
                continue
            }
            if !inSingle && !inDouble && ch == ">" {
                var j = i + 1
                if j < chars.count && chars[j] == ">" { j += 1 }
                while j < chars.count && (chars[j] == " " || chars[j] == "\t") { j += 1 }
                var target = ""
                if j < chars.count && chars[j] == "&" {
                    target.append("&")
                    j += 1
                }
                while j < chars.count && !chars[j].isWhitespace && chars[j] != ";" && chars[j] != "|" && chars[j] != "&" {
                    target.append(chars[j])
                    j += 1
                }
                // Allow harmless fd redirection (`>&1`, `>&2`) or `/dev/null` only.
                if target == "/dev/null" || target == "&1" || target == "&2" {
                    i = j
                    continue
                }
                // Fail closed on empty, quoted/escaped/globbed, absolute, home, traversal, or dotfile paths
                // (including nested dotfiles like `sub/.git/hooks/...`).
                guard !target.isEmpty,
                      target.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" || $0 == "/" }),
                      !target.hasPrefix("/"),
                      !target.hasSuffix("/") else {
                    return true
                }
                for seg in target.split(separator: "/") {
                    if seg == ".." || seg.hasPrefix(".") {
                        return true
                    }
                }
                i = j
                continue
            }
            i += 1
        }
        return false
    }

    private static func unescapeShellToken(_ raw: String) -> String {
        var out = ""
        var inSingle = false
        var inDouble = false
        var esc = false
        for ch in raw {
            if esc {
                out.append(ch)
                esc = false
                continue
            }
            if ch == "\\" && !inSingle {
                esc = true
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            out.append(ch)
        }
        return out
    }

    private static func validateSafeShellStageArgs(bin: String, toks: [String], rawStage: String) -> Bool {
        let unescaped = toks.map(unescapeShellToken)
        let lowerToks = unescaped.map { $0.lowercased() }

        // Reuse the runner's existing flag-hardening checks across every stage.
        if hasDangerousRunnerFlags(binary: bin, tokens: unescaped) {
            return false
        }

        switch bin {
        case "find":
            let forbidden: Set<String> = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fls", "-fprint", "-fprint0", "-fprintf"]
            if lowerToks.contains(where: { forbidden.contains($0) }) { return false }
            return true
        case "sort":
            for t in lowerToks.dropFirst() {
                if t == "-o" || t.hasPrefix("-o") || t == "--output" || t.hasPrefix("--output=") || t.hasPrefix("--compress-program") {
                    return false
                }
            }
            return true
        case "rg":
            for t in lowerToks.dropFirst() {
                if t == "--pre" || t.hasPrefix("--pre=") || t == "--pre-glob" || t.hasPrefix("--pre-glob=") {
                    return false
                }
            }
            return true
        case "sed":
            for t in lowerToks.dropFirst() {
                if t == "-i" || t.hasPrefix("-i") || t == "--in-place" || t.hasPrefix("--in-place=") || t == "-f" || t.hasPrefix("-f") || t == "--file" || t.hasPrefix("--file=") {
                    return false
                }
                // Reject bundled short flags containing `i` or `f` (e.g. `-Ei`, `-ni`).
                if t.hasPrefix("-") && !t.hasPrefix("--") && t.dropFirst().contains(where: { $0 == "i" || $0 == "f" }) {
                    return false
                }
            }
            // Reject GNU sed execute (`e`) or file-write (`w`) commands.
            let loweredStage = rawStage.lowercased()
            if loweredStage.range(of: #"(?:^|['";\s0-9$,/])[ew](?:\s|$|['";])"#, options: .regularExpression) != nil {
                return false
            }
            return true
        case "awk":
            for t in lowerToks.dropFirst() {
                if t == "-f" || t.hasPrefix("-f") || t == "--file" || t.hasPrefix("--file=") {
                    return false
                }
            }
            let lowered = rawStage.lowercased()
            if lowered.contains("system") || lowered.contains("getline") || lowered.contains(">") || lowered.contains("|") {
                return false
            }
            return true
        case "git":
            if hasDangerousGitFlags(unescaped) { return false }
            // Only allow read-only git subcommands and forbid `-c` / `--git-dir` / `--work-tree` / `--exec-path`.
            let safeGitSubs: Set<String> = [
                "status", "log", "diff", "show", "branch", "tag", "rev-parse", "rev-list",
                "ls-files", "ls-tree", "blame", "shortlog", "describe", "grep", "cat-file",
                "merge-base", "name-rev", "check-ignore",
            ]
            var idx = 1
            var foundSub: String? = nil
            while idx < unescaped.count {
                let raw = unescaped[idx]
                let t = raw.lowercased()
                if raw == "-C" {
                    idx += 2
                    continue
                }
                if t == "-c" || t.hasPrefix("-c") || t.hasPrefix("--config") ||
                   t.hasPrefix("--git-dir") || t.hasPrefix("--work-tree") || t.hasPrefix("--exec-path") {
                    return false
                }
                if t.hasPrefix("-") {
                    idx += 1
                    continue
                }
                foundSub = t
                break
            }
            guard let sub = foundSub, safeGitSubs.contains(sub) else { return false }
            let rest = unescaped.dropFirst(idx + 1)
            for r in rest {
                let rl = r.lowercased()
                if rl == "--output" || rl.hasPrefix("--output=") || rl == "--ext-diff" {
                    return false
                }
                if sub == "grep" && (r == "-O" || rl.hasPrefix("-o") && r.hasPrefix("-O") || rl == "--open-files-in-pager" || rl.hasPrefix("--open-files-in-pager=")) {
                    return false
                }
                if (sub == "branch" || sub == "tag") &&
                   (r == "-d" || r == "-D" || r == "-f" || r == "-m" || r == "-M" || r == "-c" || r == "-C" ||
                    rl == "--delete" || rl == "--force" || rl == "--move" || rl == "--copy") {
                    return false
                }
            }
            return true
        default:
            return true
        }
    }

    private static func containsDestructiveScriptAPI(_ text: String) -> Bool {
        // Strip benign shebang lines (`#!/usr/bin/env ...`) before scanning so `/usr/` isn't a false positive.
        let withoutShebang = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#!/usr/bin/env") }
            .joined(separator: "\n")
        // Collapse spaces/tabs before `(` so `os.remove ('x')` matches `os.remove(`.
        let collapsed = withoutShebang
            .lowercased()
            .replacingOccurrences(of: #"[ \t]+\("#, with: "(", options: .regularExpression)
        let forbiddenLiterals: [String] = [
            // Deletion / filesystem mutation
            "shutil.rmtree", "os.remove(", "os.unlink(", "os.rmdir(", "os.removedirs(",
            ".unlink(", ".rmdir(", "fs.rm(", "rmsync(", "unlinksync(", "rmdirsync(",
            "fs.unlink(", "fs.rmdir(", ".rmsync(", ".unlinksync(", ".rmdirsync(",
            "fileutils.rm", "file.delete(", "file.unlink(",
            "from os import", "from subprocess import", "from shutil import",
            "import shutil as", "import subprocess as", "import os as",
            // Process / shell execution
            "os.system(", "os.popen(", "os.exec", "os.spawn", "subprocess.", "pty.spawn(",
            "child_process", "execsync(", "spawnsync(", "execfile(", "execfilesync(",
            "open3.", "kernel.system", "shell_exec(", "passthru(", "proc_open(",
            // Network / exfiltration
            "urllib.request", "http.client", "httpx.", "aiohttp", "net/http",
            // Sensitive paths outside workspace
            "/etc/", "/system/", "/usr/", "~/.ssh", "~/.zshrc", "~/.bashrc", "~/.aws",
            "/.ssh/", "/.zshrc", "/.bashrc", "path.home(", "expanduser(", "os.homedir(",
        ]
        if forbiddenLiterals.contains(where: { collapsed.contains($0) }) {
            return true
        }
        // Word-boundary regex checks to catch bare `system(`, `fetch(`, `requests.`, `socket.`
        // without false-positiving on `prefetch(`, `pull_requests.`, or `websocket.`.
        let boundaryPatterns = [
            #"(?<![a-z0-9_])system\("#,
            #"(?<![a-z0-9_])popen\("#,
            #"(?<![a-z0-9_])fetch\("#,
            #"(?<![a-z0-9_])requests\."#,
            #"(?<![a-z0-9_])socket\."#,
        ]
        for pat in boundaryPatterns {
            if collapsed.range(of: pat, options: .regularExpression) != nil {
                return true
            }
        }
        return false
    }

    /// Returns true for commands that MUST always require one-time confirmation (never eligible
    /// for session-scoped `Allow in this chat`).
    static func isHardDestructiveCommand(_ command: String) -> Bool {
        if let tokens = parseStrictDirectArgv(command), !isDangerousCommand(command).dangerous {
            _ = tokens
            return false
        }
        return sessionGrantShellScope(for: command) == nil
    }

    static func isDangerousCommand(_ command: String) -> (dangerous: Bool, reason: String?) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (true, "Command cannot be empty.") }

        if trimmed.unicodeScalars.contains("\0") {
            return (true, "Command contains NUL bytes.")
        }
        if containsShellMetacharacters(trimmed) {
            return (true, "Uses shell syntax, chaining, redirection, or quotes. Confirm one time carefully.")
        }
        guard let tokens = parseStrictDirectArgv(trimmed), let first = tokens.first else {
            return (true, "Path-qualified executables and environment assignments require one-time confirmation.")
        }
        let bin = normalizeBinaryName(first)
        if forbiddenAllowlistBinaries.contains(bin) {
            return (true, "Command '\(bin)' requires one-time confirmation and cannot be auto-allowed.")
        }
        if hasInlineScriptFlag(binary: bin, tokens: tokens) {
            return (true, "Inline script execution requires one-time confirmation.")
        }
        if hasDangerousGitFlags(tokens) {
            return (true, "Mutating or overridden Git command requires one-time confirmation.")
        }
        if hasDangerousRunnerFlags(binary: bin, tokens: tokens) {
            return (true, "Command flag can execute arbitrary programs and requires one-time confirmation.")
        }
        if canonicalAllowlistScope(forStrictTokens: tokens) == nil {
            return (true, "Command '\(bin)' needs an explicit safe subcommand to be allowlisted; confirm one time.")
        }
        return (false, nil)
    }

    /// Returns true for strictly shell-free, direct-exec read-only inspection commands
    /// (such as `git status`, `git diff`, `git log`, `ls`, `wc`, `pwd`, `swift --version`)
    /// with no path traversal outside the workspace, so users are never nagged to approve
    /// harmless read-only checks.
    static func isReadOnlySafeCommand(_ tokens: [String]) -> Bool {
        guard let rawFirst = tokens.first, !rawFirst.isEmpty else { return false }
        let bin = normalizeBinaryName(rawFirst)
        // Reject any argument referencing parent traversal (`..`), absolute/drive paths, or flag-attached paths.
        for arg in tokens.dropFirst() {
            if arg.hasPrefix("/") || arg.hasPrefix("~") || arg.hasPrefix("\\")
                || WorkspaceScope.isAbsolute(arg)
                || arg.contains("=/") || arg.contains("=~") || arg.contains("=\\") {
                return false
            }
            if arg.hasPrefix("-"), arg.dropFirst().contains(where: { $0 == "/" || $0 == "~" || $0 == "\\" }) {
                return false
            }
            #if os(Windows)
            if arg.contains(":") { return false }
            #else
            if arg.count >= 2 {
                let first = arg[arg.startIndex]
                let second = arg[arg.index(after: arg.startIndex)]
                if first.isASCII && first.isLetter && second == ":" { return false }
            }
            #endif
            if arg.split(separator: "/").contains("..") || arg.split(separator: "\\").contains("..") {
                return false
            }
        }
        // Version probes (`swift --version`, `go version`, `node --version`, etc.)
        if tokens.count == 2 {
            let arg = tokens[1].lowercased()
            let versionBins: Set<String> = [
                "swift", "python", "python3", "node", "npm", "pnpm", "yarn", "bun",
                "cargo", "rustc", "go", "git", "zig", "dart", "flutter", "ruby",
                "java", "javac", "dotnet", "cmake", "xcodebuild",
            ]
            if versionBins.contains(bin) && (arg == "--version" || arg == "-version" || arg == "-v" || arg == "version") {
                return true
            }
        }
        // Pure read-only Git queries
        if bin == "git", tokens.count >= 2 {
            if hasDangerousGitFlags(tokens) { return false }
            let sub = tokens[1].lowercased()
            switch sub {
            case "status", "diff", "log", "show", "blame", "rev-parse", "describe":
                return true
            case "branch":
                // Only allow listing branches (reject -d/-D/-m/-M/-c/-C/-f/--delete/--move/--copy or creating a branch)
                let mutating = tokens.dropFirst(2).contains { tok in
                    let l = tok.lowercased()
                    if l.hasPrefix("-") {
                        return l.contains("d") || l.contains("m") || l.contains("c") || l.contains("f")
                            || l.hasPrefix("--set-upstream") || l.hasPrefix("--unset")
                            || l.hasPrefix("--edit") || l.hasPrefix("--delete")
                            || l.hasPrefix("--move") || l.hasPrefix("--copy")
                    }
                    return true // positional arg creates a branch
                }
                return !mutating
            case "tag":
                let listOnly = tokens.dropFirst(2).allSatisfy { $0 == "-l" || $0 == "--list" }
                return listOnly
            default:
                return false
            }
        }
        // Pure read-only local directory/file/search inspection commands (workspace-scoped args only)
        let readOnlyBins: Set<String> = [
            "ls", "pwd", "wc", "head", "tail", "stat", "file", "which",
            "cat", "nl", "diff", "tree", "rg", "grep", "egrep", "fgrep", "sort", "uniq", "cut",
        ]
        if readOnlyBins.contains(bin) {
            // Reject output-writing flags such as `sort -o` or `rg --pre` / `grep -f` on arbitrary files
            if bin == "sort" && tokens.dropFirst().contains(where: { $0 == "-o" || $0.hasPrefix("-o") || $0.hasPrefix("--output") }) {
                return false
            }
            if bin == "rg" && tokens.dropFirst().contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }) {
                return false
            }
            return true
        }
        if bin == "find" {
            let unsafeFindFlags: Set<String> = [
                "-exec", "-execdir", "-ok", "-okdir", "-delete",
                "-fls", "-fprint", "-fprint0", "-fprintf",
            ]
            return !tokens.dropFirst().contains { unsafeFindFlags.contains($0.lowercased()) }
        }
        return false
    }

    struct CompoundReadOnlyAnalysis: Equatable, Sendable {
        let allPathsInsideWorkspace: Bool
        /// Normalized single-command tokens when the command has exactly one non-assignment, non-`cd` segment.
        let singleCommandTokens: [String]?
    }

    /// Analyzes a shell command (including pipelines, `&&`/`||`/`;` chains, `2>/dev/null`, `2>&1`,
    /// `timeout <n> ...`, quoted paths, `~` expansion, and command-local literal `VAR="..."` assignments)
    /// to determine whether EVERY segment is strictly read-only inspection.
    ///
    /// Returns `nil` for any command containing command substitution (`$(...)`, backticks), process
    /// substitution, background `&`, arbitrary redirection, undefined `$ENV` expansion, path-qualified
    /// binaries, or non-read-only commands/flags (leaving those strictly `forcePrompt = true`).
    static func analyzeCompoundReadOnly(
        _ command: String,
        workspaceRoot: URL,
        initialDirectory: URL? = nil
    ) -> CompoundReadOnlyAnalysis? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        for scalar in trimmed.unicodeScalars {
            if scalar == "\0" || scalar == "\n" || scalar == "\r"
                || scalar == "\u{0085}" || scalar == "\u{2028}" || scalar == "\u{2029}"
                || (scalar.value < 0x20 && scalar != "\t") {
                return nil
            }
        }

        // Split on unquoted `|`, `&&`, `||`, `;` while rejecting unsafe shell operators.
        var rawSegments: [String] = []
        var cur = ""
        let chars = Array(trimmed)
        var i = 0
        var inSingle = false
        var inDouble = false
        while i < chars.count {
            let c = chars[i]
            if inSingle {
                if c == "'" { inSingle = false }
                cur.append(c)
                i += 1
                continue
            }
            if inDouble {
                if c == "\\" {
                    guard i + 1 < chars.count else { return nil }
                    cur.append(c)
                    cur.append(chars[i + 1])
                    i += 2
                    continue
                }
                if c == "`" { return nil }
                if c == "$", i + 1 < chars.count, chars[i + 1] == "(" { return nil }
                if c == "\"" { inDouble = false }
                cur.append(c)
                i += 1
                continue
            }
            // Outside quotes
            if c == "\\" {
                guard i + 1 < chars.count else { return nil }
                cur.append(c)
                cur.append(chars[i + 1])
                i += 2
                continue
            }
            if c == "'" {
                inSingle = true
                cur.append(c)
                i += 1
                continue
            }
            if c == "\"" {
                inDouble = true
                cur.append(c)
                i += 1
                continue
            }
            if c == "`" || c == "(" || c == ")" || c == "{" || c == "}" || c == "<" || c == "#" {
                return nil
            }
            if c == "$", i + 1 < chars.count, chars[i + 1] == "(" {
                return nil
            }
            if c == ";" {
                let seg = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !seg.isEmpty else { return nil }
                rawSegments.append(seg)
                cur = ""
                i += 1
                continue
            }
            if c == "|" {
                let seg = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !seg.isEmpty else { return nil }
                rawSegments.append(seg)
                cur = ""
                i += (i + 1 < chars.count && chars[i + 1] == "|") ? 2 : 1
                continue
            }
            if c == "&" {
                if i + 1 < chars.count && chars[i + 1] == "&" {
                    let seg = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !seg.isEmpty else { return nil }
                    rawSegments.append(seg)
                    cur = ""
                    i += 2
                    continue
                }
                // Allow `2>&1` / `>&1` / `>&2` fd merges only when immediately preceded by `>`.
                if cur.last == ">", i + 1 < chars.count, (chars[i + 1] == "1" || chars[i + 1] == "2") {
                    cur.append(c)
                    i += 1
                    continue
                }
                return nil
            }
            cur.append(c)
            i += 1
        }
        guard !inSingle && !inDouble else { return nil }
        let lastSeg = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lastSeg.isEmpty else { return nil }
        rawSegments.append(lastSeg)

        let homePath = FileManager.default.homeDirectoryForCurrentUser.path
        let canonicalRoot = workspaceRoot.standardizedFileURL.resolvingSymlinksInPath()
        var currentDir = (initialDirectory ?? workspaceRoot).standardizedFileURL.resolvingSymlinksInPath()
        var allPathsInsideWorkspace = true
        var definedVars: [String: String] = [:]
        var nonControlSegments: [[String]] = []

        func expandTilde(_ s: String) -> String {
            if s == "~" { return homePath }
            if s.hasPrefix("~/") { return homePath + String(s.dropFirst(1)) }
            return s
        }

        func expandLocalVars(_ text: String) -> String? {
            let arr = Array(text)
            var out = ""
            var idx = 0
            while idx < arr.count {
                if arr[idx] == "$" {
                    idx += 1
                    guard idx < arr.count else { return nil }
                    var name = ""
                    if arr[idx] == "{" {
                        idx += 1
                        while idx < arr.count && arr[idx] != "}" {
                            name.append(arr[idx])
                            idx += 1
                        }
                        guard idx < arr.count && arr[idx] == "}" else { return nil }
                        idx += 1
                    } else {
                        while idx < arr.count && (arr[idx].isLetter || arr[idx].isNumber || arr[idx] == "_") {
                            name.append(arr[idx])
                            idx += 1
                        }
                    }
                    guard !name.isEmpty, let val = definedVars[name] else { return nil }
                    out += val
                } else {
                    out.append(arr[idx])
                    idx += 1
                }
            }
            return out
        }

        func isInsideWorkspace(_ candidate: URL) -> Bool {
            let std = candidate.standardizedFileURL
            let resolved: URL
            if FileManager.default.fileExists(atPath: std.path) {
                resolved = std.resolvingSymlinksInPath()
            } else {
                // Resolve symlinks on the deepest existing ancestor so `/var/...` vs `/private/var/...` matches.
                var probe = std
                var tail: [String] = []
                while probe.path != "/" && !FileManager.default.fileExists(atPath: probe.path) {
                    tail.append(probe.lastPathComponent)
                    probe.deleteLastPathComponent()
                }
                var base = probe.resolvingSymlinksInPath()
                for part in tail.reversed() {
                    base.appendPathComponent(part)
                }
                resolved = base.standardizedFileURL
            }
            return resolved.path == canonicalRoot.path || resolved.path.hasPrefix(canonicalRoot.path + "/")
        }

        func isWindowsDrivePrefixed(_ s: String) -> Bool {
            guard s.count >= 2 else { return false }
            let first = s[s.startIndex]
            let second = s[s.index(after: s.startIndex)]
            return first.isASCII && first.isLetter && second == ":"
        }

        func resolveCandidatePath(_ raw: String, relativeTo base: URL) -> URL {
            let expanded = expandTilde(raw)
            if expanded.hasPrefix("/") || WorkspaceScope.isAbsolute(expanded) || isWindowsDrivePrefixed(expanded) {
                return URL(fileURLWithPath: expanded).standardizedFileURL
            }
            return base.appendingPathComponent(expanded).standardizedFileURL
        }

        struct SegToken {
            let text: String
            let hadQuotes: Bool
        }

        func tokenizeSegment(_ seg: String) -> [SegToken]? {
            var tokens: [SegToken] = []
            let arr = Array(seg)
            var idx = 0
            while idx < arr.count {
                while idx < arr.count && arr[idx].isWhitespace { idx += 1 }
                guard idx < arr.count else { break }
                var buf = ""
                var hadQuotes = false
                var sawAnyChar = false
                while idx < arr.count && !arr[idx].isWhitespace {
                    let ch = arr[idx]
                    if ch == "'" {
                        hadQuotes = true
                        sawAnyChar = true
                        idx += 1
                        while idx < arr.count && arr[idx] != "'" {
                            buf.append(arr[idx])
                            idx += 1
                        }
                        guard idx < arr.count && arr[idx] == "'" else { return nil }
                        idx += 1
                    } else if ch == "\"" {
                        hadQuotes = true
                        sawAnyChar = true
                        idx += 1
                        var inner = ""
                        while idx < arr.count && arr[idx] != "\"" {
                            if arr[idx] == "\\" {
                                guard idx + 1 < arr.count else { return nil }
                                let nxt = arr[idx + 1]
                                if nxt == "\"" || nxt == "\\" || nxt == "$" || nxt == "`" {
                                    inner.append(nxt)
                                } else {
                                    inner.append("\\")
                                    inner.append(nxt)
                                }
                                idx += 2
                            } else {
                                inner.append(arr[idx])
                                idx += 1
                            }
                        }
                        guard idx < arr.count && arr[idx] == "\"" else { return nil }
                        idx += 1
                        guard let expanded = expandLocalVars(inner) else { return nil }
                        buf += expanded
                    } else if ch == "\\" {
                        guard idx + 1 < arr.count else { return nil }
                        sawAnyChar = true
                        buf.append(arr[idx + 1])
                        idx += 2
                    } else if ch == "$" {
                        sawAnyChar = true
                        // Collect `$VAR` or `${VAR}` and expand strictly from `definedVars`.
                        var varExpr = "$"
                        idx += 1
                        guard idx < arr.count else { return nil }
                        if arr[idx] == "{" {
                            varExpr.append("{")
                            idx += 1
                            while idx < arr.count && arr[idx] != "}" {
                                varExpr.append(arr[idx])
                                idx += 1
                            }
                            guard idx < arr.count && arr[idx] == "}" else { return nil }
                            varExpr.append("}")
                            idx += 1
                        } else {
                            while idx < arr.count && (arr[idx].isLetter || arr[idx].isNumber || arr[idx] == "_") {
                                varExpr.append(arr[idx])
                                idx += 1
                            }
                        }
                        guard let expanded = expandLocalVars(varExpr) else { return nil }
                        buf += expanded
                    } else {
                        sawAnyChar = true
                        buf.append(ch)
                        idx += 1
                    }
                }
                if sawAnyChar {
                    tokens.append(SegToken(text: buf, hadQuotes: hadQuotes))
                }
            }
            return tokens
        }

        func stripSafeRedirections(_ rawTokens: [SegToken]) -> [SegToken]? {
            var out: [SegToken] = []
            var idx = 0
            while idx < rawTokens.count {
                let tok = rawTokens[idx]
                if !tok.hadQuotes {
                    let t = tok.text
                    if t == "2>/dev/null" || t == "2>&1" || t == "1>/dev/null" || t == ">/dev/null" {
                        idx += 1
                        continue
                    }
                    if t == "2>" || t == "1>" || t == ">" {
                        guard idx + 1 < rawTokens.count, rawTokens[idx + 1].text == "/dev/null" else {
                            return nil
                        }
                        idx += 2
                        continue
                    }
                    if t.contains(">") || t.contains("<") {
                        return nil
                    }
                }
                out.append(tok)
                idx += 1
            }
            return out
        }

        func isValidShellVarName(_ s: String) -> Bool {
            guard let first = s.first, first.isLetter || first == "_" else { return false }
            return s.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
        }

        func checkArgPathBoundary(_ rawArg: String) {
            guard rawArg != "/dev/null" else { return }
            // Check `--flag=value` payloads too.
            let candidate: String
            if rawArg.hasPrefix("-"), let eq = rawArg.firstIndex(of: "=") {
                candidate = String(rawArg[rawArg.index(after: eq)...])
            } else if rawArg.hasPrefix("-") {
                if rawArg.dropFirst().contains(where: { $0 == "/" || $0 == "~" || $0 == "\\" }) {
                    allPathsInsideWorkspace = false
                }
                return
            } else {
                candidate = rawArg
            }
            guard !candidate.isEmpty, candidate != "/dev/null" else { return }
            let hasParentTraversal = candidate.split(separator: "/").contains("..")
                || candidate.split(separator: "\\").contains("..")
            let looksExternal = candidate.hasPrefix("/")
                || candidate.hasPrefix("~")
                || candidate.hasPrefix("\\")
                || WorkspaceScope.isAbsolute(candidate)
                || isWindowsDrivePrefixed(candidate)
                || hasParentTraversal
            if looksExternal {
                if isWindowsDrivePrefixed(candidate) && !WorkspaceScope.isAbsolute(candidate) {
                    // Drive-relative paths like `C:foo` cannot be safely resolved inside workspace.
                    allPathsInsideWorkspace = false
                    return
                }
                let resolved = resolveCandidatePath(candidate, relativeTo: currentDir)
                if !isInsideWorkspace(resolved) {
                    allPathsInsideWorkspace = false
                }
            } else if !isInsideWorkspace(currentDir) {
                allPathsInsideWorkspace = false
            }
        }

        let compoundReadOnlyBins: Set<String> = [
            "ls", "pwd", "wc", "head", "tail", "stat", "file", "which",
            "cat", "nl", "diff", "tree", "rg", "grep", "egrep", "fgrep",
            "sort", "uniq", "cut", "tr", "basename", "dirname", "realpath",
            "readlink", "du", "df", "uname", "date", "true", "false",
        ]

        for rawSeg in rawSegments {
            guard let rawTokens = tokenizeSegment(rawSeg),
                  let cleanTokens = stripSafeRedirections(rawTokens),
                  !cleanTokens.isEmpty else {
                return nil
            }

            // Pure command-local variable assignment: `VAR="literal"`
            if cleanTokens.count == 1,
               let eq = cleanTokens[0].text.firstIndex(of: "=") {
                let lhs = String(cleanTokens[0].text[..<eq])
                let rhs = String(cleanTokens[0].text[cleanTokens[0].text.index(after: eq)...])
                if isValidShellVarName(lhs) {
                    definedVars[lhs] = expandTilde(rhs)
                    continue
                }
            }

            var tokens = cleanTokens.map(\.text)
            guard let firstTok = tokens.first, !firstTok.isEmpty else { return nil }
            // Reject inline `FOO=1 cmd` env prefixes and path-qualified executables (`./ls`, `/bin/cat`).
            if firstTok.contains("=") || firstTok.contains("/") || firstTok.contains("\\") {
                return nil
            }

            // Unwrap a single leading `timeout [opts] <duration> <cmd...>`
            if normalizeBinaryName(firstTok) == "timeout" {
                var idx = 1
                while idx < tokens.count && tokens[idx].hasPrefix("-") {
                    let f = tokens[idx]
                    if f == "-s" || f == "-k" || f == "--signal" || f == "--kill-after" {
                        idx += 2
                    } else if f.hasPrefix("--signal=") || f.hasPrefix("--kill-after=")
                        || f == "--preserve-status" || f == "--foreground"
                        || f == "-v" || f == "--verbose" {
                        idx += 1
                    } else {
                        return nil
                    }
                }
                guard idx + 1 < tokens.count else { return nil }
                let dur = tokens[idx]
                let durBody = (dur.hasSuffix("s") || dur.hasSuffix("m") || dur.hasSuffix("h")) ? String(dur.dropLast()) : dur
                guard Double(durBody) != nil else { return nil }
                tokens = Array(tokens[(idx + 1)...])
                guard let innerFirst = tokens.first,
                      !innerFirst.isEmpty,
                      !innerFirst.contains("="),
                      !innerFirst.contains("/"),
                      !innerFirst.contains("\\") else {
                    return nil
                }
            }

            let bin = normalizeBinaryName(tokens[0])

            if bin == "cd" {
                guard tokens.count <= 2 else { return nil }
                if tokens.count == 1 {
                    currentDir = URL(fileURLWithPath: homePath).standardizedFileURL
                } else {
                    let target = tokens[1]
                    guard target != "-" else { return nil }
                    currentDir = resolveCandidatePath(target, relativeTo: currentDir)
                }
                if !isInsideWorkspace(currentDir) {
                    allPathsInsideWorkspace = false
                }
                continue
            }

            if bin == "echo" {
                nonControlSegments.append(tokens)
                continue
            }

            if bin == "printf" {
                // Reject bash `printf -v varname ...`
                if tokens.dropFirst().contains(where: { $0 == "-v" || $0.hasPrefix("-v") }) {
                    return nil
                }
                nonControlSegments.append(tokens)
                continue
            }

            // Version probes (`swift --version`, `git --version`, etc.)
            if tokens.count == 2 {
                let arg = tokens[1].lowercased()
                let versionBins: Set<String> = [
                    "swift", "python", "python3", "node", "npm", "pnpm", "yarn", "bun",
                    "cargo", "rustc", "go", "git", "zig", "dart", "flutter", "ruby",
                    "java", "javac", "dotnet", "cmake", "xcodebuild",
                ]
                if versionBins.contains(bin) && (arg == "--version" || arg == "-version" || arg == "-v" || arg == "version") {
                    nonControlSegments.append(tokens)
                    continue
                }
            }

            if bin == "git" {
                guard tokens.count >= 2, !hasDangerousGitFlags(tokens) else { return nil }
                let sub = tokens[1].lowercased()
                switch sub {
                case "status", "diff", "log", "show", "blame", "rev-parse", "describe":
                    break
                case "branch":
                    let mutating = tokens.dropFirst(2).contains { tok in
                        let l = tok.lowercased()
                        if l.hasPrefix("-") {
                            return l.contains("d") || l.contains("m") || l.contains("c") || l.contains("f")
                                || l.hasPrefix("--set-upstream") || l.hasPrefix("--unset")
                                || l.hasPrefix("--edit") || l.hasPrefix("--delete")
                                || l.hasPrefix("--move") || l.hasPrefix("--copy")
                        }
                        return true
                    }
                    guard !mutating else { return nil }
                case "tag":
                    guard tokens.dropFirst(2).allSatisfy({ $0 == "-l" || $0 == "--list" }) else { return nil }
                default:
                    return nil
                }
                if !isInsideWorkspace(currentDir) {
                    allPathsInsideWorkspace = false
                }
                for arg in tokens.dropFirst(2) {
                    checkArgPathBoundary(arg)
                }
                nonControlSegments.append(tokens)
                continue
            }

            if bin == "find" {
                let unsafeFindFlags: Set<String> = [
                    "-exec", "-execdir", "-ok", "-okdir", "-delete",
                    "-fls", "-fprint", "-fprint0", "-fprintf",
                ]
                guard !tokens.dropFirst().contains(where: { unsafeFindFlags.contains($0.lowercased()) }) else {
                    return nil
                }
                if !isInsideWorkspace(currentDir) {
                    allPathsInsideWorkspace = false
                }
                var idx = 1
                var sawExpression = false
                while idx < tokens.count {
                    let tok = tokens[idx]
                    if !sawExpression {
                        if tok.hasPrefix("-") || tok == "!" {
                            sawExpression = true
                        } else {
                            checkArgPathBoundary(tok)
                            idx += 1
                            continue
                        }
                    }
                    if tok == "-newer" || tok == "-samefile" || tok == "-anewer" || tok == "-cnewer" {
                        if idx + 1 < tokens.count {
                            checkArgPathBoundary(tokens[idx + 1])
                            idx += 2
                            continue
                        }
                    }
                    idx += 1
                }
                nonControlSegments.append(tokens)
                continue
            }

            if compoundReadOnlyBins.contains(bin) {
                if bin == "sort" && tokens.dropFirst().contains(where: { $0 == "-o" || $0.hasPrefix("-o") || $0.hasPrefix("--output") }) {
                    return nil
                }
                if bin == "rg" && tokens.dropFirst().contains(where: { $0 == "--pre" || $0.hasPrefix("--pre=") }) {
                    return nil
                }
                for arg in tokens.dropFirst() {
                    checkArgPathBoundary(arg)
                }
                nonControlSegments.append(tokens)
                continue
            }

            return nil
        }

        guard !nonControlSegments.isEmpty else { return nil }
        let single = nonControlSegments.count == 1 ? nonControlSegments[0].map(expandTilde) : nil
        return CompoundReadOnlyAnalysis(
            allPathsInsideWorkspace: allPathsInsideWorkspace,
            singleCommandTokens: single
        )
    }

    static func plan(
        call: ParsedToolCall,
        in workspace: WorkspaceScope,
        defaultTimeoutSeconds: Int = WorkspaceRunner.defaultTimeoutSeconds
    ) throws -> PlannedCommand {
        guard workspace.writable else {
            throw RunError("Working folder '\(workspace.displayName)' is read-only. Reconnect it writable to run commands.")
        }
        guard case .object(let obj) = call.arguments,
              case .string(let rawCmd) = obj["command"] else {
            throw RunError("Missing required 'command' argument.")
        }
        let command = rawCmd.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty else {
            throw RunError("'command' cannot be empty.")
        }
        guard !command.unicodeScalars.contains("\0") else {
            throw RunError("Command cannot contain NUL bytes.")
        }
        guard command.count <= 16_000 else {
            throw RunError("Command is too long (max 16,000 characters). Save it as a file and run the file.")
        }
        let purpose: String? = {
            if case .string(let p) = obj["purpose"] {
                let clean = p.trimmingCharacters(in: .whitespacesAndNewlines)
                return clean.isEmpty ? nil : String(clean.prefix(80))
            }
            return nil
        }()
        let fallbackTimeout = max(1, min(maxTimeoutSeconds, defaultTimeoutSeconds))
        let rawTimeout: Int = {
            if case .number(let n) = obj["timeout_seconds"], n.isFinite {
                let clamped = min(Double(maxTimeoutSeconds), max(1.0, n.rounded()))
                return Int(clamped)
            }
            if case .rawNumber(let s) = obj["timeout_seconds"], let d = Double(s), d.isFinite {
                let clamped = min(Double(maxTimeoutSeconds), max(1.0, d.rounded()))
                return Int(clamped)
            }
            return fallbackTimeout
        }()
        let timeout = max(1, min(maxTimeoutSeconds, rawTimeout))

        let workdir: String? = try {
            guard case .string(let rawDir) = obj["workdir"] else { return nil }
            let clean = rawDir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != "." else { return nil }
            let resolved = try workspace.resolve(clean)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), isDir.boolValue else {
                throw RunError("workdir '\(clean)' does not exist or is not a directory.")
            }
            return workspace.relativePath(for: resolved)
        }()
        let safety = isDangerousCommand(command)
        let strictArgv = parseStrictDirectArgv(command)
        let directReadOnlySafe = strictArgv.map(isReadOnlySafeCommand) == true
        let initialDirURL: URL = {
            if let wd = workdir, let resolved = try? workspace.resolve(wd) {
                return resolved
            }
            return workspace.rootURL
        }()
        let compoundReadOnly: CompoundReadOnlyAnalysis? = directReadOnlySafe
            ? nil
            : analyzeCompoundReadOnly(command, workspaceRoot: workspace.rootURL, initialDirectory: initialDirURL)
        let readOnlySafe = directReadOnlySafe || (compoundReadOnly?.allPathsInsideWorkspace == true)
        let outsideReadOnly = !readOnlySafe && (compoundReadOnly != nil)
        let useShell = (strictArgv == nil) || (safety.dangerous && !directReadOnlySafe)
        let forcePrompt = readOnlySafe ? false : (outsideReadOnly ? false : safety.dangerous)
        let shellScope: String? = forcePrompt ? sessionGrantShellScope(for: command) : nil
        let scope = outsideReadOnly ? "run:read-only" : (shellScope ?? canonicalScopePrefix(for: command))
        let matchTokens: [String] = {
            if outsideReadOnly {
                return compoundReadOnly?.singleCommandTokens ?? ["read-only"]
            }
            return !safety.dangerous ? (strictArgv ?? []) : []
        }()
        let allowSessionGrant = !forcePrompt || (shellScope != nil)
        let warnings: [String] = {
            if readOnlySafe { return [] }
            if outsideReadOnly {
                return ["Reads files outside \(workspace.displayName). Confirm once or allow read-only commands."]
            }
            return safety.reason.map { [$0] } ?? []
        }()

        return PlannedCommand(
            command: command,
            workdir: workdir,
            directArgv: useShell ? nil : strictArgv,
            useShell: useShell,
            purpose: purpose,
            timeoutSeconds: timeout,
            scopePrefix: scope,
            matchTokens: matchTokens,
            forcePrompt: forcePrompt,
            allowSessionGrant: allowSessionGrant,
            isReadOnlySafe: readOnlySafe,
            warningLines: warnings,
            workspaceName: workspace.displayName
        )
    }

    // MARK: - Sandboxed Execution (Direct Exec + Process-Group Isolation)

    static func execute(
        plan: PlannedCommand,
        in workspace: WorkspaceScope,
        callName: String = toolName,
        maxOutputBytes: Int? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        let runCwd: URL = {
            if let wd = plan.workdir, let resolved = try? workspace.resolve(wd) {
                return resolved
            }
            return workspace.rootURL
        }()
        let run = runProcess(
            plan: plan,
            cwd: runCwd,
            timeoutSeconds: plan.timeoutSeconds,
            isCancelled: isCancelled
        )
        let elapsedMs = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
        let (condensed, truncated) = condenseOutput(run.rawOutput, exitCode: run.exitCode, wholeChars: maxOutputBytes ?? 0)

        struct RunPayload: Encodable {
            let command: String
            let exitCode: Int32
            let timedOut: Bool
            let cancelled: Bool
            let elapsedMs: Int
            let truncated: Bool
            let output: String
            let hint: String?
        }
        let recoveryHint: String? = {
            if run.timedOut {
                let outputNote = condensed.isEmpty ? " No output was flushed before timeout." : " Partial output captured above."
                return "Command timed out after \(plan.timeoutSeconds)s and was terminated.\(outputNote) Retry with a narrower test filter, higher timeout_seconds (up to \(maxTimeoutSeconds)), or avoid long-running watch/server commands."
            }
            if run.exitCode == 127 {
                return "Command not found on PATH. Verify the executable name or installed toolchain before retrying."
            }
            if run.exitCode != 0 && truncated {
                return "Output condensed to key error lines and tail. Read the cited file/line with workspace_read_file."
            }
            if truncated, maxOutputBytes != nil {
                return "The output was too long, so its middle is missing where it says NOT SHOWN. You haven't seen those lines. If they can matter, read them in smaller parts before you go on, for example one file at a time."
            }
            if run.exitCode == 0 && !run.cancelled && condensed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let cmdLow = plan.command.lowercased()
                let isScript = cmdLow.contains("python") || cmdLow.contains("node ") || cmdLow.contains("swift ")
                return isScript
                    ? "Exited 0 with no output (stdout/stderr empty). Verify print statements or read files directly with workspace_read_file."
                    : "Exited 0 with no output."
            }
            return nil
        }()
        let payloadObj = RunPayload(
            // The model wrote the command itself, so a long script doesn't have to fill the window twice.
            command: plan.command.count > 300 ? plan.command.prefix(200) + " [...]" : plan.command,
            exitCode: run.exitCode,
            timedOut: run.timedOut,
            cancelled: run.cancelled,
            elapsedMs: Int(elapsedMs.rounded()),
            truncated: truncated,
            output: condensed,
            hint: recoveryHint
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload = (try? enc.encode(payloadObj)).flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"error":"Could not encode command output."}"#

        let shortCmd = plan.command.count > 44 ? String(plan.command.prefix(41)) + "..." : plan.command
        let summary: String = {
            if run.cancelled {
                return "\(shortCmd) stopped"
            }
            if run.timedOut {
                return "\(shortCmd) timed out after \(plan.timeoutSeconds)s"
            }
            if run.exitCode == 0 {
                return "\(shortCmd) passed"
            }
            return "\(shortCmd) exited \(run.exitCode)"
        }()

        return ToolExecutionResult(
            toolName: callName,
            specialistID: callName,
            summary: summary,
            jsonPayload: payload,
            elapsedMs: elapsedMs,
            isError: run.timedOut || run.cancelled || run.exitCode != 0
        )
    }

    /// Strips parent API keys and cloud credentials before spawning workspace child commands.
    static func sanitizedChildEnvironment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        let secretPrefixes = [
            "DESERT_ANT_", "DESERTANT_API", "TAVILY_", "OPENAI_", "ANTHROPIC_",
            "AWS_", "HF_", "HUGGINGFACE_", "STRIPE_", "SLACK_", "CLOUDFLARE_",
            "DIGITALOCEAN_", "GEMINI_", "GOOGLE_API_", "AZURE_", "GCP_",
        ]
        let secretExact: Set<String> = [
            "GITHUB_TOKEN", "GH_TOKEN", "NPM_TOKEN", "PYPI_TOKEN", "CARGO_REGISTRY_TOKEN",
            "DOCKER_PASSWORD", "KUBECONFIG_TOKEN",
        ]
        var env: [String: String] = [:]
        env.reserveCapacity(base.count + 4)
        for (key, value) in base {
            let upper = key.uppercased()
            if secretExact.contains(upper) || secretPrefixes.contains(where: { upper.hasPrefix($0) }) {
                continue
            }
            env[key] = value
        }
        env["CI"] = "true"
        env["TERM"] = "dumb"
        env["NO_COLOR"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"
        #if os(Windows)
        // Python on Windows otherwise reads and writes text in an old code page.
        env["PYTHONUTF8"] = env["PYTHONUTF8"] ?? "1"
        #endif
        return env
    }

    private static func runProcess(
        plan: PlannedCommand,
        cwd: URL,
        timeoutSeconds: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> (exitCode: Int32, timedOut: Bool, cancelled: Bool, rawOutput: String) {
        let env = sanitizedChildEnvironment()

        #if !os(Windows)
        let execPath: String
        let argv: [String]
        if let direct = plan.directArgv, !plan.useShell, let first = direct.first {
            guard let resolved = SearchPath.find(first, in: env["PATH"] ?? "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin") else {
                return (127, false, false, "Command not found on PATH: \(first)")
            }
            execPath = resolved
            argv = direct
        } else if FileManager.default.isExecutableFile(atPath: "/bin/bash") {
            execPath = "/bin/bash"
            argv = ["bash", "-o", "pipefail", "-c", plan.command]
        } else {
            execPath = "/bin/sh"
            argv = ["sh", "-c", plan.command]
        }
        #if canImport(Darwin) || canImport(Glibc)
        return runPOSIXSpawn(
            executable: execPath,
            argv: argv,
            cwd: cwd.path,
            env: env,
            timeoutSeconds: timeoutSeconds,
            isCancelled: isCancelled
        )
        #else
        return runFallbackProcess(
            executable: execPath,
            argv: argv,
            cwd: cwd.path,
            env: env,
            timeoutSeconds: timeoutSeconds,
            isCancelled: isCancelled
        )
        #endif
        #else
        return runWindowsProcess(plan: plan, cwd: cwd, env: env, timeoutSeconds: timeoutSeconds, isCancelled: isCancelled)
        #endif
    }

    #if canImport(Darwin) || canImport(Glibc)
    /// Uses `posix_spawn` with `POSIX_SPAWN_SETPGROUP` (pgroup = 0 -> pid == pgid) and
    /// non-blocking `poll` + `read` on a raw pipe fd so:
    /// 1. Timeout or Esc kills the ENTIRE process tree (`kill(-pid, ...)`).
    /// 2. Zero Foundation `FileHandle`/`Process` captures across `@Sendable` closures (Swift 6 safe).
    /// 3. Zero FD use-after-close races on failure or timeout.
    /// 4. A command that leaves a background process behind returns when its shell ends. On Linux,
    ///    `Process` reports the shell as running until the background process ends too.
    private static func runPOSIXSpawn(
        executable: String,
        argv: [String],
        cwd: String,
        env: [String: String],
        timeoutSeconds: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> (exitCode: Int32, timedOut: Bool, cancelled: Bool, rawOutput: String) {
        var pipeFds: [Int32] = [-1, -1]
        guard pipe(&pipeFds) == 0 else {
            return (127, false, false, "Could not create pipe (errno \(errno)).")
        }
        let readFd = pipeFds[0]
        let writeFd = pipeFds[1]
        let devNull = open("/dev/null", O_RDONLY)

        // Make read end non-blocking and close-on-exec.
        _ = fcntl(readFd, F_SETFL, fcntl(readFd, F_GETFL, 0) | O_NONBLOCK)
        _ = fcntl(readFd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(writeFd, F_SETFD, FD_CLOEXEC)
        if devNull >= 0 { _ = fcntl(devNull, F_SETFD, FD_CLOEXEC) }

        #if canImport(Darwin)
        var fileActions: posix_spawn_file_actions_t? = nil
        var attrs: posix_spawnattr_t? = nil
        #else
        var fileActions = posix_spawn_file_actions_t()
        var attrs = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if devNull >= 0 {
            posix_spawn_file_actions_adddup2(&fileActions, devNull, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, devNull)
        }
        posix_spawn_file_actions_adddup2(&fileActions, writeFd, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, writeFd, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, readFd)
        posix_spawn_file_actions_addclose(&fileActions, writeFd)
        #if canImport(Darwin)
        let chdirErr = posix_spawn_file_actions_addchdir_np(&fileActions, cwd)
        #else
        let chdirErr = desertant_spawn_chdir(&fileActions, cwd)
        #endif
        guard chdirErr == 0 else {
            _ = close(readFd)
            _ = close(writeFd)
            if devNull >= 0 { _ = close(devNull) }
            let msg = String(cString: strerror(chdirErr))
            return (127, false, false, "Could not set working directory '\(cwd)': \(msg)")
        }

        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attrs, 0)

        let cArgs: [UnsafeMutablePointer<CChar>?] = argv.map { strdup($0) } + [nil]
        let cEnv: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            for p in cArgs where p != nil { free(p) }
            for p in cEnv where p != nil { free(p) }
        }

        var childPid: pid_t = 0
        let spawnErr = posix_spawn(&childPid, executable, &fileActions, &attrs, cArgs, cEnv)
        _ = close(writeFd)
        if devNull >= 0 { _ = close(devNull) }
        guard spawnErr == 0, childPid > 0 else {
            _ = close(readFd)
            let msg = String(cString: strerror(spawnErr))
            return (127, false, false, "Could not launch '\(executable)': \(msg)")
        }

        var captured = Data()
        var capped = false
        var readEOF = false
        var childExited = false
        var waitStatus: Int32 = 0
        var timedOut = false
        var cancelled = false
        var buf = [UInt8](repeating: 0, count: 8192)
        let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(timeoutSeconds)

        func drainPipe() {
            while !readEOF {
                let n = read(readFd, &buf, buf.count)
                if n > 0 {
                    if captured.count < maxCapturedBytes {
                        let remaining = maxCapturedBytes - captured.count
                        captured.append(contentsOf: buf[0..<min(n, remaining)])
                        if n > remaining { capped = true }
                    } else {
                        capped = true
                    }
                } else if n == 0 {
                    readEOF = true
                } else if errno == EAGAIN || errno == EWOULDBLOCK {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    readEOF = true
                }
            }
        }

        var outputDeadline = TimeInterval.infinity
        while !(childExited && readEOF) && ProcessInfo.processInfo.systemUptime < outputDeadline {
            if !childExited {
                let waited = waitpid(childPid, &waitStatus, WNOHANG)
                if waited == childPid {
                    childExited = true
                } else if waited < 0 && errno == ECHILD {
                    childExited = true
                }
                // A background process can keep the output open for as long as it lives.
                if childExited { outputDeadline = ProcessInfo.processInfo.systemUptime + 1 }
            }

            let cancelledNow = isCancelled()
            if !childExited && (cancelledNow || ProcessInfo.processInfo.systemUptime >= deadline) {
                if cancelledNow {
                    cancelled = true
                } else {
                    timedOut = true
                }
                _ = kill(-childPid, SIGTERM)
                let graceSeconds = cancelledNow ? 0.8 : 1.5
                let killDeadline = ProcessInfo.processInfo.systemUptime + graceSeconds
                while ProcessInfo.processInfo.systemUptime < killDeadline {
                    drainPipe()
                    if waitpid(childPid, &waitStatus, WNOHANG) == childPid {
                        childExited = true
                        break
                    }
                    usleep(50_000)
                }
                if !childExited {
                    _ = kill(-childPid, SIGKILL)
                    while true {
                        let r = waitpid(childPid, &waitStatus, 0)
                        if r == childPid || (r < 0 && errno != EINTR) { break }
                    }
                    childExited = true
                }
                drainPipe()
                break
            }

            if !readEOF {
                var pfd = pollfd(fd: readFd, events: Int16(POLLIN | POLLHUP), revents: 0)
                _ = poll(&pfd, 1, 80)
                drainPipe()
            } else if !childExited {
                usleep(50_000)
            }
        }

        _ = close(readFd)

        let safeBytes = capped ? WorkspaceScope.trimIncompleteUTF8Tail(captured) : captured
        var text = String(data: safeBytes, encoding: .utf8) ?? String(decoding: safeBytes, as: UTF8.self)
        if capped {
            text += "\n...(output capped at 256KB)..."
        }
        let exitCode: Int32
        if cancelled {
            exitCode = 130
        } else if timedOut {
            exitCode = 124
        } else if (waitStatus & 0x7f) == 0 {
            exitCode = (waitStatus >> 8) & 0xff
        } else {
            exitCode = 128 + (waitStatus & 0x7f)
        }
        return (exitCode, timedOut, cancelled, text)
    }
    #endif

    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        private var capped = false
        private let maxBytes: Int

        init(maxBytes: Int) { self.maxBytes = maxBytes }

        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            if data.count < maxBytes {
                let remaining = maxBytes - data.count
                if chunk.count <= remaining {
                    data.append(chunk)
                } else {
                    data.append(chunk.prefix(remaining))
                    capped = true
                }
            } else {
                capped = true
            }
        }

        func snapshot() -> (data: Data, capped: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (data, capped)
        }
    }

    private static func runFallbackProcess(
        executable: String,
        argv: [String],
        cwd: String,
        env: [String: String],
        timeoutSeconds: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> (exitCode: Int32, timedOut: Bool, cancelled: Bool, rawOutput: String) {
        let proc = Process()
        proc.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = Array(argv.dropFirst())
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return (127, false, false, "Could not launch '\(executable)': \(error.localizedDescription)")
        }
        try? pipe.fileHandleForWriting.close()

        // Drain stdout/stderr concurrently to EOF so children producing > 64KB (Linux) / 4KB (Windows) never deadlock.
        let readHandle = pipe.fileHandleForReading
        let collector = OutputCollector(maxBytes: maxCapturedBytes)
        let drainDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = (try? readHandle.read(upToCount: 8192)) ?? Data()
                if chunk.isEmpty { break }
                collector.append(chunk)
            }
            try? readHandle.close()
            drainDone.signal()
        }

        let deadline = ProcessInfo.processInfo.systemUptime + TimeInterval(timeoutSeconds)
        var timedOut = false
        var cancelled = false
        while proc.isRunning {
            if isCancelled() {
                cancelled = true
                stop(proc)
                break
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                timedOut = true
                stop(proc)
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        if timedOut || cancelled {
            let killDeadline = ProcessInfo.processInfo.systemUptime + 1.5
            while proc.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline {
                Thread.sleep(forTimeInterval: 0.05)
            }
            #if !os(Windows)
            if proc.isRunning {
                _ = kill(proc.processIdentifier, SIGKILL)
            }
            #endif
        }
        proc.waitUntilExit()
        _ = drainDone.wait(timeout: .now() + .seconds(2))

        let snap = collector.snapshot()
        let safeBytes = snap.capped ? WorkspaceScope.trimIncompleteUTF8Tail(snap.data) : snap.data
        var text = String(data: safeBytes, encoding: .utf8) ?? String(decoding: safeBytes, as: UTF8.self)
        if snap.capped {
            text += "\n...(output capped at 256KB)..."
        }
        let code: Int32 = cancelled ? 130 : (timedOut ? 124 : proc.terminationStatus)
        return (code, timedOut, cancelled, text)
    }

    /// On Windows a shell doesn't take the programs that it started with it.
    private static func stop(_ process: Process) {
        #if os(Windows)
        let killer = Process()
        let sysRoot = ProcessInfo.processInfo.environment.first { $0.key.uppercased() == "SYSTEMROOT" }?.value ?? "C:\\Windows"
        killer.executableURL = URL(fileURLWithPath: sysRoot + "\\System32\\taskkill.exe")
        killer.arguments = ["/T", "/F", "/PID", String(process.processIdentifier)]
        (killer.standardInput, killer.standardOutput, killer.standardError) = (FileHandle.nullDevice, FileHandle.nullDevice, FileHandle.nullDevice)
        if (try? killer.run()) != nil { killer.waitUntilExit() }
        #endif
        if process.isRunning { process.terminate() }
    }

    #if os(Windows)
    private static func runWindowsProcess(
        plan: PlannedCommand,
        cwd: URL,
        env: [String: String],
        timeoutSeconds: Int,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> (exitCode: Int32, timedOut: Bool, cancelled: Bool, rawOutput: String) {
        let comspec = env.first(where: { $0.key.caseInsensitiveCompare("ComSpec") == .orderedSame })?.value
            ?? "C:\\Windows\\System32\\cmd.exe"
        let exec: String
        let argv: [String]
        if let bash = WindowsShell.bash {
            exec = bash
            argv = [bash, "-c", WindowsShell.prelude + plan.command]
        } else if let direct = plan.directArgv, !plan.useShell, let first = direct.first {
            guard let resolved = SearchPath.find(first) else {
                return (127, false, false, "Command not found on PATH: \(first)")
            }
            exec = resolved
            argv = direct
        } else {
            exec = comspec
            argv = [comspec, "/c", plan.command]
        }
        return runFallbackProcess(executable: exec, argv: argv, cwd: cwd.path, env: env, timeoutSeconds: timeoutSeconds, isCancelled: isCancelled)
    }
    #endif

    // MARK: - Error-First Output Condensation (Small-Model Friendly)

    /// Condenses long command output so smaller models immediately see failure lines and tail
    /// without burning context on hundreds of passing build/test lines.
    /// Output of up to `wholeChars` stays whole. Longer output of a command that worked gets that much room too,
    /// and longer output of one that failed is condensed to `maxChars`.
    static func condenseOutput(
        _ raw: String,
        exitCode: Int32,
        maxChars: Int = maxCondensedChars,
        wholeChars: Int = 0
    ) -> (text: String, truncated: Bool) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let whole = max(128, maxChars, min(maxWholeChars, wholeChars))
        guard trimmed.count > whole else { return (trimmed, false) }
        let safeMax = exitCode == 0 ? whole : max(128, maxChars)

        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if exitCode != 0 {
            let errorMarkers = [
                "error:", "error[", "fatal:", "failed", "fail ", "assertion", "exception",
                "traceback", "panic:", "✗", "xctassert", "undefined symbol", "cannot find",
            ]
            var highlights: [String] = []
            var seenIdx: Set<Int> = []
            for (idx, line) in lines.enumerated() {
                let lower = line.lowercased()
                if errorMarkers.contains(where: { lower.contains($0) }) {
                    let lo = max(0, idx - 1)
                    let hi = min(lines.count - 1, idx + 2)
                    for k in lo...hi where seenIdx.insert(k).inserted {
                        highlights.append(lines[k])
                    }
                }
                if highlights.count >= 80 { break }
            }
            if !highlights.isEmpty {
                let tailCount = min(40, lines.count)
                let tail = lines.suffix(tailCount).joined(separator: "\n")
                let combined = "Key error lines:\n" + highlights.joined(separator: "\n") + "\n\nTail:\n" + tail
                if combined.count <= safeMax {
                    return (combined, true)
                }
                return (String(combined.prefix(max(64, safeMax - 24))) + "\n...(truncated)...", true)
            }
        }

        let reserve = 48
        let usable = max(64, safeMax - reserve)
        let headBudget = max(32, Int(Double(usable) * 0.35))
        let tailBudget = max(32, usable - headBudget)
        guard wholeChars > 0 else {
            let head = trimmed.prefix(headBudget)
            let tail = trimmed.suffix(tailBudget)
            let omitted = max(0, trimmed.count - headBudget - tailBudget)
            return ("\(head)\n...(\(omitted) chars omitted)...\n\(tail)", true)
        }

        // Whole lines on both sides, and the line numbers of what is missing, so the model can ask for them.
        var first = 0, used = 0
        while first < lines.count, used + lines[first].count + 1 <= headBudget { used += lines[first].count + 1; first += 1 }
        var last = lines.count, usedTail = 0
        while last > first, usedTail + lines[last - 1].count + 1 <= tailBudget { usedTail += lines[last - 1].count + 1; last -= 1 }
        guard first > 0 || last < lines.count, last > first else {
            let omitted = max(0, trimmed.count - headBudget - tailBudget)
            return ("\(trimmed.prefix(headBudget))\n[NOT SHOWN: \(omitted) characters]\n\(trimmed.suffix(tailBudget))", true)
        }
        let gap = "[NOT SHOWN: lines \(first + 1)-\(last) of \(lines.count)]"
        return ((lines[..<first] + [gap] + lines[last...]).joined(separator: "\n"), true)
    }

    /// Thread-safe, bounded, single-use plan store for Web Chat `workspace_run` approvals.
    final class PlanStore: @unchecked Sendable {
        struct Entry: Sendable {
            let id: String
            let plan: PlannedCommand
            let workspacePath: String
            let createdAt: Date
        }

        private let lock = NSLock()
        private var entries: [String: Entry] = [:]
        private let ttlSeconds: TimeInterval = 600
        private let maxEntries = 64

        func store(_ plan: PlannedCommand, workspace: WorkspaceScope) -> Entry {
            let id = "cmd_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased())"
            let entry = Entry(id: id, plan: plan, workspacePath: workspace.rootURL.path, createdAt: Date())
            lock.withLock {
                pruneExpiredLocked()
                if entries.count >= maxEntries,
                   let oldestKey = entries.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                    entries.removeValue(forKey: oldestKey)
                }
                entries[id] = entry
            }
            return entry
        }

        func take(_ id: String, expectedWorkspacePath: String) -> PlannedCommand? {
            lock.withLock {
                pruneExpiredLocked()
                guard let entry = entries[id],
                      entry.workspacePath == expectedWorkspacePath else {
                    return nil
                }
                entries.removeValue(forKey: id)
                return entry.plan
            }
        }

        func discard(_ id: String) {
            lock.withLock { _ = entries.removeValue(forKey: id) }
        }

        func clear() {
            lock.withLock { entries.removeAll() }
        }

        private func pruneExpiredLocked() {
            let cutoff = Date().addingTimeInterval(-ttlSeconds)
            entries = entries.filter { $0.value.createdAt >= cutoff }
        }
    }
}
