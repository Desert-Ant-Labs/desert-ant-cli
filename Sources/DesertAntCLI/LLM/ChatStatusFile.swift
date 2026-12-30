import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Atomic per-process live status file for `da chat` (`~/.cache/desert-ant/status/<pid>.json`).
///
/// Gives external harnesses and local tools structured, zero-screen-scraping visibility into a running
/// `da chat` session: active phase, turn/phase/progress millisecond timestamps, streaming token
/// count, queued follow-up messages, active tool call id, structured approval/choice prompts
/// with untruncated line-numbered diffs, and notices/errors.
enum ChatStatusFile {
    static let schemaVersion = 1

    enum State: String, Codable, Equatable, Sendable {
        case idle
        case downloading
        case waitingForServer = "waiting_for_server"
        case loadingModel = "loading_model"
        case readingPrompt = "reading_prompt"
        case readingResults = "reading_results"
        case thinking
        case responding
        case runningTool = "running_tool"
        case compacting
        case awaitingApproval = "awaiting_approval"
        case error

        var isWorking: Bool {
            switch self {
            case .idle, .error, .awaitingApproval:
                return false
            case .downloading, .waitingForServer, .loadingModel, .readingPrompt, .readingResults,
                 .thinking, .responding, .runningTool, .compacting:
                return true
            }
        }

        /// States where the backend is legitimately busy (loading weights, prefilling prompt,
        /// or compacting) without emitting tokens yet, so heartbeats advance `lastProgressAt`.
        var advancesProgressOnHeartbeat: Bool {
            switch self {
            case .downloading, .waitingForServer, .loadingModel, .readingPrompt, .readingResults, .compacting:
                return true
            default:
                return false
            }
        }
    }

    struct ActiveTool: Codable, Equatable, Sendable {
        let callId: String
        let name: String
        let summary: String?
        let startedAt: Int64
    }

    struct PromptOption: Codable, Equatable, Sendable {
        let key: String
        let label: String
    }

    struct DiffLine: Codable, Equatable, Sendable {
        /// `"+"`, `"-"`, `" "`, or `"gap"` (for `...` separators between hunks).
        let op: String
        let line: Int?
        let text: String?
    }

    struct ActivePrompt: Codable, Equatable, Sendable {
        /// `"approval"` or `"choice"`.
        let kind: String
        let callId: String?
        let question: String
        let options: [PromptOption]
        let file: String?
        let context: [String]?
        let diff: [DiffLine]?
    }

    /// The check of the last answer. The chat is `idle` meanwhile, because the person can type.
    struct ActiveCheck: Codable, Equatable, Sendable {
        let turnId: String?
        let files: [String]
        /// `"running"`, or `"waiting"` for a correction that asks once the input line is empty.
        let phase: String
    }

    /// Live Desert Ant Scout companion state for folder sessions (`da chat --dir`).
    struct ScoutStatus: Codable, Equatable, Sendable {
        /// `"embedded"`, `"external"`, or `"off"`.
        let mode: String
        let loaded: Bool
        let downloading: Bool
        let downloadProgress: Double?
        let contextWindow: Int?
        let backend: String?
        let calls: Int
        let successes: Int
        let unavailableReason: String?
        let summary: String

        static func from(_ snap: ScoutRuntime.StatusSnapshot) -> ScoutStatus {
            let mode: String
            switch snap.decision {
            case .embedded: mode = "embedded"
            case .externalHTTP: mode = "external"
            case .disabled: mode = "off"
            }
            return ScoutStatus(
                mode: mode,
                loaded: snap.isLoaded,
                downloading: snap.isDownloading,
                downloadProgress: snap.downloadProgress,
                contextWindow: snap.contextWindow,
                backend: snap.activeBackend,
                calls: snap.stats.calls,
                successes: snap.stats.successes,
                unavailableReason: snap.unavailableReason,
                summary: snap.oneLineSummary
            )
        }
    }

    struct StatusLock: Codable, Equatable, Sendable {
        let id: String
        let relativePath: String
        let startLine: Int
        let endLine: Int
        let label: String?
        let anchorText: String
        let lockedText: String?
        let source: String
        let createdAt: String?

        static func from(_ lock: WorkspaceLock) -> StatusLock {
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            iso.timeZone = TimeZone(secondsFromGMT: 0)
            return StatusLock(
                id: lock.id,
                relativePath: lock.relativePath,
                startLine: lock.startLine,
                endLine: lock.endLine,
                label: lock.label,
                anchorText: lock.anchorText,
                lockedText: lock.lockedText,
                source: lock.source.rawValue,
                createdAt: iso.string(from: lock.createdAt)
            )
        }
    }

    struct Snapshot: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let schema: Int
        let cliVersion: String
        let capabilities: [String]
        let pid: Int32
        var sessionId: String?
        var transcript: String?
        var transcriptPath: String?
        var dir: String?
        var workspaceKind: String?
        var name: String?
        var server: String
        var state: State
        var working: Bool
        var label: String?
        var detail: String?
        var progress: Double?
        var tokens: Int
        var turnStartedAt: Int64?
        var phaseStartedAt: Int64?
        var lastProgressAt: Int64?
        var updatedAt: Int64
        var model: String?
        var displayName: String?
        var edition: String?
        var contextUsed: Int?
        var contextWindow: Int?
        var maxContextWindow: Int?
        var contextMode: String?
        var contextNote: String?
        var thinking: Bool?
        var hasSystemPrompt: Bool?
        var webEnabled: Bool?
        var toolsEnabled: Bool?
        var maxTokens: Int?
        var temperature: Double?
        var autoEdit: Bool?
        var autoEditScope: String?
        var mode: String?
        var webAlwaysAllow: Bool?
        var projectAllowCount: Int?
        var projectAllowRules: [String]?
        var protectedPaths: [String]?
        var locks: [StatusLock]?
        var skills: [SkillRegistry.SkillSummary]?
        var queued: [String]
        var tool: ActiveTool?
        var prompt: ActivePrompt?
        var notice: String?
        var checkEnabled: Bool?
        var check: ActiveCheck?
        var scoutEnabled: Bool?
        var scout: ScoutStatus?

        enum CodingKeys: String, CodingKey {
            case schemaVersion, schema, cliVersion, capabilities, pid, sessionId, transcript, transcriptPath
            case dir, workspaceKind, name, server, state, working, label, detail, progress, tokens
            case turnStartedAt, phaseStartedAt, lastProgressAt, updatedAt, model, displayName, edition
            case contextUsed, contextWindow, maxContextWindow, contextMode, contextNote
            case thinking, hasSystemPrompt, webEnabled, toolsEnabled, maxTokens, temperature
            case autoEdit, autoEditScope, mode, webAlwaysAllow, projectAllowCount, projectAllowRules
            case protectedPaths, locks, skills, queued, tool, prompt, notice, checkEnabled, check
            case scoutEnabled, scout
        }

        init(
            schemaVersion: Int = ChatStatusFile.schemaVersion,
            schema: Int = ChatStatusFile.schemaVersion,
            cliVersion: String = Version.cli,
            capabilities: [String] = ChatSlashCommands.integrationCapabilities,
            pid: Int32,
            sessionId: String?,
            transcript: String?,
            transcriptPath: String? = nil,
            dir: String?,
            workspaceKind: String?,
            name: String?,
            server: String,
            state: State,
            working: Bool,
            label: String?,
            detail: String?,
            progress: Double?,
            tokens: Int,
            turnStartedAt: Int64?,
            phaseStartedAt: Int64?,
            lastProgressAt: Int64?,
            updatedAt: Int64,
            model: String?,
            displayName: String?,
            edition: String?,
            contextUsed: Int?,
            contextWindow: Int?,
            maxContextWindow: Int?,
            contextMode: String?,
            contextNote: String?,
            thinking: Bool? = nil,
            hasSystemPrompt: Bool? = nil,
            webEnabled: Bool?,
            toolsEnabled: Bool?,
            maxTokens: Int?,
            temperature: Double?,
            autoEdit: Bool?,
            autoEditScope: String?,
            mode: String?,
            webAlwaysAllow: Bool?,
            projectAllowCount: Int?,
            projectAllowRules: [String]?,
            protectedPaths: [String]?,
            locks: [StatusLock]? = nil,
            skills: [SkillRegistry.SkillSummary]?,
            queued: [String],
            tool: ActiveTool?,
            prompt: ActivePrompt?,
            notice: String?
        ) {
            self.schemaVersion = schemaVersion
            self.schema = schema
            self.cliVersion = cliVersion
            self.capabilities = capabilities
            self.pid = pid
            self.sessionId = sessionId
            self.transcript = transcript
            self.transcriptPath = transcriptPath ?? transcript
            self.dir = dir
            self.workspaceKind = workspaceKind
            self.name = name
            self.server = server
            self.state = state
            self.working = working
            self.label = label
            self.detail = detail
            self.progress = progress
            self.tokens = tokens
            self.turnStartedAt = turnStartedAt
            self.phaseStartedAt = phaseStartedAt
            self.lastProgressAt = lastProgressAt
            self.updatedAt = updatedAt
            self.model = model
            self.displayName = displayName
            self.edition = edition
            self.contextUsed = contextUsed
            self.contextWindow = contextWindow
            self.maxContextWindow = maxContextWindow
            self.contextMode = contextMode
            self.contextNote = contextNote
            self.thinking = thinking
            self.hasSystemPrompt = hasSystemPrompt
            self.webEnabled = webEnabled
            self.toolsEnabled = toolsEnabled
            self.maxTokens = maxTokens
            self.temperature = temperature
            self.autoEdit = autoEdit
            self.autoEditScope = autoEditScope
            self.mode = mode
            self.webAlwaysAllow = webAlwaysAllow
            self.projectAllowCount = projectAllowCount
            self.projectAllowRules = projectAllowRules
            self.protectedPaths = protectedPaths
            self.locks = locks
            self.skills = skills
            self.queued = queued
            self.tool = tool
            self.prompt = prompt
            self.notice = notice
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schema = try c.decodeIfPresent(Int.self, forKey: .schema) ?? ChatStatusFile.schemaVersion
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? self.schema
            self.cliVersion = try c.decodeIfPresent(String.self, forKey: .cliVersion) ?? Version.cli
            self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities) ?? []
            self.pid = try c.decode(Int32.self, forKey: .pid)
            self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
            let legacyT = try c.decodeIfPresent(String.self, forKey: .transcript)
            let canonicalT = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
            self.transcript = legacyT ?? canonicalT
            self.transcriptPath = canonicalT ?? legacyT
            self.dir = try c.decodeIfPresent(String.self, forKey: .dir)
            self.workspaceKind = try c.decodeIfPresent(String.self, forKey: .workspaceKind)
            self.name = try c.decodeIfPresent(String.self, forKey: .name)
            self.server = try c.decode(String.self, forKey: .server)
            self.state = try c.decode(State.self, forKey: .state)
            self.working = try c.decode(Bool.self, forKey: .working)
            self.label = try c.decodeIfPresent(String.self, forKey: .label)
            self.detail = try c.decodeIfPresent(String.self, forKey: .detail)
            self.progress = try c.decodeIfPresent(Double.self, forKey: .progress)
            self.tokens = try c.decode(Int.self, forKey: .tokens)
            self.turnStartedAt = try c.decodeIfPresent(Int64.self, forKey: .turnStartedAt)
            self.phaseStartedAt = try c.decodeIfPresent(Int64.self, forKey: .phaseStartedAt)
            self.lastProgressAt = try c.decodeIfPresent(Int64.self, forKey: .lastProgressAt)
            self.updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
            self.model = try c.decodeIfPresent(String.self, forKey: .model)
            self.displayName = try c.decodeIfPresent(String.self, forKey: .displayName)
            self.edition = try c.decodeIfPresent(String.self, forKey: .edition)
            self.contextUsed = try c.decodeIfPresent(Int.self, forKey: .contextUsed)
            self.contextWindow = try c.decodeIfPresent(Int.self, forKey: .contextWindow)
            self.maxContextWindow = try c.decodeIfPresent(Int.self, forKey: .maxContextWindow)
            self.contextMode = try c.decodeIfPresent(String.self, forKey: .contextMode)
            self.contextNote = try c.decodeIfPresent(String.self, forKey: .contextNote)
            self.thinking = try c.decodeIfPresent(Bool.self, forKey: .thinking)
            self.hasSystemPrompt = try c.decodeIfPresent(Bool.self, forKey: .hasSystemPrompt)
            self.webEnabled = try c.decodeIfPresent(Bool.self, forKey: .webEnabled)
            self.toolsEnabled = try c.decodeIfPresent(Bool.self, forKey: .toolsEnabled)
            self.maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
            self.temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
            self.autoEdit = try c.decodeIfPresent(Bool.self, forKey: .autoEdit)
            self.autoEditScope = try c.decodeIfPresent(String.self, forKey: .autoEditScope)
            self.checkEnabled = try c.decodeIfPresent(Bool.self, forKey: .checkEnabled)
            self.check = try c.decodeIfPresent(ActiveCheck.self, forKey: .check)
            self.scoutEnabled = try c.decodeIfPresent(Bool.self, forKey: .scoutEnabled)
            self.scout = try c.decodeIfPresent(ScoutStatus.self, forKey: .scout)
            self.mode = try c.decodeIfPresent(String.self, forKey: .mode)
            self.webAlwaysAllow = try c.decodeIfPresent(Bool.self, forKey: .webAlwaysAllow)
            self.projectAllowCount = try c.decodeIfPresent(Int.self, forKey: .projectAllowCount)
            self.projectAllowRules = try c.decodeIfPresent([String].self, forKey: .projectAllowRules)
            self.protectedPaths = try c.decodeIfPresent([String].self, forKey: .protectedPaths)
            self.locks = try c.decodeIfPresent([StatusLock].self, forKey: .locks)
            self.skills = try c.decodeIfPresent([SkillRegistry.SkillSummary].self, forKey: .skills)
            self.queued = try c.decodeIfPresent([String].self, forKey: .queued) ?? []
            self.tool = try c.decodeIfPresent(ActiveTool.self, forKey: .tool)
            self.prompt = try c.decodeIfPresent(ActivePrompt.self, forKey: .prompt)
            self.notice = try c.decodeIfPresent(String.self, forKey: .notice)
        }
    }

    static func defaultDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        (DownloadState.cliCacheBaseDirectory(env: env) as NSString)
            .appendingPathComponent("status")
    }

    static func filePath(
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        directory: String = defaultDirectory()
    ) -> String {
        (directory as NSString).appendingPathComponent("\(pid).json")
    }

    static func nowEpochMs(_ date: Date = Date()) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000.0).rounded())
    }

    /// Removes any leftover `<pid>.json` files whose process is no longer alive.
    static func reapStaleFiles(in directory: String = defaultDirectory()) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return }
        for name in entries where name.hasSuffix(".json") {
            let stem = String(name.dropLast(5))
            guard let pid = Int(stem), pid > 0 else { continue }
            if !DownloadState.isProcessAlive(pid) {
                try? fm.removeItem(atPath: (directory as NSString).appendingPathComponent(name))
            }
        }
    }

    /// Converts `ToolPreviewLine` arrays into structured `DiffLine` entries without wrapping long lines.
    static func makeDiffLines(from previewLines: [ToolPreviewLine]) -> [DiffLine] {
        var out: [DiffLine] = []
        out.reserveCapacity(previewLines.count)
        for line in previewLines {
            switch line.kind {
            case .added:
                out.append(DiffLine(op: "+", line: line.lineNumber, text: line.text))
            case .removed:
                out.append(DiffLine(op: "-", line: line.lineNumber, text: line.text))
            case .context:
                out.append(DiffLine(op: " ", line: line.lineNumber, text: line.text))
            case .meta:
                if line.text.trimmingCharacters(in: .whitespaces) == "..." {
                    out.append(DiffLine(op: "gap", line: nil, text: nil))
                }
            case .plain:
                break
            }
        }
        return out
    }

    /// Extracts plain/meta non-diff lines for approval context (such as URLs or git command summaries).
    static func makeContextLines(from previewLines: [ToolPreviewLine], fallbackPreview: String?) -> [String]? {
        var lines: [String] = []
        for line in previewLines {
            if line.kind == .plain || (line.kind == .meta && line.text.trimmingCharacters(in: .whitespaces) != "...") {
                let clean = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { lines.append(clean) }
            }
        }
        if lines.isEmpty, let fallback = fallbackPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
            lines = fallback
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { raw in
                    // Preserve leading indentation (e.g. Python heredoc scripts) while stripping trailing spaces.
                    var s = String(raw)
                    while s.last == " " || s.last == "\t" { s.removeLast() }
                    return s
                }
        }
        return lines.isEmpty ? nil : lines
    }

    /// Produces a short, plain-English summary of an active tool call for status files
    /// (for example `"Editing stats.py"`, `"Reading README.md"`, or `"Running git status"`)
    /// instead of raw JSON arguments.
    static func formatToolSummary(name: String, arguments: ToolJSONValue) -> String {
        let obj: [String: ToolJSONValue] = {
            if case .object(let dict) = arguments { return dict }
            return [:]
        }()
        func stringArg(_ keys: String...) -> String? {
            for k in keys {
                if case .string(let s) = obj[k] {
                    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
            }
            return nil
        }
        func boolArg(_ key: String) -> Bool {
            if case .bool(let b) = obj[key] { return b }
            return false
        }
        func displayPath(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "." || trimmed.isEmpty { return "workspace" }
            let last = (trimmed as NSString).lastPathComponent
            return last.isEmpty ? trimmed : last
        }
        func truncate(_ text: String, maxChars: Int = 36) -> String {
            guard text.count > maxChars else { return text }
            return String(text.prefix(maxChars - 1)) + "…"
        }

        switch name {
        case "workspace_edit_file":
            if let p = stringArg("path", "file") { return "Editing \(displayPath(p))" }
            return "Editing file"
        case AntCanvasBridge.renderReportToolName:
            if let p = stringArg("path", "output_path") { return "Rendering report \(displayPath(p))" }
            return "Rendering HTML report"
        case DocumentWorkspaceBridge.editToolName:
            if let p = stringArg("path", "file") { return "Editing document \(displayPath(p))" }
            return "Editing document"
        case "workspace_write_file":
            let verb = boolArg("append") ? "Appending to" : "Writing"
            if let p = stringArg("path", "file") { return "\(verb) \(displayPath(p))" }
            return boolArg("append") ? "Appending to file" : "Writing file"
        case "workspace_read_file":
            if let p = stringArg("path", "file") { return "Reading \(displayPath(p))" }
            return "Reading file"
        case "workspace_list_files":
            if let p = stringArg("path", "dir"), p != "." { return "Listing \(displayPath(p))" }
            return "Listing files"
        case "workspace_search_files":
            let symbols = boolArg("symbols")
            if let q = stringArg("query", "pattern") {
                return symbols ? "Finding symbols for \(truncate(q))" : "Searching for \(truncate(q))"
            }
            return symbols ? "Finding symbols" : "Searching files"
        case "workspace_git":
            if let action = stringArg("action", "operation") {
                let cleanAction = action.replacingOccurrences(of: "_", with: " ")
                if let p = stringArg("path") {
                    return "Running git \(cleanAction) on \(displayPath(p))"
                }
                return "Running git \(cleanAction)"
            }
            return "Running git"
        case "web_search":
            if let q = stringArg("query") {
                return "Searching web for \(truncate(q))"
            }
            return "Searching the web"
        case "web_fetch":
            if let raw = stringArg("url"), let host = URL(string: raw)?.host, !host.isEmpty {
                return "Fetching \(host)"
            }
            return "Fetching web page"
        case WorkspaceRunner.toolName:
            if let cmd = stringArg("command") {
                return "Running \(truncate(cmd))"
            }
            return "Running command"
        case SpecialistDispatcher.toolName:
            if let s = stringArg("specialist", "model", "id") {
                let title = s.prefix(1).uppercased() + s.dropFirst()
                return "Running \(title)"
            }
            return "Running specialist"
        default:
            if let specialistID = SpecialistToolRegistry.resolveSpecialistID(from: name) {
                let title = specialistID.prefix(1).uppercased() + specialistID.dropFirst()
                return "Running \(title)"
            }
            let readable = name.replacingOccurrences(of: "_", with: " ")
            return "Running \(readable)"
        }
    }

    /// Parses human-readable choice strings from `ToolPermissions` (e.g. `"y yes"`, `"a yes to foo.md for this session"`)
    /// into structured `{ key, label }` prompt options.
    static func makePromptOptions(from choices: [String]) -> [PromptOption] {
        choices.compactMap { raw -> PromptOption? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let space = trimmed.firstIndex(of: " ") {
                let key = String(trimmed[..<space])
                let rest = String(trimmed[trimmed.index(after: space)...]).trimmingCharacters(in: .whitespaces)
                let label = rest.isEmpty ? key : (rest.prefix(1).uppercased() + rest.dropFirst())
                return PromptOption(key: key, label: label)
            }
            return PromptOption(key: trimmed, label: trimmed)
        }
    }

    /// Thread-safe, atomic writer for one `da chat` process's `status/<pid>.json`.
    /// Throttles high-frequency token/progress flushes to ~4 Hz (250 ms) while writing
    /// immediately on state transitions, tool changes, prompts, queues, and notices,
    /// and maintains a 4-second heartbeat while `working == true`.
    final class Writer: @unchecked Sendable {
        let path: String
        private let directory: String
        private let lock = NSLock()
        private let fileLock = NSLock()
        private let ioQueue = DispatchQueue(label: "com.desertant.chat.status", qos: .utility)
        private let minStreamingIntervalMs: Int64
        private var snapshot: Snapshot
        private var lastWriteMs: Int64 = 0
        private var pendingFlush = false
        private var heartbeatTimer: DispatchSourceTimer?
        #if !os(Windows)
        private var hupSource: DispatchSourceSignal?
        private var termSource: DispatchSourceSignal?
        #endif
        private var closed = false

        init(
            pid: Int32 = ProcessInfo.processInfo.processIdentifier,
            directory: String = ChatStatusFile.defaultDirectory(),
            minStreamingIntervalMs: Int64 = 250,
            heartbeatSeconds: TimeInterval = 4.0,
            installSignalCleanup: Bool = true
        ) {
            self.directory = directory
            self.path = ChatStatusFile.filePath(pid: pid, directory: directory)
            self.minStreamingIntervalMs = max(0, minStreamingIntervalMs)
            ChatStatusFile.reapStaleFiles(in: directory)
            let now = ChatStatusFile.nowEpochMs()
            self.snapshot = Snapshot(
                schema: ChatStatusFile.schemaVersion,
                pid: pid,
                sessionId: nil,
                transcript: nil,
                dir: nil,
                workspaceKind: nil,
                name: nil,
                server: "local",
                state: .idle,
                working: false,
                label: nil,
                detail: nil,
                progress: nil,
                tokens: 0,
                turnStartedAt: nil,
                phaseStartedAt: nil,
                lastProgressAt: nil,
                updatedAt: now,
                model: nil,
                displayName: nil,
                edition: nil,
                contextUsed: nil,
                contextWindow: nil,
                maxContextWindow: nil,
                contextMode: nil,
                contextNote: nil,
                webEnabled: nil,
                toolsEnabled: nil,
                maxTokens: nil,
                temperature: nil,
                autoEdit: nil,
                autoEditScope: nil,
                mode: nil,
                webAlwaysAllow: nil,
                projectAllowCount: nil,
                projectAllowRules: nil,
                protectedPaths: nil,
                skills: nil,
                queued: [],
                tool: nil,
                prompt: nil,
                notice: nil
            )
            if heartbeatSeconds > 0 {
                let t = DispatchSource.makeTimerSource(queue: ioQueue)
                t.schedule(deadline: .now() + heartbeatSeconds, repeating: heartbeatSeconds)
                t.setEventHandler { [weak self] in
                    self?.heartbeat()
                }
                heartbeatTimer = t
                t.resume()
            }
            #if !os(Windows)
            if installSignalCleanup {
                func makeSource(_ sig: Int32) -> DispatchSourceSignal {
                    signal(sig, SIG_IGN)
                    let src = DispatchSource.makeSignalSource(signal: sig, queue: ioQueue)
                    src.setEventHandler { [weak self] in
                        self?.remove()
                        signal(sig, SIG_DFL)
                        // Dispatch blocks signals on its threads on Linux, and the chat would never end.
                        var own = sigset_t()
                        sigemptyset(&own)
                        sigaddset(&own, sig)
                        pthread_sigmask(SIG_UNBLOCK, &own, nil)
                        raise(sig)
                    }
                    src.resume()
                    return src
                }
                hupSource = makeSource(SIGHUP)
                termSource = makeSource(SIGTERM)
            }
            #endif
        }

        deinit {
            heartbeatTimer?.cancel()
            #if !os(Windows)
            hupSource?.cancel()
            termSource?.cancel()
            #endif
        }

        func currentSnapshot() -> Snapshot {
            lock.withLock { snapshot }
        }

        /// Updates session metadata (`sessionId`, `transcript`, `dir`, `name`, `server`, `model`,
        /// `displayName`, `edition`, `contextUsed`, `contextWindow`, `maxContextWindow`, `contextNote`)
        /// and writes immediately.
        func updateMetadata(
            sessionId: String? = nil,
            transcript: String? = nil,
            dir: String?? = nil,
            workspaceKind: String?? = nil,
            name: String?? = nil,
            server: String? = nil,
            model: String? = nil,
            displayName: String? = nil,
            edition: String? = nil,
            contextUsed: Int? = nil,
            contextWindow: Int? = nil,
            maxContextWindow: Int?? = nil,
            contextMode: String? = nil,
            contextNote: String?? = nil,
            thinking: Bool? = nil,
            hasSystemPrompt: Bool? = nil,
            webEnabled: Bool? = nil,
            toolsEnabled: Bool? = nil,
            maxTokens: Int?? = nil,
            temperature: Double? = nil,
            autoEdit: Bool? = nil,
            autoEditScope: String? = nil,
            mode: String? = nil,
            webAlwaysAllow: Bool? = nil,
            projectAllowCount: Int? = nil,
            projectAllowRules: [String]? = nil,
            protectedPaths: [String]? = nil,
            locks: [StatusLock]? = nil,
            skills: [SkillRegistry.SkillSummary]? = nil,
            checkEnabled: Bool? = nil,
            scoutEnabled: Bool? = nil,
            scout: ScoutStatus?? = nil
        ) {
            mutate(immediate: true) { s, _ in
                if let sessionId { s.sessionId = sessionId }
                if let transcript {
                    s.transcript = transcript
                    s.transcriptPath = transcript
                }
                if let dir { s.dir = dir }
                if let workspaceKind { s.workspaceKind = workspaceKind }
                if let name { s.name = name }
                if let server { s.server = server.isEmpty ? "local" : server }
                if let model { s.model = model }
                if let displayName { s.displayName = displayName }
                if let edition { s.edition = edition }
                if let contextUsed { s.contextUsed = contextUsed }
                if let contextWindow { s.contextWindow = contextWindow }
                if let maxContextWindow { s.maxContextWindow = maxContextWindow }
                if let contextMode { s.contextMode = contextMode }
                if let contextNote { s.contextNote = contextNote }
                if let thinking { s.thinking = thinking }
                if let hasSystemPrompt { s.hasSystemPrompt = hasSystemPrompt }
                if let webEnabled { s.webEnabled = webEnabled }
                if let toolsEnabled { s.toolsEnabled = toolsEnabled }
                if let maxTokens { s.maxTokens = maxTokens }
                if let temperature { s.temperature = temperature }
                if let autoEdit { s.autoEdit = autoEdit }
                if let autoEditScope { s.autoEditScope = autoEditScope }
                if let mode { s.mode = mode }
                if let webAlwaysAllow { s.webAlwaysAllow = webAlwaysAllow }
                if let projectAllowCount { s.projectAllowCount = projectAllowCount }
                if let projectAllowRules { s.projectAllowRules = projectAllowRules }
                if let protectedPaths { s.protectedPaths = protectedPaths }
                if let locks { s.locks = locks }
                if let skills { s.skills = skills }
                if let checkEnabled { s.checkEnabled = checkEnabled }
                if let scoutEnabled { s.scoutEnabled = scoutEnabled }
                if let scout { s.scout = scout }
            }
        }

        /// Updates only the live Desert Ant Scout status snapshot (e.g. after lazy load or idle unload).
        func updateScout(_ scout: ScoutStatus?) {
            mutate(immediate: true) { s, _ in
                s.scout = scout
            }
        }

        /// Updates the live context token count mid-turn (after each model step or compaction)
        /// without altering the active working phase.
        func setContext(used: Int, window: Int? = nil) {
            mutate(immediate: true) { s, _ in
                s.contextUsed = max(0, used)
                if let window, window > 0 { s.contextWindow = window }
            }
        }

        /// Updates cold-start download or weight loading progress from `Progress.update`.
        func updateStartupProgress(fraction: Double?, rawLabel: String) {
            let trimmed = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let isDownload = trimmed.lowercased().hasPrefix("downloading")
            let parts = trimmed.components(separatedBy: "  ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let head = parts.first ?? trimmed
            var detail: String? = parts.count > 1 ? parts.dropFirst().joined(separator: " ") : nil
            let clampedFrac = fraction.map { max(0.0, min(1.0, $0)) }
            if detail == nil, let f = clampedFrac {
                detail = "\(Int((f * 100.0).rounded()))%"
            }
            let targetState: State = isDownload ? .downloading : .loadingModel
            let isTransition = lock.withLock { snapshot.state != targetState }
            mutate(immediate: isTransition) { s, now in
                let changedState = s.state != targetState
                s.state = targetState
                s.working = true
                s.label = head
                s.detail = detail
                s.progress = clampedFrac
                s.notice = nil
                if s.turnStartedAt == nil { s.turnStartedAt = now }
                if changedState || s.phaseStartedAt == nil { s.phaseStartedAt = now }
                s.lastProgressAt = now
            }
        }

        /// Marks the start of a new user turn.
        func beginTurn(
            state: State,
            label: String,
            detail: String? = nil,
            progress: Double? = nil,
            startedAtMs: Int64? = nil
        ) {
            mutate(immediate: true) { s, now in
                let ts = startedAtMs ?? now
                s.state = state
                s.working = state.isWorking
                s.label = label
                s.detail = detail
                s.progress = progress
                s.tokens = 0
                s.turnStartedAt = ts
                s.phaseStartedAt = now
                s.lastProgressAt = now
                s.tool = nil
                s.prompt = nil
                s.notice = nil
            }
        }

        /// Transitions to a new phase within the active turn (immediate write when state changes,
        /// throttled when only detail/progress changes within the same state).
        func setPhase(
            _ state: State,
            label: String? = nil,
            detail: String? = nil,
            progress: Double? = nil,
            clearTool: Bool = true
        ) {
            let isTransition = lock.withLock { snapshot.state != state || snapshot.prompt != nil || (clearTool && snapshot.tool != nil) }
            mutate(immediate: isTransition) { s, now in
                let changedState = s.state != state
                s.state = state
                s.working = state.isWorking
                if let label { s.label = label }
                s.detail = detail
                s.progress = progress
                if clearTool { s.tool = nil }
                s.prompt = nil
                if state != .error { s.notice = nil }
                if s.turnStartedAt == nil && state.isWorking { s.turnStartedAt = now }
                if changedState || s.phaseStartedAt == nil { s.phaseStartedAt = now }
                s.lastProgressAt = now
            }
        }

        /// Updates streaming token count and optionally transitions between `thinking` / `responding`.
        func updateStreaming(state: State, label: String? = nil, tokens: Int) {
            let isTransition = lock.withLock { snapshot.state != state }
            mutate(immediate: isTransition) { s, now in
                let changedState = s.state != state
                s.state = state
                s.working = true
                if let label { s.label = label }
                s.detail = nil
                s.progress = nil
                s.tokens = max(s.tokens, tokens)
                s.tool = nil
                s.prompt = nil
                if s.turnStartedAt == nil { s.turnStartedAt = now }
                if changedState || s.phaseStartedAt == nil { s.phaseStartedAt = now }
                s.lastProgressAt = now
            }
        }

        /// Rotates the display label in-place while still in `expectedState`, preserving `phaseStartedAt`.
        func updateLabel(_ label: String, expectedState: State) {
            let matches = lock.withLock { snapshot.state == expectedState && snapshot.label != label }
            guard matches else { return }
            mutate(immediate: true) { s, now in
                guard s.state == expectedState else { return }
                s.label = label
                s.lastProgressAt = now
            }
        }

        /// Records an actively executing tool call.
        func beginTool(callId: String, name: String, summary: String?) {
            mutate(immediate: true) { s, now in
                s.state = .runningTool
                s.working = true
                s.label = summary.map { "\($0)" } ?? name
                s.detail = nil
                s.progress = nil
                s.prompt = nil
                s.tool = ActiveTool(callId: callId, name: name, summary: summary, startedAt: now)
                if s.turnStartedAt == nil { s.turnStartedAt = now }
                s.phaseStartedAt = now
                s.lastProgressAt = now
            }
        }

        /// Clears the active tool once it returns.
        func endTool(callId: String) {
            mutate(immediate: true) { s, now in
                if s.tool?.callId == callId {
                    s.tool = nil
                }
                s.lastProgressAt = now
            }
        }

        /// Normalizes a prompt question for structured display by stripping any terminal `"? "` prefix.
        static func cleanPromptQuestion(_ raw: String) -> String {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("? ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if s.hasPrefix("?") {
                s = String(s.dropFirst(1)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return s
        }

        /// Capitalizes the first character of a prompt option label (`"yes"` -> `"Yes"`).
        static func capitalizeLabel(_ raw: String) -> String {
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return s }
            return s.prefix(1).uppercased() + s.dropFirst()
        }

        /// Publishes a pending approval or interactive choice prompt so Swarm can render it directly.
        func setPrompt(_ prompt: ActivePrompt) {
            let cleanQuestion = Self.cleanPromptQuestion(prompt.question)
            let normalizedPrompt = ActivePrompt(
                kind: prompt.kind,
                callId: prompt.callId,
                question: cleanQuestion,
                options: prompt.options.map { PromptOption(key: $0.key, label: Self.capitalizeLabel($0.label)) },
                file: prompt.file,
                context: prompt.context,
                diff: prompt.diff
            )
            mutate(immediate: true) { s, now in
                s.state = .awaitingApproval
                s.working = false
                s.label = cleanQuestion
                s.detail = nil
                s.progress = nil
                s.prompt = normalizedPrompt
                if s.turnStartedAt == nil { s.turnStartedAt = now }
                s.phaseStartedAt = now
                s.lastProgressAt = now
            }
        }

        /// Clears a resolved approval/choice prompt and returns to `nextState`.
        func clearPrompt(nextState: State = .runningTool, label: String? = nil) {
            mutate(immediate: true) { s, now in
                s.prompt = nil
                s.state = nextState
                s.working = nextState.isWorking
                if let label { s.label = label }
                s.phaseStartedAt = now
                s.lastProgressAt = now
            }
        }

        /// Updates the ordered list of follow-up messages queued while the turn runs.
        func setQueued(_ items: [String]) {
            let changed = lock.withLock { snapshot.queued != items }
            guard changed else { return }
            mutate(immediate: true) { s, _ in
                s.queued = items
            }
        }

        func setCheck(_ check: ActiveCheck?) {
            let changed = lock.withLock { snapshot.check != check }
            guard changed else { return }
            mutate(immediate: true) { s, _ in
                s.check = check
            }
        }

        /// Marks the session idle between turns (clears active turn/phase/tool/prompt).
        func setIdle(contextUsed: Int? = nil, contextWindow: Int? = nil, notice: String? = nil) {
            mutate(immediate: true) { s, now in
                s.state = .idle
                s.working = false
                s.label = nil
                s.detail = nil
                s.progress = nil
                s.tokens = 0
                s.turnStartedAt = nil
                s.phaseStartedAt = nil
                s.tool = nil
                s.prompt = nil
                s.notice = notice
                if let contextUsed { s.contextUsed = contextUsed }
                if let contextWindow { s.contextWindow = contextWindow }
                s.lastProgressAt = now
            }
        }

        /// Records an error state and human-readable notice (e.g. unreachable server or failed download).
        func setError(_ message: String) {
            mutate(immediate: true) { s, now in
                s.state = .error
                s.working = false
                s.label = "Error"
                s.detail = nil
                s.progress = nil
                s.tool = nil
                s.prompt = nil
                s.notice = message
                s.phaseStartedAt = now
                s.lastProgressAt = now
            }
        }

        /// Removes the status file cleanly on process exit.
        func remove() {
            #if !os(Windows)
            let (timer, hup, term): (DispatchSourceTimer?, DispatchSourceSignal?, DispatchSourceSignal?) = lock.withLock {
                closed = true
                let t = heartbeatTimer
                let h = hupSource
                let tr = termSource
                heartbeatTimer = nil
                hupSource = nil
                termSource = nil
                return (t, h, tr)
            }
            timer?.cancel()
            hup?.cancel()
            term?.cancel()
            if hup != nil { signal(SIGHUP, SIG_DFL) }
            if term != nil { signal(SIGTERM, SIG_DFL) }
            #else
            let timer: DispatchSourceTimer? = lock.withLock {
                closed = true
                let t = heartbeatTimer
                heartbeatTimer = nil
                return t
            }
            timer?.cancel()
            #endif
            fileLock.withLock {
                try? FileManager.default.removeItem(atPath: path)
            }
        }

        // MARK: - Throttling, Heartbeat & Atomic Write

        private func mutate(immediate: Bool, _ body: (inout Snapshot, Int64) -> Void) {
            let now = ChatStatusFile.nowEpochMs()
            var toWrite: Snapshot? = nil
            var scheduleDelayed = false

            lock.withLock {
                guard !closed else { return }
                body(&snapshot, now)
                snapshot.updatedAt = now
                let elapsed = now - lastWriteMs
                if immediate || elapsed >= minStreamingIntervalMs {
                    lastWriteMs = now
                    pendingFlush = false
                    toWrite = snapshot
                } else if !pendingFlush {
                    pendingFlush = true
                    scheduleDelayed = true
                }
            }

            if let snap = toWrite {
                writeAtomically(snap)
            } else if scheduleDelayed {
                let delayMs = max(25, Int(minStreamingIntervalMs))
                ioQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
                    self?.flushPending()
                }
            }
        }

        private func flushPending() {
            let snap: Snapshot? = lock.withLock {
                guard !closed, pendingFlush else { return nil }
                pendingFlush = false
                let now = ChatStatusFile.nowEpochMs()
                snapshot.updatedAt = now
                lastWriteMs = now
                return snapshot
            }
            if let snap {
                writeAtomically(snap)
            }
        }

        private func heartbeat() {
            let snap: Snapshot? = lock.withLock {
                guard !closed, snapshot.working else { return nil }
                let now = ChatStatusFile.nowEpochMs()
                snapshot.updatedAt = now
                if snapshot.state.advancesProgressOnHeartbeat {
                    snapshot.lastProgressAt = now
                }
                lastWriteMs = now
                pendingFlush = false
                return snapshot
            }
            if let snap {
                writeAtomically(snap)
            }
        }

        private func writeAtomically(_ snap: Snapshot) {
            fileLock.withLock {
                if lock.withLock({ closed }) { return }
                let enc = JSONEncoder()
                enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                guard let data = try? enc.encode(snap) else { return }
                try? IntegrationFileIO.writePrivateAtomic(data, to: URL(fileURLWithPath: path))
            }
        }
    }
}
