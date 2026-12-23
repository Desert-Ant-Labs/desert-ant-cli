import Foundation

/// Modular bridge between `da serve` (Web Chat / HTTP) and Desert Ant's on-disk
/// schema-v1 JSONL transcripts (`~/.cache/desert-ant/sessions/--<folder>--/*.jsonl`).
///
/// Sessions created in Web Chat are immediately resumable with `da chat --resume <id>`,
/// and terminal sessions created with `da chat` can be browsed and continued in Web Chat.
enum UnifiedSessionBridge {
    static let maxUserTextBytes = 256 * 1024
    static let maxAssistantTextBytes = 512 * 1024
    static let maxSystemPromptBytes = 64 * 1024
    static let maxMetadataChars = 128
    static let maxTitleChars = 120
    static let maxSessionsLimit = 50
    static let defaultSessionsLimit = 30
    static let maxRequestBodyBytes = 1_200_000
    static let maxTranscriptFileBytes: UInt64 = 16 * 1024 * 1024
    static let maxTokenValue = 100_000_000

    private static let ioLock = NSLock()

    struct SessionSummary: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let model: String
        let displayName: String?
        let edition: String
        let workspace: String?
        let workspaceName: String?
        let turnCount: Int
        let createdAt: TimeInterval
        let updatedAt: TimeInterval
        let preview: String
        let isLegacy: Bool
    }

    struct SessionTurnDTO: Codable, Equatable, Sendable {
        let user: String
        let assistant: String
    }

    struct SessionDetail: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let nameIsExplicit: Bool
        let model: String
        let displayName: String?
        let edition: String
        let workspace: String?
        let workspaceName: String?
        let systemPrompt: String?
        let contextWindow: Int?
        let compactionSummary: String?
        let turns: [SessionTurnDTO]
        let createdAt: TimeInterval
        let updatedAt: TimeInterval
    }

    struct AppendTurnRequest: Decodable, Sendable {
        let sessionId: String?
        let title: String?
        let userText: String
        let assistantText: String
        let model: String?
        let displayName: String?
        let edition: String?
        let contextWindow: Int?
        let systemPrompt: String?
        let toolsEnabled: Bool?
        let webEnabled: Bool?
        let promptTokens: Int?
        let completionTokens: Int?
        let replaceLastTurn: Bool?

        init(
            sessionId: String? = nil,
            title: String? = nil,
            userText: String,
            assistantText: String,
            model: String? = nil,
            displayName: String? = nil,
            edition: String? = nil,
            contextWindow: Int? = nil,
            systemPrompt: String? = nil,
            toolsEnabled: Bool? = nil,
            webEnabled: Bool? = nil,
            promptTokens: Int? = nil,
            completionTokens: Int? = nil,
            replaceLastTurn: Bool? = nil
        ) {
            self.sessionId = sessionId
            self.title = title
            self.userText = userText
            self.assistantText = assistantText
            self.model = model
            self.displayName = displayName
            self.edition = edition
            self.contextWindow = contextWindow
            self.systemPrompt = systemPrompt
            self.toolsEnabled = toolsEnabled
            self.webEnabled = webEnabled
            self.promptTokens = promptTokens
            self.completionTokens = completionTokens
            self.replaceLastTurn = replaceLastTurn
        }
    }

    struct AppendTurnResult: Codable, Equatable, Sendable {
        let sessionId: String
        let title: String
        let turnCount: Int
        let updatedAt: TimeInterval
    }

    /// Lists recent non-empty CLI and Web Chat sessions, newest first.
    /// Scans lazily in mtime order and rejects symlinks or paths escaping `directory`.
    static func listSessions(
        directory: String = ChatSessionStore.defaultDirectory(),
        limit: Int = defaultSessionsLimit,
        workspaceFilter: String? = nil
    ) -> [SessionSummary] {
        let clampedLimit = max(1, min(limit, maxSessionsLimit))
        let targetWorkspace = normalizedPath(workspaceFilter)
        var byID: [String: ChatTranscript.LoadedSession] = [:]

        // 1. Live JSONL transcripts (already sorted newest-first by mtime).
        for path in ChatTranscript.discoverTranscriptFiles(in: directory) {
            guard isSafeReadableTranscriptFile(path, inside: directory) else { continue }
            guard let loaded = ChatTranscript.loadSession(from: path) else { continue }
            guard !loaded.turns.isEmpty || loaded.compactionSummary != nil else { continue }
            if let existing = byID[loaded.id] {
                if loaded.updatedAt <= existing.updatedAt { continue }
            }
            if let targetWorkspace {
                let candidate = normalizedPath(loaded.workspace) ?? normalizedPath(loaded.cwd)
                guard candidate == targetWorkspace else { continue }
            }
            byID[loaded.id] = loaded
            if byID.count >= clampedLimit { break }
        }

        // 2. Legacy flat `<id>.json` sessions (only when needed and never shadowing JSONL).
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: directory) {
            let dec = JSONDecoder()
            var legacyPaths: [(path: String, mtime: TimeInterval)] = []
            for file in files where file.hasSuffix(".json") {
                let path = (directory as NSString).appendingPathComponent(file)
                guard isSafeReadableTranscriptFile(path, inside: directory) else { continue }
                let mtime = (try? fm.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                legacyPaths.append((path, mtime))
            }
            legacyPaths.sort { $0.mtime > $1.mtime }
            for entry in legacyPaths {
                guard let data = fm.contents(atPath: entry.path),
                      let legacy = try? dec.decode(SavedChatSession.self, from: data),
                      !legacy.turns.isEmpty,
                      byID[legacy.id] == nil else { continue }
                if targetWorkspace != nil { continue }
                let loaded = convertLegacy(legacy, filePath: entry.path)
                byID[loaded.id] = loaded
            }
        }

        let sorted = byID.values.sorted { $0.updatedAt > $1.updatedAt }
        return sorted.prefix(clampedLimit).map(makeSummary(for:))
    }

    /// Loads one session by strict, sanitized exact ID using direct O(1) filename lookup.
    static func loadSession(
        id rawID: String,
        directory: String = ChatSessionStore.defaultDirectory()
    ) -> SessionDetail? {
        guard let cleanID = ChatTranscript.sanitizeSessionID(rawID) else { return nil }
        guard let match = loadSessionDirect(id: cleanID, directory: directory) else { return nil }
        let turns = match.turns.map { SessionTurnDTO(user: $0.userText, assistant: $0.assistantText) }
        let hasExplicitName = !(match.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        return SessionDetail(
            id: match.id,
            title: sanitizeSingleLine(match.displayTitle, maxChars: maxTitleChars),
            nameIsExplicit: hasExplicitName,
            model: match.modelID,
            displayName: match.displayName,
            edition: normalizeEdition(match.edition),
            workspace: match.workspace,
            workspaceName: match.workspace.map { URL(fileURLWithPath: $0).lastPathComponent },
            systemPrompt: match.systemPrompt,
            contextWindow: match.contextWindow,
            compactionSummary: match.compactionSummary,
            turns: turns,
            createdAt: match.createdAt,
            updatedAt: match.updatedAt
        )
    }

    /// Appends one completed Web Chat turn into a schema-v1 JSONL transcript file.
    /// Creates a new transcript file when `request.sessionId` is omitted or not found,
    /// and migrates legacy `.json` turns when continuing a legacy session.
    static func appendTurn(
        _ request: AppendTurnRequest,
        workspace: WorkspaceScope? = nil,
        defaultModel: String,
        defaultDisplayName: String,
        defaultEdition: String,
        defaultContextWindow: Int,
        serverURL: String? = nil,
        directory: String = ChatSessionStore.defaultDirectory()
    ) throws -> AppendTurnResult {
        let userText = request.userText
        let assistantText = request.assistantText
        guard !userText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RunError("Turn must include user text.")
        }
        guard !assistantText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw RunError("Turn must include assistant text.")
        }
        guard userText.utf8.count <= maxUserTextBytes else {
            throw RunError("User message exceeds 256KB session storage limit.")
        }
        guard assistantText.utf8.count <= maxAssistantTextBytes else {
            throw RunError("Assistant reply exceeds 512KB session storage limit.")
        }
        if let sys = request.systemPrompt, sys.utf8.count > maxSystemPromptBytes {
            throw RunError("System prompt exceeds 64KB session storage limit.")
        }

        let requestedID: String?
        if let raw = request.sessionId?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            guard let clean = ChatTranscript.sanitizeSessionID(raw) else {
                throw RunError("Invalid session ID.")
            }
            requestedID = clean
        } else {
            requestedID = nil
        }

        let modelID = sanitizeSingleLine(normalizedNonEmpty(request.model) ?? defaultModel, maxChars: maxMetadataChars)
        let displayName = sanitizeSingleLine(normalizedNonEmpty(request.displayName) ?? defaultDisplayName, maxChars: maxMetadataChars)
        let edition = normalizeEdition(normalizedNonEmpty(request.edition) ?? defaultEdition)
        let ctxWindow = max(512, min(maxTokenValue, request.contextWindow ?? defaultContextWindow))
        let cleanedTitle = request.title.map { sanitizeSingleLine($0, maxChars: maxTitleChars) }
        let nonEmptyTitle = cleanedTitle?.isEmpty == true ? nil : cleanedTitle
        let cwdPath = workspace?.rootURL.path ?? FileManager.default.currentDirectoryPath
        let wsPath = workspace?.rootURL.path
        let wsMode = workspace.map { $0.writable ? "read-write" : "read-only" }

        return try ioLock.withLock {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)

            let existingMatch: ChatTranscript.LoadedSession? = requestedID.flatMap {
                loadSessionDirect(id: $0, directory: directory)
            }

            let sessionID: String
            let writer: ChatTranscript.Writer
            var priorTurnCount = 0
            var sessionLock: ChatSessionLock.Handle? = nil
            defer { sessionLock?.release() }

            if let existing = existingMatch, !existing.isLegacyJSON {
                guard isSafeRegularFile(existing.filePath, inside: directory) else {
                    throw RunError("Refusing to write outside the sessions directory.")
                }
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: existing.filePath)[.size] as? NSNumber)?.uint64Value ?? 0
                guard fileSize <= maxTranscriptFileBytes else {
                    throw RunError("Session transcript reached the 16MB size limit. Start a new chat.")
                }
                switch ChatSessionLock.acquire(sessionId: existing.id, filePath: existing.filePath) {
                case .acquired(let handle):
                    sessionLock = handle
                case .alreadyOpen(let pid):
                    let pidText = pid > 0 ? " (PID \(pid))" : ""
                    throw RunError("Session is currently open in another Desert Ant process\(pidText). Fork it or close the other chat first.")
                }

                sessionID = existing.id
                priorTurnCount = existing.turns.count
                writer = ChatTranscript.Writer(
                    sessionId: existing.id,
                    cwd: existing.cwd ?? cwdPath,
                    sessionsDirectory: directory,
                    existingFilePath: existing.filePath,
                    acquireLock: false
                )
                writer.attach(sessionId: existing.id, filePath: existing.filePath, acquireLock: false)
                if let nonEmptyTitle, nonEmptyTitle != existing.name {
                    writer.writeSessionInfo(
                        name: nonEmptyTitle,
                        workspace: existing.workspace ?? wsPath,
                        workspaceMode: existing.workspaceMode ?? wsMode,
                        toolsEnabled: request.toolsEnabled,
                        webEnabled: request.webEnabled
                    )
                }
                if existing.modelID != modelID || normalizeEdition(existing.edition) != edition {
                    writer.writeModelChange(
                        model: modelID,
                        displayName: displayName,
                        edition: edition,
                        contextWindow: ctxWindow
                    )
                }
                if request.replaceLastTurn == true, priorTurnCount > 0 {
                    priorTurnCount -= 1
                    writer.writeHistoryRewind(
                        reason: "retry",
                        removedTurns: 1,
                        remainingTurns: priorTurnCount
                    )
                }
            } else {
                sessionID = requestedID ?? ChatTranscript.newSessionID()
                let migratedLegacy = existingMatch?.isLegacyJSON == true ? existingMatch : nil
                writer = ChatTranscript.Writer(
                    sessionId: sessionID,
                    cwd: migratedLegacy?.cwd ?? cwdPath,
                    sessionsDirectory: directory
                )
                writer.writeSessionHeader(
                    name: nonEmptyTitle ?? migratedLegacy?.name,
                    cwd: migratedLegacy?.cwd ?? cwdPath,
                    workspace: migratedLegacy?.workspace ?? wsPath,
                    workspaceMode: migratedLegacy?.workspaceMode ?? wsMode,
                    model: migratedLegacy?.modelID ?? modelID,
                    displayName: migratedLegacy?.displayName ?? displayName,
                    edition: normalizeEdition(migratedLegacy?.edition ?? edition),
                    thinkingLevel: "auto",
                    thinkingVisible: false,
                    contextWindow: migratedLegacy?.contextWindow ?? ctxWindow,
                    toolsEnabled: request.toolsEnabled ?? false,
                    webEnabled: request.webEnabled ?? false,
                    systemPrompt: migratedLegacy?.systemPrompt ?? normalizedNonEmpty(request.systemPrompt),
                    serverURL: serverURL
                )
                if let legacy = migratedLegacy {
                    let turnsToKeep = (request.replaceLastTurn == true && !legacy.turns.isEmpty)
                        ? Array(legacy.turns.dropLast())
                        : legacy.turns
                    for turn in turnsToKeep {
                        writer.writeUser(text: turn.userText)
                        if !turn.assistantText.isEmpty {
                            writer.writeAssistant(text: turn.assistantText)
                        }
                        writer.writeTurnEnd(
                            stopReason: "done",
                            usage: ChatTranscript.Usage(
                                promptTokens: 0,
                                completionTokens: 0,
                                totalTokens: 0,
                                contextUsed: 0,
                                contextWindow: ctxWindow
                            )
                        )
                    }
                    priorTurnCount = turnsToKeep.count
                    if legacy.modelID != modelID || normalizeEdition(legacy.edition) != edition {
                        writer.writeModelChange(
                            model: modelID,
                            displayName: displayName,
                            edition: edition,
                            contextWindow: ctxWindow
                        )
                    }
                }
            }

            writer.writeUser(text: userText)
            writer.writeAssistant(text: assistantText)
            let pTok = min(maxTokenValue, max(0, request.promptTokens ?? 0))
            let cTok = min(maxTokenValue, max(0, request.completionTokens ?? 0))
            let totalTok = pTok + cTok
            writer.writeTurnEnd(
                stopReason: "done",
                usage: ChatTranscript.Usage(
                    promptTokens: pTok,
                    completionTokens: cTok,
                    totalTokens: totalTok,
                    contextUsed: totalTok,
                    contextWindow: ctxWindow
                )
            )

            let resolvedTitle: String
            if let nonEmptyTitle {
                resolvedTitle = nonEmptyTitle
            } else if let existingName = existingMatch?.name, !existingName.isEmpty {
                resolvedTitle = sanitizeSingleLine(existingName, maxChars: maxTitleChars)
            } else {
                resolvedTitle = sanitizeSingleLine(userText, maxChars: 64)
            }

            return AppendTurnResult(
                sessionId: sessionID,
                title: resolvedTitle.isEmpty ? "(untitled chat)" : resolvedTitle,
                turnCount: priorTurnCount + 1,
                updatedAt: Date().timeIntervalSince1970
            )
        }
    }

    // MARK: - Direct O(1) Lookup & Validation

    private static func loadSessionDirect(id cleanID: String, directory: String) -> ChatTranscript.LoadedSession? {
        let suffix = "_\(cleanID).jsonl"
        let exactFile = "\(cleanID).jsonl"
        let fm = FileManager.default

        // Check direct JSONL filename match across folder subdirectories (newest mtime wins).
        var bestJSONL: (path: String, mtime: TimeInterval)? = nil
        if let entries = try? fm.contentsOfDirectory(atPath: directory) {
            for entry in entries {
                let full = (directory as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    // Reject symlinked subdirectories escaping sessions root.
                    guard isSafeDirectory(full, inside: directory) else { continue }
                    guard let children = try? fm.contentsOfDirectory(atPath: full) else { continue }
                    for child in children where child.hasSuffix(suffix) || child == exactFile {
                        let childPath = (full as NSString).appendingPathComponent(child)
                        guard isSafeReadableTranscriptFile(childPath, inside: directory) else { continue }
                        let mtime = (try? fm.attributesOfItem(atPath: childPath)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                        if bestJSONL == nil || mtime > bestJSONL!.mtime {
                            bestJSONL = (childPath, mtime)
                        }
                    }
                } else if entry.hasSuffix(suffix) || entry == exactFile {
                    guard isSafeReadableTranscriptFile(full, inside: directory) else { continue }
                    let mtime = (try? fm.attributesOfItem(atPath: full)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    if bestJSONL == nil || mtime > bestJSONL!.mtime {
                        bestJSONL = (full, mtime)
                    }
                }
            }
        }
        if let hit = bestJSONL, let loaded = ChatTranscript.loadSession(from: hit.path), loaded.id == cleanID {
            return loaded
        }

        // Fall back to legacy flat `<id>.json` session.
        let legacyPath = (directory as NSString).appendingPathComponent("\(cleanID).json")
        if isSafeReadableTranscriptFile(legacyPath, inside: directory),
           let data = fm.contents(atPath: legacyPath),
           let legacy = try? JSONDecoder().decode(SavedChatSession.self, from: data),
           legacy.id == cleanID,
           !legacy.turns.isEmpty {
            return convertLegacy(legacy, filePath: legacyPath)
        }
        return nil
    }

    private static func convertLegacy(_ legacy: SavedChatSession, filePath: String) -> ChatTranscript.LoadedSession {
        ChatTranscript.LoadedSession(
            id: legacy.id,
            filePath: filePath,
            isLegacyJSON: true,
            name: nil,
            cwd: nil,
            workspace: nil,
            workspaceMode: nil,
            modelID: legacy.modelID,
            displayName: nil,
            edition: normalizeEdition(legacy.edition),
            thinkingLevel: nil,
            thinkingVisible: nil,
            contextWindow: nil,
            systemPrompt: legacy.systemPrompt,
            turns: legacy.turns.map {
                ChatTranscript.ReconstructedTurn(
                    userText: $0.user,
                    assistantText: $0.assistant,
                    transcriptMessages: [.user($0.user), .assistant($0.assistant)]
                )
            },
            createdAt: legacy.updatedAt,
            updatedAt: legacy.updatedAt
        )
    }

    private static func makeSummary(for session: ChatTranscript.LoadedSession) -> SessionSummary {
        let rawPreview = session.turns.last?.assistantText.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? session.turns.first?.userText.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? session.compactionSummary
            ?? ""
        let previewText = rawPreview.isEmpty
            ? (session.turns.first?.userText ?? "")
            : rawPreview
        return SessionSummary(
            id: session.id,
            title: sanitizeSingleLine(session.displayTitle, maxChars: maxTitleChars),
            model: session.modelID,
            displayName: session.displayName,
            edition: normalizeEdition(session.edition),
            workspace: session.workspace,
            workspaceName: session.workspace.map { URL(fileURLWithPath: $0).lastPathComponent },
            turnCount: session.turns.count,
            createdAt: session.createdAt,
            updatedAt: session.updatedAt,
            preview: sanitizeSingleLine(previewText, maxChars: 160),
            isLegacy: session.isLegacyJSON
        )
    }

    static func normalizeEdition(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "standard" || lower == "desert ant" || lower == "desertant" {
            return "standard"
        }
        return "silver"
    }

    private static func normalizedPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let resolved = URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardizedFileURL.path
        return WorkspaceScope.normalizedPathKey(resolved)
    }

    private static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isSafeDirectory(_ dirPath: String, inside rootDirectory: String) -> Bool {
        let url = URL(fileURLWithPath: dirPath)
        guard let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey]),
              vals.isSymbolicLink != true,
              vals.isDirectory == true else {
            return false
        }
        return isPathContained(dirPath, inside: rootDirectory)
    }

    private static func isSafeRegularFile(_ filePath: String, inside rootDirectory: String) -> Bool {
        let url = URL(fileURLWithPath: filePath)
        guard let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              vals.isSymbolicLink != true,
              vals.isRegularFile == true else {
            return false
        }
        let parentURL = url.deletingLastPathComponent()
        if let parentVals = try? parentURL.resourceValues(forKeys: [.isSymbolicLinkKey]),
           parentVals.isSymbolicLink == true {
            return false
        }
        return isPathContained(filePath, inside: rootDirectory)
    }

    private static func isSafeReadableTranscriptFile(_ filePath: String, inside rootDirectory: String) -> Bool {
        guard isSafeRegularFile(filePath, inside: rootDirectory) else { return false }
        let size = (try? FileManager.default.attributesOfItem(atPath: filePath)[.size] as? NSNumber)?.uint64Value ?? 0
        return size <= maxTranscriptFileBytes
    }

    private static func isPathContained(_ filePath: String, inside directory: String) -> Bool {
        let dirResolved = WorkspaceScope.normalizedPathKey(
            URL(fileURLWithPath: directory).resolvingSymlinksInPath().standardizedFileURL.path
        )
        let fileResolved = WorkspaceScope.normalizedPathKey(
            URL(fileURLWithPath: filePath).resolvingSymlinksInPath().standardizedFileURL.path
        )
        let prefix = dirResolved == "/" ? "/" : dirResolved + "/"
        return fileResolved.hasPrefix(prefix)
    }

    /// Strips CSI/OSC ANSI escape sequences, C0/C1 control chars, and Unicode BiDi overrides,
    /// then collapses whitespace into a single line.
    static func sanitizeSingleLine(_ text: String, maxChars: Int) -> String {
        var stripped = ""
        stripped.reserveCapacity(min(text.count, maxChars * 2))
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\u{001B}" {
                let next = text.index(after: i)
                if next < text.endIndex && text[next] == "[" {
                    // CSI sequence: ESC [ ... final byte 0x40..0x7E
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        let s = text[j].unicodeScalars.first?.value ?? 0
                        j = text.index(after: j)
                        if s >= 0x40 && s <= 0x7E { break }
                    }
                    i = j
                    continue
                } else if next < text.endIndex && text[next] == "]" {
                    // OSC sequence: ESC ] ... BEL or ST (ESC \)
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        if text[j] == "\u{0007}" {
                            j = text.index(after: j)
                            break
                        }
                        if text[j] == "\u{001B}" {
                            let afterEsc = text.index(after: j)
                            if afterEsc < text.endIndex && text[afterEsc] == "\\" {
                                j = text.index(after: afterEsc)
                                break
                            }
                        }
                        j = text.index(after: j)
                    }
                    i = j
                    continue
                }
                i = next
                continue
            }
            let scalars = ch.unicodeScalars
            let isDisallowed = scalars.contains { scalar in
                let v = scalar.value
                return v < 0x20 || (v >= 0x7F && v <= 0x9F)
                    || (v >= 0x202A && v <= 0x202E)
                    || (v >= 0x2066 && v <= 0x2069)
                    || v == 0x200E || v == 0x200F
            }
            if isDisallowed {
                stripped.append(" ")
            } else {
                stripped.append(ch)
            }
            i = text.index(after: i)
        }
        let collapsed = stripped
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count > maxChars, maxChars > 3 else { return collapsed }
        return String(collapsed.prefix(maxChars - 1)) + "…"
    }
}
