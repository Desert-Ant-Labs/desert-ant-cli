import Foundation
import LLM

/// Open CLI filesystem helpers for private temporary folders, safe workspace file restoration,
/// and `<context-ledger>` extraction/rendering.
enum WorkspaceTempStaging {
    /// Respects `TMPDIR` when set. On macOS, `FileManager.default.temporaryDirectory` ignores
    /// `TMPDIR` and returns `/var/folders/...`, which fails inside sandboxes that isolate `TMPDIR`.
    static func tempDirectory() -> URL {
        if let envTmp = ProcessInfo.processInfo.environment["TMPDIR"], !envTmp.isEmpty {
            let url = URL(fileURLWithPath: envTmp, isDirectory: true)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
        }
        return FileManager.default.temporaryDirectory
    }

    /// Creates a `0o700` private temporary directory inside `tempDirectory()`.
    static func createPrivateTempFolder(prefix: String) -> URL? {
        let folder = tempDirectory().appendingPathComponent("\(prefix)\(UUID().uuidString.prefix(8))", isDirectory: true)
        #if os(Windows)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else {
            return nil
        }
        #else
        guard (try? FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )) != nil else {
            return nil
        }
        #endif
        return folder
    }

    /// Writes UTF-8 text atomically to a file inside a staged temporary folder.
    static func writeTempFile(in folder: URL, name: String, content: String) -> URL? {
        let file = folder.appendingPathComponent(name)
        guard (try? content.write(to: file, atomically: true, encoding: .utf8)) != nil else { return nil }
        return file
    }

    /// Removes a previously staged temporary folder.
    static func removeTempFolder(_ folder: URL?) {
        guard let folder else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Restores workspace files to prior bytes through `WorkspaceScope` containment and atomic
    /// writes, recording every file in `WorkspaceEditHistory` first.
    static func restoreFiles(
        _ restorations: [(relativePath: String, before: Data, current: Data?)],
        in root: URL,
        workspace: WorkspaceScope? = nil,
        history: WorkspaceEditHistory?,
        toolName: String,
        summary: String
    ) -> Bool {
        guard !restorations.isEmpty else { return false }
        guard let scope = workspace ?? (try? WorkspaceScope(directory: root.path, writable: true)) else {
            return false
        }
        var planned: [(relativePath: String, url: URL, before: Data, current: Data?)] = []
        for item in restorations {
            guard !WorkspaceSnapshot.isSymbolicLink(at: root.appendingPathComponent(item.relativePath).path),
                  let resolved = try? scope.resolveForWrite(item.relativePath) else {
                return false
            }
            planned.append((item.relativePath, resolved, item.before, item.current))
        }
        var written: [(url: URL, previous: Data?)] = []
        for item in planned {
            let previous = try? Data(contentsOf: item.url)
            do {
                try FileManager.default.createDirectory(
                    at: item.url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try WorkspaceScope.writeAtomically(item.before, to: item.url)
                written.append((item.url, previous))
            } catch {
                for entry in written.reversed() {
                    if let prev = entry.previous {
                        try? WorkspaceScope.writeAtomically(prev, to: entry.url)
                    } else {
                        try? FileManager.default.removeItem(at: entry.url)
                    }
                }
                return false
            }
        }
        for item in planned {
            let changes = item.current.map {
                WorkspaceDiff.previewEdit(
                    before: String(decoding: $0, as: UTF8.self),
                    after: String(decoding: item.before, as: UTF8.self)
                )
            }
            history?.recordDirect(
                url: item.url,
                relativePath: item.relativePath,
                toolName: toolName,
                summary: summary,
                existedBefore: item.current != nil,
                beforeBytes: item.current,
                afterBytes: item.before,
                addedLines: changes?.added ?? 0,
                removedLines: changes?.removed ?? 0
            )
        }
        return true
    }
}

extension LocalContextEngine {
    /// Parses a JSON tool-result payload, tolerating trailing `[artifact:...]` or `[notice:...]` lines.
    static func parseToolResultJSON(_ body: String) -> [String: Any]? {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let data = trimmed.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return obj
        }
        let lines = trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var end = lines.count
        while end > 0 {
            let line = lines[end - 1].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("[artifact:") || line.hasPrefix("[notice:") {
                end -= 1
            } else {
                break
            }
        }
        guard end > 0, end < lines.count else { return nil }
        let stripped = lines[..<end].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = stripped.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return obj
    }
}

extension HarnessEngine.FoldLedger {
    /// Working-set ledger extraction for `compactDeterministic130` and `ServeContextAPI`.
    static func extract(
        from messages: [LLMMessage],
        previousSummary: String? = nil,
        previousReadFiles: [String] = [],
        previousModifiedFiles: [String] = [],
        artifactEntries: [ContextArtifactStore.Entry] = [],
        activeRequestOverride: String? = nil
    ) -> HarnessEngine.FoldLedger {
        var fileOps = ChatCompaction.FileOperations()
        fileOps.merge(readFiles: previousReadFiles, modifiedFiles: previousModifiedFiles)

        var commands: [HarnessEngine.FoldCommandRecord] = []
        var turnNotes: [HarnessEngine.FoldTurnNote] = []
        var latestUserPrompt: String? = nil
        var pendingUser: String? = nil
        var pendingAssistantParts: [String] = []

        let artifactRegex = try? NSRegularExpression(pattern: #"\[artifact:(a\d{1,6})\b[^\]]*\]"#)
        var referencedArtifacts: [String] = []
        var seenArtifacts: Set<String> = []
        var seenTurnKeys: Set<String> = []
        var seenCommandKeys: Set<String> = []

        func clipOneLine(_ text: String, maxChars: Int) -> String {
            let single = text
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard single.count > maxChars else { return single }
            return String(single.prefix(max(0, maxChars - 3))) + "..."
        }

        func summarizeToolOutcome(_ body: String) -> String {
            let inner: String = {
                if let open = body.range(of: ">"), let close = body.range(of: "</tool_response>", options: .backwards), open.upperBound < close.lowerBound {
                    return String(body[open.upperBound..<close.lowerBound])
                }
                return body
            }()
            if let obj = LocalContextEngine.parseToolResultJSON(inner) {
                if let exit = obj["exitCode"] as? Int {
                    return exit == 0 ? "ok" : "exit \(exit)"
                }
                if let err = obj["error"] as? String, !err.isEmpty {
                    return "error: \(clipOneLine(err, maxChars: 60))"
                }
            }
            return inner.contains("\"error\"") ? "error" : "ok"
        }

        func scanArtifactHandles(in text: String) {
            guard let regex = artifactRegex else { return }
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let full = ns.substring(with: m.range)
                let id = ns.substring(with: m.range(at: 1))
                if seenArtifacts.insert(id).inserted {
                    referencedArtifacts.append(full)
                }
            }
        }

        func mergePriorLedgerText(_ text: String) {
            guard text.contains("<context-ledger>") else { return }
            let parsed = parsePriorLedger(from: text)
            fileOps.merge(readFiles: parsed.filesRead, modifiedFiles: parsed.filesModified)
            for note in parsed.earlierTurns {
                let key = note.user + "\u{0}" + note.assistant
                if seenTurnKeys.insert(key).inserted { turnNotes.append(note) }
            }
            for cmd in parsed.recentCommands {
                let key = cmd.command + "\u{0}" + cmd.outcome
                if seenCommandKeys.insert(key).inserted { commands.append(cmd) }
            }
            for handle in parsed.artifacts { scanArtifactHandles(in: handle) }
            if latestUserPrompt == nil, let prevActive = parsed.activeRequest, !prevActive.isEmpty {
                latestUserPrompt = prevActive
            }
        }

        if let prev = previousSummary {
            mergePriorLedgerText(prev)
        }

        func flushPendingTurn() {
            defer {
                pendingUser = nil
                pendingAssistantParts.removeAll()
            }
            guard let u = pendingUser else { return }
            let a = pendingAssistantParts
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let note = HarnessEngine.FoldTurnNote(
                user: clipOneLine(u, maxChars: 180),
                assistant: clipOneLine(a.isEmpty ? "(tool steps completed)" : a, maxChars: 220)
            )
            let key = note.user + "\u{0}" + note.assistant
            if seenTurnKeys.insert(key).inserted { turnNotes.append(note) }
        }

        for msg in messages {
            switch msg.role {
            case .system:
                continue
            case .user:
                scanArtifactHandles(in: msg.content)
                if ChatCompaction.isToolResponseMessage(msg) {
                    if let last = commands.last, last.outcome == "ran" {
                        commands[commands.count - 1] = HarnessEngine.FoldCommandRecord(
                            command: last.command,
                            outcome: summarizeToolOutcome(msg.content)
                        )
                    }
                    continue
                }
                if msg.content.contains("<context-ledger>") {
                    flushPendingTurn()
                    mergePriorLedgerText(msg.content)
                    continue
                }
                if msg.content.contains("<conversation-summary>") {
                    flushPendingTurn()
                    continue
                }
                flushPendingTurn()
                let cleaned = msg.content.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty {
                    pendingUser = cleaned
                    latestUserPrompt = cleaned
                }
            case .assistant:
                let stripped = ThinkStreamFilter.stripThinkBlocks(msg.content)
                let parsed = ServeToolCodec.parseToolCalls(from: stripped)
                for call in parsed.toolCalls {
                    fileOps.recordToolCall(name: call.name, arguments: call.arguments)
                    if case .object(let map) = call.arguments {
                        if call.name == "workspace_run", case .string(let cmd)? = map["command"] {
                            commands.append(HarnessEngine.FoldCommandRecord(command: clipOneLine(cmd, maxChars: 120), outcome: "ran"))
                        } else if call.name == "workspace_git", case .string(let act)? = map["action"] {
                            commands.append(HarnessEngine.FoldCommandRecord(command: "git \(act)", outcome: "ran"))
                        }
                    }
                }
                let visible = ServeToolCodec.stripFramingTokens(from: parsed.content)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let isSyntheticAck = visible == Self.ledgerAckText
                    || (visible.contains("I have the prior context") && visible.count < 160)
                if !visible.isEmpty && !isSyntheticAck {
                    pendingAssistantParts.append(visible)
                }
            }
        }
        flushPendingTurn()

        for entry in artifactEntries {
            if seenArtifacts.insert(entry.id).inserted {
                referencedArtifacts.append(ContextArtifactStore.handleString(for: entry))
            }
        }

        let lists = fileOps.computeLists()
        let active = activeRequestOverride?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedActive: String? = (active?.isEmpty == false)
            ? clipOneLine(active!, maxChars: 320)
            : latestUserPrompt.map { clipOneLine($0, maxChars: 320) }

        return HarnessEngine.FoldLedger(
            activeRequest: resolvedActive,
            filesRead: Array(lists.readFiles.prefix(24)),
            filesModified: Array(lists.modifiedFiles.prefix(24)),
            recentCommands: Array(commands.suffix(8)),
            artifacts: Array(referencedArtifacts.suffix(12)),
            earlierTurns: Array(turnNotes.suffix(12))
        )
    }

    private static func parsePriorLedger(from text: String) -> HarnessEngine.FoldLedger {
        var activeRequest: String? = nil
        var filesRead: [String] = []
        var filesModified: [String] = []
        var recentCommands: [HarnessEngine.FoldCommandRecord] = []
        var artifacts: [String] = []
        var earlierTurns: [HarnessEngine.FoldTurnNote] = []

        var section = ""
        var pendingTurnUser: String? = nil

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = String(rawLine).trimmingCharacters(in: .whitespaces)
            if trimmed == "<context-ledger>" || trimmed == "</context-ledger>" { continue }
            if trimmed.hasPrefix("## ") {
                if let u = pendingTurnUser {
                    earlierTurns.append(HarnessEngine.FoldTurnNote(user: u, assistant: "(tool steps completed)"))
                    pendingTurnUser = nil
                }
                section = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard !trimmed.isEmpty else { continue }
            switch section {
            case "Active Request":
                if activeRequest == nil { activeRequest = trimmed }
            case "Earlier Turns":
                if let range = trimmed.range(of: #"^\d+\.\s+User:\s+"#, options: .regularExpression) {
                    if let u = pendingTurnUser {
                        earlierTurns.append(HarnessEngine.FoldTurnNote(user: u, assistant: "(tool steps completed)"))
                    }
                    pendingTurnUser = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                } else if trimmed.hasPrefix("Outcome:"), let u = pendingTurnUser {
                    let outcome = String(trimmed.dropFirst("Outcome:".count)).trimmingCharacters(in: .whitespaces)
                    earlierTurns.append(HarnessEngine.FoldTurnNote(user: u, assistant: outcome))
                    pendingTurnUser = nil
                }
            case "Modified Files":
                if trimmed.hasPrefix("- ") {
                    let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty { filesModified.append(path) }
                }
            case "Read Files":
                if trimmed.hasPrefix("- ") {
                    let path = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty { filesRead.append(path) }
                }
            case "Recent Commands":
                if trimmed.hasPrefix("- `"), let sep = trimmed.range(of: "` -> ") {
                    let cmdStart = trimmed.index(trimmed.startIndex, offsetBy: 3)
                    let cmd = String(trimmed[cmdStart..<sep.lowerBound])
                    let outcome = String(trimmed[sep.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !cmd.isEmpty {
                        recentCommands.append(HarnessEngine.FoldCommandRecord(command: cmd, outcome: outcome))
                    }
                }
            case "Archived Tool Outputs":
                if trimmed.hasPrefix("- ") {
                    let item = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    if item.contains("[artifact:") { artifacts.append(item) }
                }
            default:
                break
            }
        }
        if let u = pendingTurnUser {
            earlierTurns.append(HarnessEngine.FoldTurnNote(user: u, assistant: "(tool steps completed)"))
        }
        return HarnessEngine.FoldLedger(
            activeRequest: activeRequest,
            filesRead: filesRead,
            filesModified: filesModified,
            recentCommands: recentCommands,
            artifacts: artifacts,
            earlierTurns: earlierTurns
        )
    }

    func renderMarkdown(previousSummary: String? = nil) -> String {
        var sections: [String] = ["<context-ledger>"]
        if let active = activeRequest, !active.isEmpty {
            sections.append("## Active Request\n\(active)")
        }
        if let prev = previousSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !prev.isEmpty,
           !prev.contains("<context-ledger>") {
            let clippedPrev = prev.count > 1200 ? String(prev.prefix(1200)) + "\n..." : prev
            sections.append("## Prior Context\n\(clippedPrev)")
        }
        if !earlierTurns.isEmpty {
            let lines = earlierTurns.enumerated().map { idx, note in
                "\(idx + 1). User: \(note.user)\n   Outcome: \(note.assistant)"
            }.joined(separator: "\n")
            sections.append("## Earlier Turns\n\(lines)")
        }
        if !filesModified.isEmpty {
            sections.append("## Modified Files\n" + filesModified.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !filesRead.isEmpty {
            sections.append("## Read Files\n" + filesRead.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !recentCommands.isEmpty {
            let lines = recentCommands.map { "- `\($0.command)` -> \($0.outcome)" }.joined(separator: "\n")
            sections.append("## Recent Commands\n\(lines)")
        }
        if !artifacts.isEmpty {
            let lines = artifacts.map { "- \($0)" }.joined(separator: "\n")
            sections.append("## Archived Tool Outputs\n\(lines)")
        }
        sections.append("</context-ledger>")
        return sections.joined(separator: "\n\n")
    }
}
