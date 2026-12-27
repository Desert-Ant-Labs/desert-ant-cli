import Foundation
import LLM
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Live, line-delimited JSON transcript for `da chat` sessions.
///
/// Each chat writes one `.jsonl` file at:
/// `~/.cache/desert-ant/sessions/--<folder>--/<timestamp>_<sessionId>.jsonl`
/// where `<folder>` encodes the canonical working folder with `/` replaced by `-`.
/// Every record has `type`, `id`, and `timestamp` and is flushed immediately per line
/// so external harnesses and local tools can tail the conversation in real time.
enum ChatTranscript {
    static let formatVersion = 1
    static let maxRetainedFiles = 100

    static func defaultSessionsDirectory() -> String {
        ChatSessionStore.defaultDirectory()
    }

    /// Encodes a working folder path into a Pi-compatible directory key (`--Users-you-Notes--`).
    static func folderKey(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let isWindowsDrivePath: Bool = {
            guard trimmed.count >= 2, let first = trimmed.first, first.isLetter else { return false }
            let second = trimmed[trimmed.index(after: trimmed.startIndex)]
            return second == ":"
        }()
        let standardized: String
        if trimmed.isEmpty {
            standardized = FileManager.default.currentDirectoryPath
        } else if isWindowsDrivePath {
            standardized = trimmed
        } else {
            standardized = URL(fileURLWithPath: trimmed).standardizedFileURL.path
        }
        var stripped = standardized
        while stripped.hasPrefix("/") || stripped.hasPrefix("\\") {
            stripped.removeFirst()
        }
        while stripped.hasSuffix("/") || stripped.hasSuffix("\\") {
            stripped.removeLast()
        }
        if stripped.isEmpty {
            return "--root--"
        }
        let encoded = stripped.map { ch -> Character in
            if ch == "/" || ch == "\\" || ch == ":" {
                return "-"
            }
            return ch
        }
        return "--\(String(encoded))--"
    }

    /// Formats a UTC timestamp safe for filenames: `2026-12-21T19-05-12-345Z`.
    static func filenameTimestamp(for date: Date = Date()) -> String {
        let iso = formatISO8601(date)
        return iso
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: ".", with: "-")
    }

    /// Formats an ISO-8601 UTC timestamp with millisecond precision.
    static func formatISO8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func parseISO8601(_ string: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: string) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    static func filePath(
        sessionsDirectory: String = defaultSessionsDirectory(),
        cwd: String,
        sessionId: String,
        startedAt: Date = Date()
    ) -> String {
        let folderDir = (sessionsDirectory as NSString).appendingPathComponent(folderKey(for: cwd))
        let fileName = "\(filenameTimestamp(for: startedAt))_\(sessionId).jsonl"
        return (folderDir as NSString).appendingPathComponent(fileName)
    }

    static func sanitizeSessionID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return trimmed
    }

    static func newSessionID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    // MARK: - Record Types

    struct Attachment: Codable, Equatable, Sendable {
        let path: String
        let displayPath: String
        let kind: String // "file" or "image"
        let mimeType: String?
        let byteCount: Int
        let truncated: Bool
    }

    struct ApprovalChoice: Codable, Equatable, Sendable {
        let key: String
        let label: String
        let action: String // "once", "always", "no", "expand"
    }

    struct WorkspaceEditMetadata: Codable, Equatable, Sendable {
        let path: String
        let startLine: Int?
        let endLine: Int?
        let addedLines: Int
        let removedLines: Int
        let diff: String
        let snapshotId: String?
    }

    struct Usage: Codable, Equatable, Sendable {
        let promptTokens: Int
        let completionTokens: Int
        let totalTokens: Int
        let contextUsed: Int
        let contextWindow: Int
    }

    struct TurnMetrics: Codable, Equatable, Sendable {
        let decodeTokPerSec: Double
        let promptTokPerSec: Double
        let ttftMs: Double
        let dirtyMemoryBytes: UInt64
    }

    struct SessionRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        var schemaVersion: Int = 1
        let version: Int
        let sessionId: String
        let name: String?
        let cwd: String
        let workspace: String?
        let workspaceMode: String?
        let model: String
        let displayName: String
        let edition: String
        let thinkingLevel: String
        let thinkingVisible: Bool
        let contextWindow: Int
        let toolsEnabled: Bool
        let webEnabled: Bool
        let cliVersion: String
        let pid: Int
        let systemPrompt: String?
        let serverURL: String?
        var forkedFrom: String? = nil

        enum CodingKeys: String, CodingKey {
            case type, id, timestamp, schemaVersion, version, sessionId, name, cwd
            case workspace, workspaceMode, model, displayName, edition, thinkingLevel
            case thinkingVisible, contextWindow, toolsEnabled, webEnabled, cliVersion
            case pid, systemPrompt, serverURL, forkedFrom
        }

        init(
            type: String,
            id: String,
            timestamp: String,
            schemaVersion: Int = 1,
            version: Int,
            sessionId: String,
            name: String?,
            cwd: String,
            workspace: String?,
            workspaceMode: String?,
            model: String,
            displayName: String,
            edition: String,
            thinkingLevel: String,
            thinkingVisible: Bool,
            contextWindow: Int,
            toolsEnabled: Bool,
            webEnabled: Bool,
            cliVersion: String,
            pid: Int,
            systemPrompt: String?,
            serverURL: String?,
            forkedFrom: String? = nil
        ) {
            self.type = type
            self.id = id
            self.timestamp = timestamp
            self.schemaVersion = schemaVersion
            self.version = version
            self.sessionId = sessionId
            self.name = name
            self.cwd = cwd
            self.workspace = workspace
            self.workspaceMode = workspaceMode
            self.model = model
            self.displayName = displayName
            self.edition = edition
            self.thinkingLevel = thinkingLevel
            self.thinkingVisible = thinkingVisible
            self.contextWindow = contextWindow
            self.toolsEnabled = toolsEnabled
            self.webEnabled = webEnabled
            self.cliVersion = cliVersion
            self.pid = pid
            self.systemPrompt = systemPrompt
            self.serverURL = serverURL
            self.forkedFrom = forkedFrom
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.type = try c.decode(String.self, forKey: .type)
            self.id = try c.decode(String.self, forKey: .id)
            self.timestamp = try c.decode(String.self, forKey: .timestamp)
            self.version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? self.version
            self.sessionId = try c.decode(String.self, forKey: .sessionId)
            self.name = try c.decodeIfPresent(String.self, forKey: .name)
            self.cwd = try c.decode(String.self, forKey: .cwd)
            self.workspace = try c.decodeIfPresent(String.self, forKey: .workspace)
            self.workspaceMode = try c.decodeIfPresent(String.self, forKey: .workspaceMode)
            self.model = try c.decode(String.self, forKey: .model)
            self.displayName = try c.decode(String.self, forKey: .displayName)
            self.edition = try c.decode(String.self, forKey: .edition)
            self.thinkingLevel = try c.decode(String.self, forKey: .thinkingLevel)
            self.thinkingVisible = try c.decode(Bool.self, forKey: .thinkingVisible)
            self.contextWindow = try c.decode(Int.self, forKey: .contextWindow)
            self.toolsEnabled = try c.decode(Bool.self, forKey: .toolsEnabled)
            self.webEnabled = try c.decode(Bool.self, forKey: .webEnabled)
            self.cliVersion = try c.decode(String.self, forKey: .cliVersion)
            self.pid = try c.decode(Int.self, forKey: .pid)
            self.systemPrompt = try c.decodeIfPresent(String.self, forKey: .systemPrompt)
            self.serverURL = try c.decodeIfPresent(String.self, forKey: .serverURL)
            self.forkedFrom = try c.decodeIfPresent(String.self, forKey: .forkedFrom)
        }
    }

    struct SessionInfoRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let name: String?
        let cwd: String?
        let workspace: String?
        let workspaceMode: String?
        let toolsEnabled: Bool?
        let webEnabled: Bool?
        let pid: Int?
    }

    struct ModelChangeRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let model: String
        let displayName: String
        let edition: String
        let contextWindow: Int
    }

    struct ThinkingLevelChangeRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let thinkingLevel: String
        let thinkingVisible: Bool
    }

    struct UserRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let text: String
        let attachments: [Attachment]?
        var mentions: [MentionResolver.ResolvedMention]? = nil
    }

    struct ThinkingDeltaRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let itemId: String
        let timestamp: String
        let turnId: String?
        let text: String
    }

    struct ThinkingRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let itemId: String?
        let timestamp: String
        let turnId: String?
        let text: String
        let elapsedMs: Double?
    }

    struct AssistantDeltaRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let itemId: String
        let timestamp: String
        let turnId: String?
        let text: String
    }

    struct AssistantRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let itemId: String?
        let timestamp: String
        let turnId: String?
        let text: String
        var role: String? = nil
    }

    struct ToolCallRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let callId: String
        let tool: String
        let arguments: ToolJSONValue
    }

    struct ApprovalRequestRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let approvalId: String
        let callId: String?
        let tool: String
        let kind: String
        let prompt: String
        let scope: String
        let forcePrompt: Bool
        let choices: [ApprovalChoice]
        let diff: String?
    }

    struct ApprovalResponseRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let approvalId: String
        let callId: String?
        let tool: String
        let decision: String // "once", "always", "no", "unanswered"
        let key: String?
    }

    struct ToolResultRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let callId: String
        let tool: String
        let text: String
        let payload: String?
        let isError: Bool
        let declined: Bool
        let elapsedMs: Double
        let edit: WorkspaceEditMetadata?
    }

    struct TurnEndRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let stopReason: String // "done", "stopped", "repetition", "error", "length"
        var phase: String? = nil // "thinking" or "output" when stopReason == "repetition"
        var kept: Bool? = nil
        var priorCheck: String? = nil
        let error: String?
        let usage: Usage
        let metrics: TurnMetrics?
    }

    struct ContextCompactionRollbackRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let reason: String
        let restoredTurns: Int
    }

    struct ContextCompactionRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let tokensBefore: Int
        let tokensAfter: Int
        let droppedMessages: Int
        let contextWindow: Int
        let reason: String?
        let summary: String?
        let readFiles: [String]?
        let modifiedFiles: [String]?
        let keptTurns: Int?

        init(
            type: String,
            id: String,
            timestamp: String,
            turnId: String?,
            tokensBefore: Int,
            tokensAfter: Int,
            droppedMessages: Int,
            contextWindow: Int,
            reason: String? = nil,
            summary: String? = nil,
            readFiles: [String]? = nil,
            modifiedFiles: [String]? = nil,
            keptTurns: Int? = nil
        ) {
            self.type = type
            self.id = id
            self.timestamp = timestamp
            self.turnId = turnId
            self.tokensBefore = tokensBefore
            self.tokensAfter = tokensAfter
            self.droppedMessages = droppedMessages
            self.contextWindow = contextWindow
            self.reason = reason
            self.summary = summary
            self.readFiles = readFiles
            self.modifiedFiles = modifiedFiles
            self.keptTurns = keptTurns
        }
    }

    struct CheckValueChange: Codable, Equatable, Sendable {
        let file: String
        let key: String?
        let before: String
        let after: String

        static func clipped(_ value: String, maxChars: Int = 200) -> String {
            guard value.count > maxChars else { return value }
            return String(value.prefix(max(0, maxChars - 3))) + "..."
        }
    }

    struct CheckStartRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let files: [String]
    }

    /// A value the check isn't sure about, with the values it found.
    struct CheckUnsureValue: Codable, Equatable, Sendable {
        let file: String
        let key: String?
        let values: [String]
    }

    struct CheckEndRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let turnId: String?
        let outcome: String // "agreed", "corrected", "unsure", "stopped", "skipped"
        let files: [String]
        let changes: [CheckValueChange]
        var firstStepTtftMs: Double? = nil
        var reason: String? = nil
        var unsure: [CheckUnsureValue]? = nil
    }

    struct HistoryRewindRecord: Codable, Equatable, Sendable {
        let type: String
        let id: String
        let timestamp: String
        let reason: String // "undo", "retry"
        let removedTurns: Int
        let remainingTurns: Int
        var replacedTurnId: String? = nil
    }

    /// Unified decoded record enum for reading and replaying JSONL transcripts.
    enum Record: Equatable, Sendable {
        case session(SessionRecord)
        case sessionInfo(SessionInfoRecord)
        case modelChange(ModelChangeRecord)
        case thinkingLevelChange(ThinkingLevelChangeRecord)
        case user(UserRecord)
        case thinkingDelta(ThinkingDeltaRecord)
        case thinking(ThinkingRecord)
        case assistantDelta(AssistantDeltaRecord)
        case assistant(AssistantRecord)
        case toolCall(ToolCallRecord)
        case approvalRequest(ApprovalRequestRecord)
        case approvalResponse(ApprovalResponseRecord)
        case toolResult(ToolResultRecord)
        case turnEnd(TurnEndRecord)
        case checkStart(CheckStartRecord)
        case checkEnd(CheckEndRecord)
        case contextCompaction(ContextCompactionRecord)
        case contextCompactionRollback(ContextCompactionRollbackRecord)
        case historyRewind(HistoryRewindRecord)
        case unknown(type: String, id: String, timestamp: String)

        var typeName: String {
            switch self {
            case .session(let r): return r.type
            case .sessionInfo(let r): return r.type
            case .modelChange(let r): return r.type
            case .thinkingLevelChange(let r): return r.type
            case .user(let r): return r.type
            case .thinkingDelta(let r): return r.type
            case .thinking(let r): return r.type
            case .assistantDelta(let r): return r.type
            case .assistant(let r): return r.type
            case .toolCall(let r): return r.type
            case .approvalRequest(let r): return r.type
            case .approvalResponse(let r): return r.type
            case .toolResult(let r): return r.type
            case .turnEnd(let r): return r.type
            case .checkStart(let r): return r.type
            case .checkEnd(let r): return r.type
            case .contextCompaction(let r): return r.type
            case .contextCompactionRollback(let r): return r.type
            case .historyRewind(let r): return r.type
            case .unknown(let t, _, _): return t
            }
        }

        var timestamp: String {
            switch self {
            case .session(let r): return r.timestamp
            case .sessionInfo(let r): return r.timestamp
            case .modelChange(let r): return r.timestamp
            case .thinkingLevelChange(let r): return r.timestamp
            case .user(let r): return r.timestamp
            case .thinkingDelta(let r): return r.timestamp
            case .thinking(let r): return r.timestamp
            case .assistantDelta(let r): return r.timestamp
            case .assistant(let r): return r.timestamp
            case .toolCall(let r): return r.timestamp
            case .approvalRequest(let r): return r.timestamp
            case .approvalResponse(let r): return r.timestamp
            case .toolResult(let r): return r.timestamp
            case .turnEnd(let r): return r.timestamp
            case .checkStart(let r): return r.timestamp
            case .checkEnd(let r): return r.timestamp
            case .contextCompaction(let r): return r.timestamp
            case .contextCompactionRollback(let r): return r.timestamp
            case .historyRewind(let r): return r.timestamp
            case .unknown(_, _, let ts): return ts
            }
        }
    }

    // MARK: - Immediate Per-Line Writer

    final class Writer: @unchecked Sendable {
        let sessionsDirectory: String
        private(set) var sessionId: String
        private(set) var filePath: String
        private let lock = NSLock()
        private let ioLock = NSLock()
        private var sequence: Int = 0
        private var turnSequence: Int = 0
        private var itemSequence: Int = 0
        private var activeTurnId: String? = nil
        private var sessionLock: ChatSessionLock.Handle? = nil
        private let encoder: JSONEncoder

        init(
            sessionId: String,
            cwd: String,
            sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory(),
            existingFilePath: String? = nil,
            startedAt: Date = Date(),
            acquireLock: Bool = true
        ) {
            self.sessionsDirectory = sessionsDirectory
            self.sessionId = sessionId
            self.filePath = existingFilePath ?? ChatTranscript.filePath(
                sessionsDirectory: sessionsDirectory,
                cwd: cwd,
                sessionId: sessionId,
                startedAt: startedAt
            )
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            self.encoder = enc
            ensureParentDirectory(for: self.filePath)
            if acquireLock,
               case .acquired(let handle) = ChatSessionLock.acquire(sessionId: self.sessionId, filePath: self.filePath) {
                self.sessionLock = handle
            }
        }

        deinit {
            sessionLock?.release()
        }

        /// Releases any held single-writer lock explicitly (used before switching sessions or exiting).
        func releaseLock() {
            lock.withLock {
                sessionLock?.release()
                sessionLock = nil
            }
        }

        /// Opens a brand new `.jsonl` file (used by `/new` and `/clear`) while preserving previous files.
        func rotate(newSessionId: String, cwd: String, startedAt: Date = Date(), acquireLock: Bool = true) {
            lock.lock()
            sessionLock?.release()
            sessionLock = nil
            sessionId = newSessionId
            sequence = 0
            turnSequence = 0
            itemSequence = 0
            activeTurnId = nil
            filePath = ChatTranscript.filePath(
                sessionsDirectory: sessionsDirectory,
                cwd: cwd,
                sessionId: newSessionId,
                startedAt: startedAt
            )
            let target = filePath
            lock.unlock()
            ensureParentDirectory(for: target)
            if acquireLock,
               case .acquired(let handle) = ChatSessionLock.acquire(sessionId: newSessionId, filePath: target) {
                lock.withLock { sessionLock = handle }
            }
        }

        /// Re-attaches the writer to an existing `.jsonl` transcript file (used when switching
        /// chats mid-session with `/sessions`).
        func attach(sessionId newSessionId: String, filePath existingPath: String, acquireLock: Bool = true) {
            let existingRecords = ChatTranscript.readRecords(from: existingPath)
            let priorTurns = existingRecords.reduce(0) { acc, rec in
                if case .user = rec { return acc + 1 }
                return acc
            }
            lock.lock()
            sessionLock?.release()
            sessionLock = nil
            sessionId = newSessionId
            filePath = existingPath
            sequence = existingRecords.count
            turnSequence = priorTurns
            itemSequence = existingRecords.count
            activeTurnId = nil
            lock.unlock()
            ensureParentDirectory(for: existingPath)
            if acquireLock,
               case .acquired(let handle) = ChatSessionLock.acquire(sessionId: newSessionId, filePath: existingPath) {
                lock.withLock { sessionLock = handle }
            }
        }

        func newItemID() -> String {
            lock.withLock {
                itemSequence += 1
                let tail = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
                return String(format: "i_%04d_%@", itemSequence, tail)
            }
        }

        private func startNewTurnID() -> String {
            lock.withLock {
                turnSequence += 1
                let tail = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
                let tid = String(format: "t_%04d_%@", turnSequence, tail)
                activeTurnId = tid
                return tid
            }
        }

        private func currentTurnID() -> String? {
            lock.withLock { activeTurnId }
        }

        private func finishTurnID() -> String? {
            lock.withLock {
                let tid = activeTurnId
                activeTurnId = nil
                return tid
            }
        }

        @discardableResult
        func writeSessionHeader(
            name: String?,
            cwd: String,
            workspace: String?,
            workspaceMode: String?,
            model: String,
            displayName: String,
            edition: String,
            thinkingLevel: String,
            thinkingVisible: Bool,
            contextWindow: Int,
            toolsEnabled: Bool = false,
            webEnabled: Bool = false,
            cliVersion: String = Embedded.version,
            pid: Int = Int(ProcessInfo.processInfo.processIdentifier),
            systemPrompt: String?,
            serverURL: String? = nil,
            forkedFrom: String? = nil
        ) -> SessionRecord {
            let rec = SessionRecord(
                type: "session",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                version: ChatTranscript.formatVersion,
                sessionId: currentSessionId(),
                name: normalizedOptional(name),
                cwd: cwd,
                workspace: normalizedOptional(workspace),
                workspaceMode: normalizedOptional(workspaceMode),
                model: model,
                displayName: displayName,
                edition: edition,
                thinkingLevel: thinkingLevel,
                thinkingVisible: thinkingVisible,
                contextWindow: contextWindow,
                toolsEnabled: toolsEnabled,
                webEnabled: webEnabled,
                cliVersion: cliVersion,
                pid: pid,
                systemPrompt: normalizedOptional(systemPrompt),
                serverURL: normalizedOptional(serverURL),
                forkedFrom: normalizedOptional(forkedFrom)
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeSessionInfo(
            name: String? = nil,
            cwd: String? = nil,
            workspace: String? = nil,
            workspaceMode: String? = nil,
            toolsEnabled: Bool? = nil,
            webEnabled: Bool? = nil,
            pid: Int? = nil
        ) -> SessionInfoRecord {
            let rec = SessionInfoRecord(
                type: "session_info",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                name: normalizedOptional(name),
                cwd: normalizedOptional(cwd),
                workspace: normalizedOptional(workspace),
                workspaceMode: normalizedOptional(workspaceMode),
                toolsEnabled: toolsEnabled,
                webEnabled: webEnabled,
                pid: pid
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeModelChange(
            model: String,
            displayName: String,
            edition: String,
            contextWindow: Int
        ) -> ModelChangeRecord {
            let rec = ModelChangeRecord(
                type: "model_change",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                model: model,
                displayName: displayName,
                edition: edition,
                contextWindow: contextWindow
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeThinkingLevelChange(
            thinkingLevel: String,
            thinkingVisible: Bool
        ) -> ThinkingLevelChangeRecord {
            let rec = ThinkingLevelChangeRecord(
                type: "thinking_level_change",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                thinkingLevel: thinkingLevel,
                thinkingVisible: thinkingVisible
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeUser(
            text: String,
            attachments: [Attachment] = [],
            mentions: [MentionResolver.ResolvedMention] = []
        ) -> UserRecord {
            let turnId = startNewTurnID()
            let rec = UserRecord(
                type: "user",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: turnId,
                text: text,
                attachments: attachments.isEmpty ? nil : attachments,
                mentions: mentions.isEmpty ? nil : mentions
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeThinkingDelta(itemId: String, text: String) -> ThinkingDeltaRecord {
            let rec = ThinkingDeltaRecord(
                type: "thinking_delta",
                id: nextRecordID(),
                itemId: itemId,
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                text: text
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeThinking(text: String, elapsedMs: Double? = nil, itemId: String? = nil) -> ThinkingRecord {
            let rec = ThinkingRecord(
                type: "thinking",
                id: nextRecordID(),
                itemId: itemId ?? newItemID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                text: text,
                elapsedMs: elapsedMs.map { (($0) * 100.0).rounded() / 100.0 }
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeAssistantDelta(itemId: String, text: String) -> AssistantDeltaRecord {
            let rec = AssistantDeltaRecord(
                type: "assistant_delta",
                id: nextRecordID(),
                itemId: itemId,
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                text: text
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeAssistant(text: String, itemId: String? = nil, role: String? = nil) -> AssistantRecord {
            let rec = AssistantRecord(
                type: "assistant",
                id: nextRecordID(),
                itemId: itemId ?? newItemID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                text: text,
                role: normalizedOptional(role)
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeToolCall(
            callId: String,
            tool: String,
            arguments: ToolJSONValue
        ) -> ToolCallRecord {
            let rec = ToolCallRecord(
                type: "tool_call",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                callId: callId,
                tool: tool,
                arguments: arguments
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeApprovalRequest(
            approvalId: String,
            callId: String?,
            tool: String,
            kind: String,
            prompt: String,
            scope: String,
            forcePrompt: Bool,
            choices: [ApprovalChoice],
            diff: String? = nil
        ) -> ApprovalRequestRecord {
            let rec = ApprovalRequestRecord(
                type: "approval_request",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                approvalId: approvalId,
                callId: callId,
                tool: tool,
                kind: kind,
                prompt: prompt,
                scope: scope,
                forcePrompt: forcePrompt,
                choices: choices,
                diff: normalizedOptional(diff)
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeApprovalResponse(
            approvalId: String,
            callId: String?,
            tool: String,
            decision: String,
            key: String?
        ) -> ApprovalResponseRecord {
            let rec = ApprovalResponseRecord(
                type: "approval_response",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                approvalId: approvalId,
                callId: callId,
                tool: tool,
                decision: decision,
                key: normalizedOptional(key)
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeToolResult(
            callId: String,
            tool: String,
            text: String,
            payload: String?,
            isError: Bool,
            declined: Bool,
            elapsedMs: Double,
            edit: WorkspaceEditMetadata? = nil
        ) -> ToolResultRecord {
            let rec = ToolResultRecord(
                type: "tool_result",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                callId: callId,
                tool: tool,
                text: text,
                payload: normalizedOptional(payload),
                isError: isError,
                declined: declined,
                elapsedMs: (elapsedMs * 100.0).rounded() / 100.0,
                edit: edit
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeTurnEnd(
            stopReason: String,
            phase: String? = nil,
            kept: Bool? = nil,
            priorCheck: String? = nil,
            error: String? = nil,
            usage: Usage,
            metrics: TurnMetrics? = nil
        ) -> TurnEndRecord {
            let rec = TurnEndRecord(
                type: "turn_end",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: finishTurnID(),
                stopReason: stopReason,
                phase: normalizedOptional(phase),
                kept: kept,
                priorCheck: normalizedOptional(priorCheck),
                error: normalizedOptional(error),
                usage: usage,
                metrics: metrics
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeCheckStart(
            turnId: String? = nil,
            files: [String]
        ) -> CheckStartRecord {
            let rec = CheckStartRecord(
                type: "check_start",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: turnId ?? currentTurnID(),
                files: files
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeCheckEnd(
            turnId: String? = nil,
            outcome: String,
            files: [String],
            changes: [CheckValueChange] = [],
            firstStepTtftMs: Double? = nil,
            reason: String? = nil,
            unsure: [CheckUnsureValue] = []
        ) -> CheckEndRecord {
            let clippedChanges = changes.map {
                CheckValueChange(
                    file: $0.file,
                    key: $0.key,
                    before: CheckValueChange.clipped($0.before),
                    after: CheckValueChange.clipped($0.after)
                )
            }
            let rec = CheckEndRecord(
                type: "check_end",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: turnId ?? currentTurnID(),
                outcome: outcome,
                files: files,
                changes: clippedChanges,
                firstStepTtftMs: firstStepTtftMs,
                reason: reason,
                unsure: unsure.isEmpty ? nil : unsure.map { CheckUnsureValue(file: $0.file, key: $0.key, values: $0.values.map { CheckValueChange.clipped($0) }) }
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeContextCompactionRollback(
            turnId: String? = nil,
            reason: String,
            restoredTurns: Int
        ) -> ContextCompactionRollbackRecord {
            let rec = ContextCompactionRollbackRecord(
                type: "context_compaction_rollback",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: turnId ?? currentTurnID(),
                reason: reason,
                restoredTurns: max(0, restoredTurns)
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeContextCompaction(
            tokensBefore: Int,
            tokensAfter: Int,
            droppedMessages: Int,
            contextWindow: Int,
            reason: String? = nil,
            summary: String? = nil,
            readFiles: [String]? = nil,
            modifiedFiles: [String]? = nil,
            keptTurns: Int? = nil
        ) -> ContextCompactionRecord {
            let rec = ContextCompactionRecord(
                type: "context_compaction",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                turnId: currentTurnID(),
                tokensBefore: tokensBefore,
                tokensAfter: tokensAfter,
                droppedMessages: droppedMessages,
                contextWindow: contextWindow,
                reason: reason,
                summary: summary,
                readFiles: readFiles?.isEmpty == true ? nil : readFiles,
                modifiedFiles: modifiedFiles?.isEmpty == true ? nil : modifiedFiles,
                keptTurns: keptTurns
            )
            appendRecord(rec)
            return rec
        }

        @discardableResult
        func writeHistoryRewind(
            reason: String,
            removedTurns: Int,
            remainingTurns: Int,
            replacedTurnId: String? = nil
        ) -> HistoryRewindRecord {
            let rec = HistoryRewindRecord(
                type: "history_rewind",
                id: nextRecordID(),
                timestamp: ChatTranscript.formatISO8601(),
                reason: reason,
                removedTurns: removedTurns,
                remainingTurns: remainingTurns,
                replacedTurnId: normalizedOptional(replacedTurnId)
            )
            appendRecord(rec)
            return rec
        }

        // MARK: - Low-Level Unbuffered Append

        private func currentSessionId() -> String {
            lock.withLock { sessionId }
        }

        private func nextRecordID() -> String {
            lock.withLock {
                sequence += 1
                let tail = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
                return String(format: "r_%04d_%@", sequence, tail)
            }
        }

        private func normalizedOptional(_ value: String?) -> String? {
            guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
                return nil
            }
            return v
        }

        private func ensureParentDirectory(for path: String) {
            let dir = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        private func appendRecord<T: Encodable>(_ record: T) {
            ioLock.lock()
            defer { ioLock.unlock() }
            lock.lock()
            let targetPath = filePath
            let encoded = try? encoder.encode(record)
            lock.unlock()

            guard var data = encoded else { return }
            data.append(0x0A) // '\n'
            Self.appendLineImmediately(data, to: targetPath)
        }

        private static func appendLineImmediately(_ data: Data, to path: String) {
            let targetURL = URL(fileURLWithPath: path)
            let dir = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let writeBody = {
                #if os(Windows)
                if !FileManager.default.fileExists(atPath: path) {
                    FileManager.default.createFile(atPath: path, contents: nil)
                }
                if let fh = try? FileHandle(forWritingTo: targetURL) {
                    defer { try? fh.close() }
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                }
                #else
                let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
                guard fd >= 0 else { return }
                defer { close(fd) }
                data.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    var written = 0
                    while written < raw.count {
                        let n = write(fd, base.advanced(by: written), raw.count - written)
                        if n < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if n == 0 { break }
                        written += n
                    }
                }
                #endif
            }
            // Fail closed if the cross-process lock cannot be acquired rather than
            // writing unlocked and risking torn JSONL lines.
            _ = try? IntegrationFileIO.withFileLock(for: targetURL, body: writeBody)
        }
    }

    // MARK: - Reading & Replaying Transcripts

    struct ReconstructedTurn: Equatable, Sendable {
        let userText: String
        let assistantText: String
        let transcriptMessages: [LLMMessage]
    }

    struct LoadedSession: Equatable, Sendable {
        let id: String
        let filePath: String
        let isLegacyJSON: Bool
        var name: String?
        var cwd: String?
        var workspace: String?
        var workspaceMode: String?
        var modelID: String
        var displayName: String?
        var edition: String
        var thinkingLevel: String?
        var thinkingVisible: Bool?
        var contextWindow: Int?
        var systemPrompt: String?
        var turns: [ReconstructedTurn]
        var compactionSummary: String? = nil
        var compactionReadFiles: [String] = []
        var compactionModifiedFiles: [String] = []
        var createdAt: TimeInterval
        var updatedAt: TimeInterval

        var displayTitle: String {
            if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return name
            }
            if let first = turns.first?.userText.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty {
                let single = first.replacingOccurrences(of: "\n", with: " ")
                return single.count > 64 ? String(single.prefix(63)) + "…" : single
            }
            if let summary = compactionSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                let firstLine = summary
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty && !$0.hasPrefix("#") && !$0.hasPrefix("<") }
                    ?? "Compacted session"
                return firstLine.count > 64 ? String(firstLine.prefix(63)) + "…" : firstLine
            }
            return "(empty session)"
        }
    }

    /// Reads and decodes all valid records from a `.jsonl` transcript file.
    static func readRecords(from path: String) -> [Record] {
        guard let data = FileManager.default.contents(atPath: path),
              let content = String(data: data, encoding: .utf8) else {
            return []
        }
        let decoder = JSONDecoder()
        var out: [Record] = []
        for rawLine in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let lineData = Data(line.utf8)
            guard let env = try? decoder.decode(Envelope.self, from: lineData) else {
                continue
            }
            switch env.type {
            case "session":
                if let r = try? decoder.decode(SessionRecord.self, from: lineData) { out.append(.session(r)) }
            case "session_info":
                if let r = try? decoder.decode(SessionInfoRecord.self, from: lineData) { out.append(.sessionInfo(r)) }
            case "model_change":
                if let r = try? decoder.decode(ModelChangeRecord.self, from: lineData) { out.append(.modelChange(r)) }
            case "thinking_level_change":
                if let r = try? decoder.decode(ThinkingLevelChangeRecord.self, from: lineData) { out.append(.thinkingLevelChange(r)) }
            case "user":
                if let r = try? decoder.decode(UserRecord.self, from: lineData) { out.append(.user(r)) }
            case "thinking_delta":
                if let r = try? decoder.decode(ThinkingDeltaRecord.self, from: lineData) { out.append(.thinkingDelta(r)) }
            case "thinking":
                if let r = try? decoder.decode(ThinkingRecord.self, from: lineData) { out.append(.thinking(r)) }
            case "assistant_delta":
                if let r = try? decoder.decode(AssistantDeltaRecord.self, from: lineData) { out.append(.assistantDelta(r)) }
            case "assistant":
                if let r = try? decoder.decode(AssistantRecord.self, from: lineData) { out.append(.assistant(r)) }
            case "tool_call":
                if let r = try? decoder.decode(ToolCallRecord.self, from: lineData) { out.append(.toolCall(r)) }
            case "approval_request":
                if let r = try? decoder.decode(ApprovalRequestRecord.self, from: lineData) { out.append(.approvalRequest(r)) }
            case "approval_response":
                if let r = try? decoder.decode(ApprovalResponseRecord.self, from: lineData) { out.append(.approvalResponse(r)) }
            case "tool_result":
                if let r = try? decoder.decode(ToolResultRecord.self, from: lineData) { out.append(.toolResult(r)) }
            case "turn_end":
                if let r = try? decoder.decode(TurnEndRecord.self, from: lineData) { out.append(.turnEnd(r)) }
            case "check_start":
                if let r = try? decoder.decode(CheckStartRecord.self, from: lineData) { out.append(.checkStart(r)) }
            case "check_end":
                if let r = try? decoder.decode(CheckEndRecord.self, from: lineData) { out.append(.checkEnd(r)) }
            case "context_compaction":
                if let r = try? decoder.decode(ContextCompactionRecord.self, from: lineData) { out.append(.contextCompaction(r)) }
            case "context_compaction_rollback":
                if let r = try? decoder.decode(ContextCompactionRollbackRecord.self, from: lineData) { out.append(.contextCompactionRollback(r)) }
            case "history_rewind":
                if let r = try? decoder.decode(HistoryRewindRecord.self, from: lineData) { out.append(.historyRewind(r)) }
            default:
                out.append(.unknown(type: env.type, id: env.id, timestamp: env.timestamp))
            }
        }
        return out
    }

    private struct Envelope: Decodable {
        let type: String
        let id: String
        let timestamp: String
    }

    /// Reconstructs a resumable session (including full tool-call history and rewinds) from a `.jsonl` file.
    static func loadSession(from path: String) -> LoadedSession? {
        let records = readRecords(from: path)
        guard !records.isEmpty else { return nil }

        var sessionId: String?
        var name: String?
        var cwd: String?
        var workspace: String?
        var workspaceMode: String?
        var modelID: String?
        var displayName: String?
        var edition = "silver"
        var thinkingLevel: String?
        var thinkingVisible: Bool?
        var contextWindow: Int?
        var systemPrompt: String?
        var createdAt: TimeInterval?
        var updatedAt: TimeInterval = 0

        var turns: [ReconstructedTurn] = []
        var compactionSummary: String? = nil
        var compactionReadFiles: [String] = []
        var compactionModifiedFiles: [String] = []

        // Snapshot before an active turn so mid-turn overflow/threshold compaction summaries
        // from cancelled or loop-aborted turns never poison subsequent turns on `--resume`.
        struct ReplaySnapshot {
            let turns: [ReconstructedTurn]
            let compactionSummary: String?
            let compactionReadFiles: [String]
            let compactionModifiedFiles: [String]
        }
        var preTurnSnapshot: ReplaySnapshot?
        var midTurnCompacted = false

        // Active turn accumulator
        var pendingUser: String?
        var pendingMessages: [LLMMessage] = []
        var pendingAssistantChunks: [String] = []
        var pendingToolCalls: [ToolCallRecord] = []
        var pendingToolResponses: [String] = []

        func discardPendingTurn() {
            pendingUser = nil
            pendingMessages = []
            pendingAssistantChunks = []
            pendingToolCalls = []
            pendingToolResponses = []
            preTurnSnapshot = nil
            midTurnCompacted = false
        }

        func flushToolBatchIntoMessages() {
            if !pendingToolCalls.isEmpty {
                var assistantParts: [String] = []
                if !pendingAssistantChunks.isEmpty {
                    let joined = pendingAssistantChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !joined.isEmpty { assistantParts.append(joined) }
                    pendingAssistantChunks.removeAll()
                }
                for tc in pendingToolCalls {
                    let argJSON = tc.arguments.toCompactJSONString()
                    let idField = tc.callId.isEmpty ? "" : "\"id\":\"\(tc.callId)\","
                    assistantParts.append("<tool_call>\n{\(idField)\"name\":\"\(tc.tool)\",\"arguments\":\(argJSON)}\n</tool_call>")
                }
                pendingMessages.append(.assistant(assistantParts.joined(separator: "\n")))
                pendingToolCalls.removeAll()
            }
            if !pendingToolResponses.isEmpty {
                pendingMessages.append(.user(pendingToolResponses.joined(separator: "\n")))
                pendingToolResponses.removeAll()
            }
        }

        func finishPendingTurn(forceKeep: Bool = false) {
            guard let userText = pendingUser else { return }
            flushToolBatchIntoMessages()
            let finalAssistant = pendingAssistantChunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !finalAssistant.isEmpty {
                pendingMessages.append(.assistant(finalAssistant))
            } else if pendingMessages.last?.role == .user && (pendingMessages.count > 1 || forceKeep) {
                pendingMessages.append(.assistant(ChatREPL.interruptedPlaceholder))
            } else if let last = pendingMessages.last, last.role == .assistant, last.content.contains("<tool_call>") {
                pendingMessages.append(.user("<tool_response>\nStopped by user before running.\n</tool_response>"))
                pendingMessages.append(.assistant(ChatREPL.interruptedPlaceholder))
            }
            if !finalAssistant.isEmpty || pendingMessages.count > 1 {
                turns.append(ReconstructedTurn(
                    userText: userText,
                    assistantText: finalAssistant.isEmpty ? ChatREPL.interruptedPlaceholder : finalAssistant,
                    transcriptMessages: pendingMessages
                ))
            }
            pendingUser = nil
            pendingMessages = []
            pendingAssistantChunks = []
            pendingToolCalls = []
            pendingToolResponses = []
            preTurnSnapshot = nil
            midTurnCompacted = false
        }

        for rec in records {
            if let date = parseISO8601(rec.timestamp) {
                let t = date.timeIntervalSince1970
                if createdAt == nil { createdAt = t }
                updatedAt = max(updatedAt, t)
            }

            switch rec {
            case .session(let s):
                sessionId = s.sessionId
                name = s.name
                cwd = s.cwd
                workspace = s.workspace
                workspaceMode = s.workspaceMode
                modelID = s.model
                displayName = s.displayName
                edition = s.edition
                thinkingLevel = s.thinkingLevel
                thinkingVisible = s.thinkingVisible
                contextWindow = s.contextWindow
                systemPrompt = s.systemPrompt

            case .sessionInfo(let info):
                if let n = info.name { name = n }
                if let c = info.cwd { cwd = c }
                if let w = info.workspace { workspace = w }
                if let m = info.workspaceMode { workspaceMode = m }

            case .modelChange(let mc):
                modelID = mc.model
                displayName = mc.displayName
                edition = mc.edition
                contextWindow = mc.contextWindow

            case .thinkingLevelChange(let tl):
                thinkingLevel = tl.thinkingLevel
                thinkingVisible = tl.thinkingVisible

            case .user(let u):
                finishPendingTurn()
                preTurnSnapshot = ReplaySnapshot(
                    turns: turns,
                    compactionSummary: compactionSummary,
                    compactionReadFiles: compactionReadFiles,
                    compactionModifiedFiles: compactionModifiedFiles
                )
                midTurnCompacted = false
                pendingUser = u.text
                pendingMessages = [.user(u.text)]

            case .thinking, .thinkingDelta, .assistantDelta:
                break

            case .assistant(let a):
                flushToolBatchIntoMessages()
                pendingAssistantChunks.append(a.text)

            case .toolCall(let tc):
                if !pendingToolResponses.isEmpty {
                    flushToolBatchIntoMessages()
                }
                pendingToolCalls.append(tc)

            case .toolResult(let tr):
                if !pendingToolCalls.isEmpty {
                    flushToolBatchIntoMessages()
                }
                let body = tr.payload ?? tr.text
                pendingToolResponses.append("<tool_response name=\"\(tr.tool)\" id=\"\(tr.callId)\">\n\(ToolBlock.contained(body))\n</tool_response>")

            case .turnEnd(let te):
                let aborted = te.stopReason == "stopped" || te.stopReason == "repetition" || te.stopReason == "error"
                let explicitlyDropped = te.kept == false
                if (aborted || explicitlyDropped) && midTurnCompacted, let snap = preTurnSnapshot {
                    // Roll back mid-turn compaction from a cancelled, loop-aborted, or failed turn
                    // so its stale Active Request summary cannot pollute subsequent turns.
                    turns = snap.turns
                    compactionSummary = snap.compactionSummary
                    compactionReadFiles = snap.compactionReadFiles
                    compactionModifiedFiles = snap.compactionModifiedFiles
                    discardPendingTurn()
                } else if te.stopReason == "stopped" {
                    let hasProgress = !pendingAssistantChunks.isEmpty
                        || !pendingToolCalls.isEmpty
                        || !pendingToolResponses.isEmpty
                        || pendingMessages.count > 1
                    if te.kept == true || hasProgress {
                        finishPendingTurn(forceKeep: true)
                    } else {
                        discardPendingTurn()
                    }
                } else if explicitlyDropped || (aborted && pendingAssistantChunks.isEmpty && pendingToolCalls.isEmpty && pendingToolResponses.isEmpty) {
                    discardPendingTurn()
                } else {
                    finishPendingTurn()
                }

            case .contextCompactionRollback:
                if let snap = preTurnSnapshot {
                    turns = snap.turns
                    compactionSummary = snap.compactionSummary
                    compactionReadFiles = snap.compactionReadFiles
                    compactionModifiedFiles = snap.compactionModifiedFiles
                    midTurnCompacted = false
                }

            case .historyRewind(let rw):
                finishPendingTurn()
                let dropCount = min(rw.removedTurns, turns.count)
                if dropCount > 0 {
                    turns.removeLast(dropCount)
                }

            case .contextCompaction(let c):
                if let summary = c.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                    let activeUser = pendingUser
                    if activeUser != nil {
                        // Mid-turn compaction: drop pre-compaction fragments of the in-flight turn
                        // while keeping `pendingUser` active so subsequent tool/assistant/turn_end
                        // records for this turn still reconstruct cleanly on `--resume`.
                        midTurnCompacted = true
                        pendingMessages = [.user(activeUser!)]
                        pendingAssistantChunks = []
                        pendingToolCalls = []
                        pendingToolResponses = []
                    } else {
                        finishPendingTurn()
                    }
                    compactionSummary = summary
                    compactionReadFiles = c.readFiles ?? []
                    compactionModifiedFiles = c.modifiedFiles ?? []
                    if let keep = c.keptTurns {
                        let clamped = max(0, min(keep, turns.count))
                        turns = clamped > 0 ? Array(turns.suffix(clamped)) : []
                    }
                }

            case .approvalRequest, .approvalResponse, .checkStart, .checkEnd, .unknown:
                break
            }
        }
        if midTurnCompacted && pendingAssistantChunks.isEmpty, let snap = preTurnSnapshot {
            // Process exited or crashed right after mid-turn compaction with no reply.
            turns = snap.turns
            compactionSummary = snap.compactionSummary
            compactionReadFiles = snap.compactionReadFiles
            compactionModifiedFiles = snap.compactionModifiedFiles
            discardPendingTurn()
        } else {
            finishPendingTurn()
        }

        guard let id = sessionId, let model = modelID else { return nil }
        let fallbackTime = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        return LoadedSession(
            id: id,
            filePath: path,
            isLegacyJSON: false,
            name: name,
            cwd: cwd,
            workspace: workspace,
            workspaceMode: workspaceMode,
            modelID: model,
            displayName: displayName,
            edition: edition,
            thinkingLevel: thinkingLevel,
            thinkingVisible: thinkingVisible,
            contextWindow: contextWindow,
            systemPrompt: systemPrompt,
            turns: turns,
            compactionSummary: compactionSummary,
            compactionReadFiles: compactionReadFiles,
            compactionModifiedFiles: compactionModifiedFiles,
            createdAt: createdAt ?? fallbackTime,
            updatedAt: updatedAt > 0 ? updatedAt : fallbackTime
        )
    }

    /// Lists all `.jsonl` transcript files across folder subdirectories, sorted newest first.
    static func discoverTranscriptFiles(in sessionsDirectory: String = defaultSessionsDirectory()) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: sessionsDirectory) else { return [] }
        var found: [(path: String, mtime: TimeInterval)] = []
        for entry in entries {
            let full = (sessionsDirectory as NSString).appendingPathComponent(entry)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                guard let children = try? fm.contentsOfDirectory(atPath: full) else { continue }
                for child in children where child.hasSuffix(".jsonl") {
                    let childPath = (full as NSString).appendingPathComponent(child)
                    let mtime = (try? fm.attributesOfItem(atPath: childPath)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                    found.append((childPath, mtime))
                }
            } else if entry.hasSuffix(".jsonl") {
                let mtime = (try? fm.attributesOfItem(atPath: full)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
                found.append((full, mtime))
            }
        }
        found.sort { $0.mtime > $1.mtime }
        return found.map(\.path)
    }

    /// Chat history is kept on disk indefinitely; nothing automatically deletes saved sessions.
    static func pruneOldFiles(in sessionsDirectory: String = defaultSessionsDirectory(), keep: Int = maxRetainedFiles) {
        _ = (sessionsDirectory, keep)
    }

    /// Creates a brand-new JSONL session forked from `source` so two processes never write
    /// to the same transcript file. Leaves the original transcript untouched on disk.
    static func writeForkedHistory(
        from source: LoadedSession,
        into writer: Writer,
        name: String?,
        cwd: String,
        workspace: String?,
        workspaceMode: String?,
        model: String,
        displayName: String,
        edition: String,
        thinkingLevel: String,
        thinkingVisible: Bool,
        contextWindow: Int,
        toolsEnabled: Bool,
        webEnabled: Bool,
        systemPrompt: String?,
        serverURL: String?
    ) {
        writer.writeSessionHeader(
            name: name ?? source.name,
            cwd: cwd,
            workspace: workspace,
            workspaceMode: workspaceMode,
            model: model,
            displayName: displayName,
            edition: edition,
            thinkingLevel: thinkingLevel,
            thinkingVisible: thinkingVisible,
            contextWindow: contextWindow,
            toolsEnabled: toolsEnabled,
            webEnabled: webEnabled,
            systemPrompt: systemPrompt ?? source.systemPrompt,
            serverURL: serverURL,
            forkedFrom: source.id
        )
        if let summary = source.compactionSummary, !summary.isEmpty {
            writer.writeContextCompaction(
                tokensBefore: 0,
                tokensAfter: ChatCompaction.estimateTokens(for: [.user(summary)]),
                droppedMessages: 0,
                contextWindow: contextWindow,
                reason: "fork",
                summary: summary,
                readFiles: source.compactionReadFiles,
                modifiedFiles: source.compactionModifiedFiles,
                keptTurns: source.turns.count
            )
        }
        for turn in source.turns {
            writer.writeUser(text: turn.userText)
            if !turn.assistantText.isEmpty {
                writer.writeAssistant(text: turn.assistantText)
            }
            writer.writeTurnEnd(
                stopReason: "done",
                usage: Usage(
                    promptTokens: 0,
                    completionTokens: 0,
                    totalTokens: 0,
                    contextUsed: 0,
                    contextWindow: contextWindow
                )
            )
        }
    }

    // MARK: - Coalesced Live Delta Emitter (200 ms or newline)

    /// Streams `thinking_delta` and `assistant_delta` records during a single model step,
    /// coalescing tokens up to `flushInterval` (200 ms) or the next newline (whichever comes first),
    /// and finalizing with the complete `thinking` and `assistant` records carrying the same `itemId`.
    final class LiveDeltaEmitter: @unchecked Sendable {
        static let defaultFlushInterval: TimeInterval = 0.200

        private let lock = NSLock()
        private let writer: Writer
        private let flushInterval: TimeInterval
        private let clock: @Sendable () -> TimeInterval

        private var thinkingItemId: String?
        private var thinkingStartedAt: TimeInterval?
        private var thinkingBuffer: String = ""
        private var thinkingTotal: String = ""
        private var lastThinkingFlushAt: TimeInterval = 0
        private var thinkingFinalized = false

        private var assistantItemId: String?
        private var assistantBuffer: String = ""
        private var assistantTotal: String = ""
        private var lastAssistantFlushAt: TimeInterval = 0
        private var assistantFinalized = false

        init(
            writer: Writer,
            flushInterval: TimeInterval = LiveDeltaEmitter.defaultFlushInterval,
            clock: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSinceReferenceDate }
        ) {
            self.writer = writer
            self.flushInterval = flushInterval
            self.clock = clock
        }

        func pushThinking(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            let now = clock()
            let toEmit: (itemId: String, text: String)? = lock.withLock {
                guard !thinkingFinalized else { return nil }
                if thinkingItemId == nil {
                    thinkingItemId = writer.newItemID()
                    thinkingStartedAt = now
                    lastThinkingFlushAt = now
                }
                thinkingBuffer += chunk
                thinkingTotal += chunk
                if thinkingBuffer.contains("\n") || (now - lastThinkingFlushAt) >= flushInterval {
                    let payload = thinkingBuffer
                    thinkingBuffer = ""
                    lastThinkingFlushAt = now
                    return (thinkingItemId!, payload)
                }
                return nil
            }
            if let emit = toEmit {
                writer.writeThinkingDelta(itemId: emit.itemId, text: emit.text)
            }
        }

        func pushAssistant(_ chunk: String) {
            guard !chunk.isEmpty else { return }
            let now = clock()
            var pendingThinkingDelta: (itemId: String, text: String)? = nil
            var finalThinkingRecord: (itemId: String, text: String, elapsedMs: Double?)? = nil
            var assistantDeltaToEmit: (itemId: String, text: String)? = nil

            lock.withLock {
                // Guarantee all thinking deltas and the completed thinking record precede reply deltas.
                if let tId = thinkingItemId, !thinkingFinalized {
                    if !thinkingBuffer.isEmpty {
                        pendingThinkingDelta = (tId, thinkingBuffer)
                        thinkingBuffer = ""
                        lastThinkingFlushAt = now
                    }
                    let trimmed = thinkingTotal.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let elapsed = thinkingStartedAt.map { max(0, (now - $0) * 1000.0) }
                        finalThinkingRecord = (tId, trimmed, elapsed)
                    }
                    thinkingFinalized = true
                }

                guard !assistantFinalized else { return }
                if assistantItemId == nil {
                    assistantItemId = writer.newItemID()
                    lastAssistantFlushAt = now
                }
                assistantBuffer += chunk
                assistantTotal += chunk
                if assistantBuffer.contains("\n") || (now - lastAssistantFlushAt) >= flushInterval {
                    let payload = assistantBuffer
                    assistantBuffer = ""
                    lastAssistantFlushAt = now
                    assistantDeltaToEmit = (assistantItemId!, payload)
                }
            }

            if let td = pendingThinkingDelta {
                writer.writeThinkingDelta(itemId: td.itemId, text: td.text)
            }
            if let ft = finalThinkingRecord {
                writer.writeThinking(text: ft.text, elapsedMs: ft.elapsedMs, itemId: ft.itemId)
            }
            if let ad = assistantDeltaToEmit {
                writer.writeAssistantDelta(itemId: ad.itemId, text: ad.text)
            }
        }

        /// Flushes any buffered deltas and writes the final `thinking` and `assistant` records
        /// carrying the matching `itemId`s. Safe to call on normal completion, tool call handoff,
        /// or mid-stream Esc cancellation.
        /// Discards buffered deltas for an aborted step (such as an overflowed thinking round
        /// that is about to be compacted and retried) without emitting a finalized record.
        func discardStep() {
            lock.withLock {
                thinkingBuffer = ""
                thinkingTotal = ""
                thinkingFinalized = true
                assistantBuffer = ""
                assistantTotal = ""
                assistantFinalized = true
            }
        }

        func finishStep(
            finalThinking: String? = nil,
            finalAssistant: String? = nil,
            thinkingElapsedMs: Double? = nil,
            assistantRole: String? = nil
        ) {
            let now = clock()
            var pendingThinkingDelta: (itemId: String, text: String)? = nil
            var thinkingFinal: (itemId: String, text: String, elapsedMs: Double?)? = nil
            var pendingAssistantDelta: (itemId: String, text: String)? = nil
            var assistantFinal: (itemId: String, text: String)? = nil

            lock.withLock {
                if !thinkingFinalized {
                    if let tId = thinkingItemId, !thinkingBuffer.isEmpty {
                        pendingThinkingDelta = (tId, thinkingBuffer)
                        thinkingBuffer = ""
                    }
                    let text = (finalThinking ?? thinkingTotal).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let id = thinkingItemId ?? writer.newItemID()
                        thinkingItemId = id
                        let elapsed = thinkingElapsedMs ?? thinkingStartedAt.map { max(0, (now - $0) * 1000.0) }
                        thinkingFinal = (id, text, elapsed)
                    }
                    thinkingFinalized = true
                }

                if !assistantFinalized {
                    if let aId = assistantItemId, !assistantBuffer.isEmpty {
                        pendingAssistantDelta = (aId, assistantBuffer)
                        assistantBuffer = ""
                    }
                    let text = (finalAssistant ?? assistantTotal).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let id = assistantItemId ?? writer.newItemID()
                        assistantItemId = id
                        assistantFinal = (id, text)
                    }
                    assistantFinalized = true
                }
            }

            if let td = pendingThinkingDelta {
                writer.writeThinkingDelta(itemId: td.itemId, text: td.text)
            }
            if let ft = thinkingFinal {
                writer.writeThinking(text: ft.text, elapsedMs: ft.elapsedMs, itemId: ft.itemId)
            }
            if let ad = pendingAssistantDelta {
                writer.writeAssistantDelta(itemId: ad.itemId, text: ad.text)
            }
            if let fa = assistantFinal {
                writer.writeAssistant(text: fa.text, itemId: fa.itemId, role: assistantRole)
            }
        }
    }

    // MARK: - Helpers for Attachments & Workspace Edit Metadata

    static func attachment(from loaded: LLMFileAttachments.LoadedFile) -> Attachment {
        let ext = (loaded.displayPath as NSString).pathExtension.lowercased()
        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tiff"]
        let isImage = imageExts.contains(ext)
        let mime: String? = isImage ? "image/\(ext == "jpg" ? "jpeg" : ext)" : "text/plain"
        return Attachment(
            path: WorkspaceConfig.expandPath(loaded.displayPath),
            displayPath: loaded.displayPath,
            kind: isImage ? "image" : "file",
            mimeType: mime,
            byteCount: loaded.byteCount,
            truncated: loaded.truncated
        )
    }

    static func editMetadata(
        for mutation: WorkspaceScope.PlannedMutation,
        snapshotId: String?
    ) -> WorkspaceEditMetadata {
        let path: String
        let preview: WorkspaceDiff.Preview
        switch mutation {
        case .edit(let plan):
            path = plan.relativePath
            preview = plan.preview
        case .write(let plan):
            path = plan.relativePath
            preview = plan.preview
        }
        let numbered = preview.allLines.compactMap(\.lineNumber)
        let startLine = numbered.min()
        let endLine = numbered.max()
        let diffText = formatUnifiedDiff(preview.allLines)
        return WorkspaceEditMetadata(
            path: path,
            startLine: startLine,
            endLine: endLine,
            addedLines: preview.added,
            removedLines: preview.removed,
            diff: diffText,
            snapshotId: snapshotId
        )
    }

    static func formatUnifiedDiff(_ lines: [ToolPreviewLine]) -> String {
        lines.map { line in
            switch line.kind {
            case .meta: return line.text
            case .context: return " \(line.text)"
            case .added: return "+\(line.text)"
            case .removed: return "-\(line.text)"
            case .plain: return line.text
            }
        }.joined(separator: "\n")
    }
}
