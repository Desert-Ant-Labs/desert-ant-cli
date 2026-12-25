import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Content-addressed, append-only per-session artifact store for offloaded tool outputs.
///
/// Large tool responses (file reads, diffs, test logs, search dumps, web pages) are stored
/// verbatim at `<sessionsDir>/.artifacts/<sessionId>/<id>.txt` with an append-only
/// `index.jsonl` manifest so:
/// 1. Context stays lean and inside the model's attention sweet spot.
/// 2. Nothing is ever permanently truncated: the model can retrieve exact line ranges or
///    search matches on demand via the zero-approval `context_expand` tool, and external
///    clients can inspect artifacts over `GET /v1/sessions/:id/context/artifacts/:id`.
/// 3. Artifacts survive `--resume` and `--fork` without extra setup.
final class ContextArtifactStore: @unchecked Sendable {
    static let toolName = "context_expand"
    static let maxReadBytes = 12 * 1024
    static let defaultLineLimit = 120
    static let maxLineLimit = 400
    static let maxArtifactsPerSession = 512
    static let maxArtifactBytes = 2 * 1024 * 1024
    static let maxIndexBytes = 4 * 1024 * 1024

    struct Entry: Codable, Equatable, Sendable {
        let id: String
        let tool: String
        let label: String
        let bytes: Int
        let lines: Int
        let contentHash: String
        let preview: String
        let createdAt: String
    }

    struct ReadResult: Codable, Equatable, Sendable {
        let id: String
        let tool: String
        let label: String
        let totalBytes: Int
        let totalLines: Int
        let offset: Int
        let returnedLines: Int
        let hasMore: Bool
        let query: String?
        let content: String
    }

    let sessionId: String
    let directory: URL
    private let indexFile: URL
    private let lock = NSLock()
    private var entries: [Entry] = []
    private var idByHash: [String: String] = [:]
    private var nextIndex: Int = 1

    init(
        sessionId: String,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) {
        let safeSession = ChatTranscript.sanitizeSessionID(sessionId) ?? "default"
        self.sessionId = safeSession
        let root = URL(fileURLWithPath: sessionsDirectory, isDirectory: true)
            .appendingPathComponent(".artifacts", isDirectory: true)
            .appendingPathComponent(safeSession, isDirectory: true)
        self.directory = root
        self.indexFile = root.appendingPathComponent("index.jsonl")
        loadExistingIndex()
    }

    static func artifactsDirectory(
        sessionId: String,
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory()
    ) -> URL {
        let safeSession = ChatTranscript.sanitizeSessionID(sessionId) ?? "default"
        return URL(fileURLWithPath: sessionsDirectory, isDirectory: true)
            .appendingPathComponent(".artifacts", isDirectory: true)
            .appendingPathComponent(safeSession, isDirectory: true)
    }

    static func isValidArtifactID(_ id: String) -> Bool {
        guard id.count >= 2, id.count <= 7, id.first == "a" else { return false }
        return id.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Stores `content` verbatim and returns its artifact entry. Identical content within the
    /// same session deduplicates to the existing artifact ID so repeated reads stay cheap.
    /// Synchronizes across concurrent callers/processes via `index.jsonl.lock`.
    @discardableResult
    func store(tool: String, label: String, content rawContent: String) -> Entry {
        let cleanTool = tool.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = Self.sanitizeLabel(label.isEmpty ? cleanTool : label)
        // Cap individual artifact size to prevent unbounded disk growth.
        let content: String = {
            let utf8 = Data(rawContent.utf8)
            guard utf8.count > Self.maxArtifactBytes else { return rawContent }
            let cut = WorkspaceScope.trimIncompleteUTF8Tail(utf8.prefix(Self.maxArtifactBytes))
            return String(decoding: cut, as: UTF8.self) + "\n... [artifact capped at 2MB]"
        }()
        let hash = Self.fnv64Hex(content)

        lock.lock()
        defer { lock.unlock() }

        ensureDirectoryLocked()

        let lockedWrite: () -> Entry = {
            self.loadExistingIndexLocked()
            if let existingID = self.idByHash[hash],
               let existing = self.entries.first(where: { $0.id == existingID }) {
                return existing
            }
            if self.entries.count >= Self.maxArtifactsPerSession, let last = self.entries.last {
                return last
            }
            let id = String(format: "a%03d", self.nextIndex)
            self.nextIndex += 1

            let lineCount = Self.countLines(content)
            let byteCount = content.utf8.count
            let preview = Self.makePreview(content)
            let entry = Entry(
                id: id,
                tool: cleanTool.isEmpty ? "tool" : cleanTool,
                label: cleanLabel,
                bytes: byteCount,
                lines: lineCount,
                contentHash: hash,
                preview: preview,
                createdAt: ChatTranscript.formatISO8601()
            )

            let bodyURL = self.directory.appendingPathComponent("\(id).txt")
            if (try? IntegrationFileIO.writePrivateAtomic(Data(content.utf8), to: bodyURL)) != nil {
                self.entries.append(entry)
                self.idByHash[hash] = id
                self.appendIndexEntryLocked(entry)
            }
            return entry
        }

        if let stored = try? IntegrationFileIO.withFileLock(for: indexFile, body: lockedWrite) {
            return stored
        }
        // Fail closed on lock acquisition error: return existing match or an in-memory placeholder without clobbering disk.
        if let existingID = idByHash[hash], let existing = entries.first(where: { $0.id == existingID }) {
            return existing
        }
        return Entry(
            id: "a000",
            tool: cleanTool.isEmpty ? "tool" : cleanTool,
            label: cleanLabel,
            bytes: content.utf8.count,
            lines: Self.countLines(content),
            contentHash: hash,
            preview: Self.makePreview(content),
            createdAt: ChatTranscript.formatISO8601()
        )
    }

    func list() -> [Entry] {
        lock.withLock {
            loadExistingIndexLocked()
            return entries
        }
    }

    func descriptorList() -> [HarnessEngine.ArtifactDescriptor] {
        list().map {
            HarnessEngine.ArtifactDescriptor(
                id: $0.id,
                tool: $0.tool,
                label: $0.label,
                bytes: $0.bytes,
                lines: $0.lines,
                contentHash: $0.contentHash,
                preview: $0.preview
            )
        }
    }

    @discardableResult
    func persist(_ pending: [HarnessEngine.PendingArtifact]) -> [Entry] {
        var created: [Entry] = []
        created.reserveCapacity(pending.count)
        for item in pending {
            created.append(store(tool: item.tool, label: item.label, content: item.content))
        }
        return created
    }

    var count: Int {
        lock.withLock {
            loadExistingIndexLocked()
            return entries.count
        }
    }

    var totalBytes: Int {
        lock.withLock {
            loadExistingIndexLocked()
            return entries.reduce(0) { $0 + $1.bytes }
        }
    }

    func entry(for id: String) -> Entry? {
        guard Self.isValidArtifactID(id) else { return nil }
        return lock.withLock {
            loadExistingIndexLocked()
            return entries.first(where: { $0.id == id })
        }
    }

    /// Reads a line-numbered slice or filtered search matches from a stored artifact.
    /// Always bounded to `maxReadBytes` so expanding an artifact can never blow the context window.
    func read(
        id: String,
        offset: Int = 1,
        limit: Int = defaultLineLimit,
        query: String? = nil
    ) -> ReadResult? {
        guard Self.isValidArtifactID(id) else { return nil }
        guard let meta = entry(for: id) else { return nil }

        let bodyURL = directory.appendingPathComponent("\(id).txt")
        guard let data = IntegrationFileIO.readBoundedNoFollow(from: bodyURL, maxBytes: Self.maxArtifactBytes + 64),
              let fullText = String(data: data, encoding: .utf8) else {
            return nil
        }

        let lines = fullText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let totalLines = lines.count
        let clampedLimit = max(1, min(limit, Self.maxLineLimit))
        let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines)

        if let q = trimmedQuery, !q.isEmpty {
            let needle = q.lowercased()
            var matchedIndices: [Int] = []
            for (idx, line) in lines.enumerated() {
                if line.lowercased().contains(needle) {
                    matchedIndices.append(idx)
                }
            }
            if matchedIndices.isEmpty {
                return ReadResult(
                    id: id,
                    tool: meta.tool,
                    label: meta.label,
                    totalBytes: meta.bytes,
                    totalLines: totalLines,
                    offset: 1,
                    returnedLines: 0,
                    hasMore: false,
                    query: q,
                    content: "No lines matched '\(q)' in artifact \(id) (\(totalLines) lines)."
                )
            }
            // Include 1 line of surrounding context per hit, deduplicated and byte-capped.
            var selected = Set<Int>()
            for hit in matchedIndices {
                if hit > 0 { selected.insert(hit - 1) }
                selected.insert(hit)
                if hit + 1 < totalLines { selected.insert(hit + 1) }
            }
            let sorted = selected.sorted()
            var outLines: [String] = []
            var usedBytes = 0
            var lastIdx: Int? = nil
            var truncated = false
            for idx in sorted {
                if outLines.count >= clampedLimit {
                    truncated = true
                    break
                }
                if let prev = lastIdx, idx > prev + 1 {
                    outLines.append("...")
                }
                let formatted = "\(idx + 1): \(lines[idx])"
                if usedBytes + formatted.utf8.count + 1 > Self.maxReadBytes && !outLines.isEmpty {
                    truncated = true
                    break
                }
                outLines.append(formatted)
                usedBytes += formatted.utf8.count + 1
                lastIdx = idx
            }
            return ReadResult(
                id: id,
                tool: meta.tool,
                label: meta.label,
                totalBytes: meta.bytes,
                totalLines: totalLines,
                offset: (sorted.first ?? 0) + 1,
                returnedLines: outLines.count,
                hasMore: truncated,
                query: q,
                content: outLines.joined(separator: "\n")
            )
        }

        let startLine = max(1, min(offset, max(1, totalLines)))
        let startIdx = startLine - 1
        let endIdx = min(totalLines, startIdx + clampedLimit)
        var outLines: [String] = []
        var usedBytes = 0
        var lastIncluded = startIdx
        var hitByteCap = false
        for idx in startIdx..<endIdx {
            let formatted = "\(idx + 1): \(lines[idx])"
            if usedBytes + formatted.utf8.count + 1 > Self.maxReadBytes && !outLines.isEmpty {
                hitByteCap = true
                break
            }
            outLines.append(formatted)
            usedBytes += formatted.utf8.count + 1
            lastIncluded = idx + 1
        }
        let hasMore = hitByteCap || lastIncluded < totalLines
        return ReadResult(
            id: id,
            tool: meta.tool,
            label: meta.label,
            totalBytes: meta.bytes,
            totalLines: totalLines,
            offset: startLine,
            returnedLines: outLines.count,
            hasMore: hasMore,
            query: nil,
            content: outLines.joined(separator: "\n")
        )
    }

    /// Formats a compact handle reference that fits inside `<tool_response>` stubs and ledgers.
    static func handleString(for entry: Entry) -> String {
        let sizeStr = entry.bytes >= 1024
            ? String(format: "%.1fKB", Double(entry.bytes) / 1024.0)
            : "\(entry.bytes)B"
        return "[artifact:\(entry.id) \(entry.tool) \(entry.label) (\(entry.lines)L, \(sizeStr)); call context_expand(id: \"\(entry.id)\") to inspect]"
    }

    // MARK: - Tool Definition & Execution

    static func definition() -> ServeToolDefinition {
        ServeToolDefinition(
            name: toolName,
            description: "Inspect a folded tool output saved in this session by artifact id (e.g. a001). Supports line offset/limit or keyword query.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "id": .object([
                        "type": .string("string"),
                        "description": .string("Artifact id like a001 (omit to list saved artifacts)."),
                    ]),
                    "offset": .object([
                        "type": .string("integer"),
                        "description": .string("1-based starting line number (default 1)."),
                    ]),
                    "limit": .object([
                        "type": .string("integer"),
                        "description": .string("Max lines to return (default 120, max 400)."),
                    ]),
                    "query": .object([
                        "type": .string("string"),
                        "description": .string("Optional case-insensitive substring to search inside the artifact."),
                    ]),
                ]),
            ])
        )
    }

    func execute(_ call: ParsedToolCall) -> ToolExecutionResult {
        let started = Date().timeIntervalSinceReferenceDate
        let obj: [String: ToolJSONValue] = {
            if case .object(let map) = call.arguments { return map }
            return [:]
        }()
        let rawID: String? = {
            if case .string(let s)? = obj["id"] {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }()
        let offset: Int = {
            if case .number(let n)? = obj["offset"], n.isFinite { return max(1, Int(n)) }
            return 1
        }()
        let limit: Int = {
            if case .number(let n)? = obj["limit"], n.isFinite { return max(1, min(Int(n), Self.maxLineLimit)) }
            return Self.defaultLineLimit
        }()
        let query: String? = {
            if case .string(let s)? = obj["query"] {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            return nil
        }()

        let elapsed = (Date().timeIntervalSinceReferenceDate - started) * 1000.0
        guard let id = rawID else {
            let items = list()
            let payloadObj: [String: Any] = [
                "artifacts": items.map { [
                    "id": $0.id,
                    "tool": $0.tool,
                    "label": $0.label,
                    "lines": $0.lines,
                    "bytes": $0.bytes,
                    "preview": $0.preview,
                ] },
                "count": items.count,
            ]
            let json = Self.encodeJSONObject(payloadObj)
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: call.name,
                summary: "\(items.count) saved \(items.count == 1 ? "artifact" : "artifacts")",
                jsonPayload: json,
                elapsedMs: elapsed,
                isError: false,
                declined: false,
                editMetadata: nil
            )
        }

        guard Self.isValidArtifactID(id) else {
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: call.name,
                summary: "invalid artifact id",
                jsonPayload: Self.encodeJSONObject(["error": "Invalid artifact id '\(id)'. Expected format like a001."]),
                elapsedMs: elapsed,
                isError: true,
                declined: false,
                editMetadata: nil
            )
        }

        guard let res = read(id: id, offset: offset, limit: limit, query: query) else {
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: call.name,
                summary: "artifact not found",
                jsonPayload: Self.encodeJSONObject(["error": "Artifact '\(id)' not found in this session."]),
                elapsedMs: elapsed,
                isError: true,
                declined: false,
                editMetadata: nil
            )
        }

        var payload: [String: Any] = [
            "id": res.id,
            "tool": res.tool,
            "label": res.label,
            "offset": res.offset,
            "returned_lines": res.returnedLines,
            "total_lines": res.totalLines,
            "has_more": res.hasMore,
            "content": res.content,
        ]
        if let q = res.query { payload["query"] = q }
        let summary = query != nil
            ? "searched \(res.id) (\(res.returnedLines) lines)"
            : "read \(res.id) L\(res.offset)-\(res.offset + max(0, res.returnedLines - 1))/\(res.totalLines)"
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: call.name,
            summary: summary,
            jsonPayload: Self.encodeJSONObject(payload),
            elapsedMs: (Date().timeIntervalSinceReferenceDate - started) * 1000.0,
            isError: false,
            declined: false,
            editMetadata: nil
        )
    }

    // MARK: - Persistence Helpers

    private func loadExistingIndex() {
        lock.withLock {
            loadExistingIndexLocked()
        }
    }

    private func loadExistingIndexLocked() {
        entries.removeAll()
        idByHash.removeAll()
        nextIndex = 1
        guard let data = IntegrationFileIO.readBoundedNoFollow(from: indexFile, maxBytes: Self.maxIndexBytes),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        let decoder = JSONDecoder()
        var maxNum = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let entry = try? decoder.decode(Entry.self, from: Data(rawLine.utf8)),
                  Self.isValidArtifactID(entry.id) else {
                continue
            }
            entries.append(entry)
            idByHash[entry.contentHash] = entry.id
            if let num = Int(entry.id.dropFirst()), num > maxNum {
                maxNum = num
            }
        }
        nextIndex = maxNum + 1
    }

    private func ensureDirectoryLocked() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            #if !os(Windows)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            #endif
        }
    }

    private func appendIndexEntryLocked(_ entry: Entry) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? enc.encode(entry) else { return }
        data.append(0x0A)
        let path = indexFile.path
        #if !os(Windows)
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            var total = 0
            while total < buf.count {
                let n = write(fd, base.advanced(by: total), buf.count - total)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                total += n
            }
        }
        #else
        if FileManager.default.fileExists(atPath: path),
           let fh = try? FileHandle(forWritingTo: indexFile) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        } else {
            try? IntegrationFileIO.writePrivateAtomic(data, to: indexFile)
        }
        #endif
    }

    private static func countLines(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 1
        for b in text.utf8 where b == 0x0A {
            count += 1
        }
        return count
    }

    private static func sanitizeLabel(_ raw: String) -> String {
        let single = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > 72 else { return single }
        return String(single.prefix(69)) + "..."
    }

    private static func makePreview(_ content: String) -> String {
        for raw in content.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed == "{" || trimmed == "}" || trimmed == "[" { continue }
            return trimmed.count > 96 ? String(trimmed.prefix(93)) + "..." : trimmed
        }
        return ""
    }

    static func fnv64Hex(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in text.utf8 {
            hash ^= UInt64(b)
            hash &*= 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }

    private static func encodeJSONObject(_ dict: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: dict, options: [.sortedKeys, .withoutEscapingSlashes]),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}
