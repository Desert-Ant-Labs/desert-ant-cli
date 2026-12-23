import Foundation

/// Protected line ranges (headlines, paragraphs, sections, or code blocks) that an agent
/// cannot modify silently without explicit user confirmation.
///
/// Locks can be stored per workspace in `locks.json` (zero edits to the user's files) and
/// can also be declared inline via `<!-- da:lock --> ... <!-- da:unlock -->`, `// da:lock`,
/// or `# da:lock` comments.
struct WorkspaceLock: Codable, Equatable, Sendable {
    enum Source: String, Codable, Equatable, Sendable {
        case user
        case inline
    }

    let id: String
    let relativePath: String
    var startLine: Int
    var endLine: Int
    var label: String?
    var anchorText: String
    var lockedText: String? = nil
    let source: Source
    let createdAt: Date

    var rangeLabel: String {
        startLine == endLine ? "line \(startLine)" : "lines \(startLine)-\(endLine)"
    }

    var shortRangeLabel: String {
        startLine == endLine ? "L\(startLine)" : "L\(startLine)-L\(endLine)"
    }
}

/// Thread-safe, disk-persisted store of protected line ranges for a single workspace.
final class WorkspaceLockStore: @unchecked Sendable {
    private let lock = NSLock()
    private let storageFile: URL?
    private var entries: [WorkspaceLock] = []

    init(storageDirectory: URL? = nil) {
        if let dir = storageDirectory {
            self.storageFile = dir.appendingPathComponent("locks.json")
            self.entries = Self.load(from: dir.appendingPathComponent("locks.json"))
        } else {
            self.storageFile = nil
            self.entries = []
        }
    }

    /// Returns all active locks for `relativePath`, combining persisted user locks (re-read
    /// from disk so external client edits apply immediately) with inline `da:lock` markers.
    func locks(for relativePath: String, content: String? = nil) -> [WorkspaceLock] {
        let key = WorkspaceScope.normalizedPathKey(relativePath)
        let userLocks = lock.withLock {
            reloadFromDiskLocked()
            return entries.filter { WorkspaceScope.normalizedPathKey($0.relativePath) == key }
        }
        let inlineLocks = content.map { Self.extractInlineLocks(relativePath: relativePath, content: $0) } ?? []
        return (userLocks + inlineLocks).sorted {
            if $0.startLine != $1.startLine { return $0.startLine < $1.startLine }
            return $0.endLine < $1.endLine
        }
    }

    func allUserLocks() -> [WorkspaceLock] {
        return lock.withLock {
            reloadFromDiskLocked()
            return entries.sorted {
                if $0.relativePath != $1.relativePath { return $0.relativePath < $1.relativePath }
                return $0.startLine < $1.startLine
            }
        }
    }

    /// Forces an immediate reload from disk (used by file watchers).
    @discardableResult
    func reload() -> [WorkspaceLock] {
        allUserLocks()
    }

    /// Locks `startLine...endLine` (1-based inclusive) in `relativePath`, merging with any
    /// overlapping user lock on the same file.
    @discardableResult
    func addLock(
        relativePath: String,
        startLine rawStart: Int,
        endLine rawEnd: Int,
        label: String? = nil,
        fileContent: String? = nil
    ) -> WorkspaceLock {
        let s = max(1, min(rawStart, rawEnd))
        let e = max(s, max(rawStart, rawEnd))
        let lines = fileContent.map { WorkspaceDiff.splitLines($0) } ?? []
        let clampedEnd = lines.isEmpty ? e : min(e, max(1, lines.count))
        let clampedStart = min(s, clampedEnd)
        let anchor = Self.previewAnchor(lines: lines, startLine: clampedStart, endLine: clampedEnd)
        let exactText = Self.extractBlockText(lines: lines, startLine: clampedStart, endLine: clampedEnd)
        let trimmedLabel = label?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLabel = (trimmedLabel?.isEmpty == false) ? trimmedLabel : nil

        let created = WorkspaceLock(
            id: "lock_\(UUID().uuidString.prefix(8))",
            relativePath: relativePath,
            startLine: clampedStart,
            endLine: clampedEnd,
            label: cleanLabel,
            anchorText: anchor,
            lockedText: exactText,
            source: .user,
            createdAt: Date()
        )

        return lock.withLock {
            withDiskLockAndReloadLocked {
                // Merge overlapping user locks on the same file so ranges stay clean and unambiguous.
                var mergedStart = created.startLine
                var mergedEnd = created.endLine
                var mergedLabel = created.label
                var kept: [WorkspaceLock] = []
                let targetKey = WorkspaceScope.normalizedPathKey(relativePath)
                for existing in entries {
                    if WorkspaceScope.normalizedPathKey(existing.relativePath) == targetKey
                        && existing.source == .user
                        && existing.startLine <= mergedEnd
                        && existing.endLine >= mergedStart {
                        mergedStart = min(mergedStart, existing.startLine)
                        mergedEnd = max(mergedEnd, existing.endLine)
                        if mergedLabel == nil { mergedLabel = existing.label }
                    } else {
                        kept.append(existing)
                    }
                }
                let finalAnchor = lines.isEmpty
                    ? created.anchorText
                    : Self.previewAnchor(lines: lines, startLine: mergedStart, endLine: mergedEnd)
                let finalLockedText = lines.isEmpty
                    ? created.lockedText
                    : Self.extractBlockText(lines: lines, startLine: mergedStart, endLine: mergedEnd)
                let finalLock = WorkspaceLock(
                    id: created.id,
                    relativePath: relativePath,
                    startLine: mergedStart,
                    endLine: mergedEnd,
                    label: mergedLabel,
                    anchorText: finalAnchor,
                    lockedText: finalLockedText,
                    source: .user,
                    createdAt: created.createdAt
                )
                kept.append(finalLock)
                entries = kept
                savePreservingUnknownLocked()
                return finalLock
            }
        }
    }

    @discardableResult
    func removeLock(id: String, relativePath: String? = nil) -> Bool {
        return lock.withLock {
            withDiskLockAndReloadLocked {
                let before = entries.count
                if let rel = relativePath {
                    let key = WorkspaceScope.normalizedPathKey(rel)
                    entries.removeAll { $0.id == id && WorkspaceScope.normalizedPathKey($0.relativePath) == key }
                } else {
                    entries.removeAll { $0.id == id }
                }
                if entries.count != before {
                    savePreservingUnknownLocked()
                    return true
                }
                return false
            }
        }
    }

    @discardableResult
    func unlock(relativePath: String, startLine: Int? = nil, endLine: Int? = nil) -> Int {
        let key = WorkspaceScope.normalizedPathKey(relativePath)
        return lock.withLock {
            withDiskLockAndReloadLocked {
                let before = entries.count
                if let s = startLine {
                    let lo = min(s, endLine ?? s)
                    let hi = max(s, endLine ?? s)
                    entries.removeAll {
                        WorkspaceScope.normalizedPathKey($0.relativePath) == key && $0.startLine <= hi && $0.endLine >= lo
                    }
                } else {
                    entries.removeAll { WorkspaceScope.normalizedPathKey($0.relativePath) == key }
                }
                let removed = before - entries.count
                if removed > 0 { savePreservingUnknownLocked() }
                return removed
            }
        }
    }

    /// Returns any locks on `relativePath` whose protected **content** is modified, deleted,
    /// or split by an insertion inside the locked block between `beforeText` and `afterText`.
    /// Writing around locked content (adding, editing, or reorganizing text before or after it
    /// so the locked block shifts to new line numbers) does NOT conflict as long as the exact
    /// locked lines remain preserved verbatim.
    func overlappingLocks(
        relativePath: String,
        beforeText: String,
        afterText: String
    ) -> [WorkspaceLock] {
        let active = locks(for: relativePath, content: beforeText)
        guard !active.isEmpty else { return [] }
        let spans = WorkspaceDiff.changedSpans(before: beforeText, after: afterText)
        guard !spans.isEmpty else { return [] }

        let beforeLines = WorkspaceDiff.splitLines(beforeText)
        let afterLines = WorkspaceDiff.splitLines(afterText)

        return active.filter { item in
            let expectedLines = Self.expectedLines(for: item, in: beforeLines)
            if !expectedLines.isEmpty {
                let beforeCount = Self.exactBlockOccurrences(of: expectedLines, in: beforeLines).count
                let afterCount = Self.exactBlockOccurrences(of: expectedLines, in: afterLines).count
                if beforeCount > 0 && afterCount >= beforeCount {
                    // Exact locked content is preserved verbatim in the edited document (it may have shifted lines).
                    return false
                }
                return true
            }
            return spans.contains { span in
                if span.oldCount > 0 {
                    return span.oldStart <= item.endLine && span.oldEnd >= item.startLine
                } else {
                    return span.oldStart > item.startLine && span.oldStart <= item.endLine
                }
            }
        }
    }

    /// Shifts and re-anchors user locks automatically after an edit is applied so locked
    /// paragraphs and sections follow their exact content wherever it moves in the document.
    func adjustLocksAfterEdit(
        relativePath: String,
        beforeText: String,
        afterText: String
    ) {
        let spans = WorkspaceDiff.changedSpans(before: beforeText, after: afterText)
        guard !spans.isEmpty else { return }
        let beforeLines = WorkspaceDiff.splitLines(beforeText)
        let newLines = WorkspaceDiff.splitLines(afterText)

        let targetKey = WorkspaceScope.normalizedPathKey(relativePath)
        lock.withLock {
            withDiskLockAndReloadLocked {
                var changed = false
                var updated: [WorkspaceLock] = []
                for var item in entries {
                    guard WorkspaceScope.normalizedPathKey(item.relativePath) == targetKey, item.source == .user else {
                        updated.append(item)
                        continue
                    }
                    let expectedLines = Self.expectedLines(for: item, in: beforeLines)
                    var newStart = item.startLine
                    var newEnd = item.endLine
                    var deletedCompletely = false

                    for span in spans {
                        if span.oldCount == 0 {
                            // Pure insertion before span.oldStart (in original coordinates).
                            if span.oldStart <= item.startLine {
                                newStart += span.delta
                                newEnd += span.delta
                            } else if span.oldStart <= item.endLine {
                                newEnd += span.delta
                            }
                        } else {
                            if span.oldEnd < item.startLine {
                                // Strictly above lock.
                                newStart += span.delta
                                newEnd += span.delta
                            } else if span.oldStart > item.endLine {
                                // Strictly below lock.
                                continue
                            } else if span.oldStart <= item.startLine && span.oldEnd >= item.endLine && span.newCount == 0 {
                                // User explicitly overrode lock and deleted the entire locked span.
                                deletedCompletely = true
                                break
                            } else if span.oldStart < item.startLine {
                                // Edit started above the lock and overlapped into its top lines.
                                let deletedBeforeStart = item.startLine - span.oldStart
                                let overlapIntoLock = min(span.oldEnd, item.endLine) - item.startLine + 1
                                newStart += span.newCount - deletedBeforeStart
                                newEnd += span.newCount - deletedBeforeStart - overlapIntoLock + min(span.newCount, overlapIntoLock)
                                if span.newCount == 0 {
                                    newStart = span.newStart
                                    newEnd = item.endLine + span.delta
                                }
                            } else {
                                // Overlap starting inside the lock: adjust end by delta.
                                newEnd += span.delta
                            }
                        }
                    }

                    // Content-anchored relocation: if the exact locked block still exists in `newLines`
                    // (even if the model rewrote surrounding lines or moved it elsewhere), snap the lock
                    // directly to the closest matching occurrence so content is never pinned to old lines.
                    if !expectedLines.isEmpty {
                        let hits = Self.exactBlockOccurrences(of: expectedLines, in: newLines)
                        if !hits.isEmpty {
                            let hint = max(1, newStart)
                            if let bestStart = hits.min(by: { abs($0 - hint) < abs($1 - hint) }) {
                                let bestEnd = bestStart + expectedLines.count - 1
                                let blockText = expectedLines.joined(separator: "\n")
                                if bestStart != item.startLine || bestEnd != item.endLine || item.lockedText != blockText {
                                    item.startLine = bestStart
                                    item.endLine = bestEnd
                                    item.lockedText = blockText
                                    item.anchorText = Self.previewAnchor(lines: newLines, startLine: bestStart, endLine: bestEnd)
                                    changed = true
                                }
                                updated.append(item)
                                continue
                            }
                        }
                    }

                    if deletedCompletely || newLines.isEmpty || newEnd < newStart {
                        changed = true
                        continue
                    }
                    let clampedStart = max(1, min(newStart, newLines.count))
                    let clampedEnd = max(clampedStart, min(newEnd, newLines.count))
                    let updatedText = Self.extractBlockText(lines: newLines, startLine: clampedStart, endLine: clampedEnd)
                    if clampedStart != item.startLine || clampedEnd != item.endLine || item.lockedText != updatedText {
                        item.startLine = clampedStart
                        item.endLine = clampedEnd
                        item.lockedText = updatedText
                        item.anchorText = Self.previewAnchor(lines: newLines, startLine: clampedStart, endLine: clampedEnd)
                        changed = true
                    }
                    updated.append(item)
                }
                if changed {
                    entries = updated
                    savePreservingUnknownLocked()
                }
            }
        }
    }

    private static func extractBlockText(lines: [String], startLine: Int, endLine: Int) -> String? {
        guard !lines.isEmpty, startLine >= 1, endLine >= startLine, endLine <= lines.count else {
            return nil
        }
        return lines[(startLine - 1)..<endLine].joined(separator: "\n")
    }

    /// Prefers persisted `lockedText` over slicing `beforeLines[startLine-1..<endLine]` so
    /// external edits that shifted lines above a lock still match the locked content accurately.
    private static func expectedLines(for item: WorkspaceLock, in beforeLines: [String]) -> [String] {
        if let stored = item.lockedText, !stored.isEmpty {
            return WorkspaceDiff.splitLines(stored)
        }
        if item.startLine >= 1, item.endLine >= item.startLine, item.endLine <= beforeLines.count {
            return Array(beforeLines[(item.startLine - 1)..<item.endLine])
        }
        return []
    }

    /// Finds all 1-based start line numbers where `blockLines` appears verbatim in `docLines`.
    static func exactBlockOccurrences(of blockLines: [String], in docLines: [String]) -> [Int] {
        let m = blockLines.count
        let n = docLines.count
        guard m > 0, n >= m else { return [] }
        var hits: [Int] = []
        let first = blockLines[0]
        for i in 0...(n - m) {
            if docLines[i] != first { continue }
            var match = true
            if m > 1 {
                for j in 1..<m where docLines[i + j] != blockLines[j] {
                    match = false
                    break
                }
            }
            if match {
                hits.append(i + 1)
            }
        }
        return hits
    }

    // MARK: - Inline Marker Detection

    /// Detects inline lock markers in Markdown (`<!-- da:lock -->` / `<!-- da:unlock -->`)
    /// or code (`// da:lock` / `# da:lock` and matching `da:unlock`).
    static func extractInlineLocks(relativePath: String, content: String) -> [WorkspaceLock] {
        let lines = WorkspaceDiff.splitLines(content)
        guard !lines.isEmpty else { return [] }
        var result: [WorkspaceLock] = []
        var openStart: Int? = nil
        var openLabel: String? = nil

        for (idx, raw) in lines.enumerated() {
            let lineNum = idx + 1
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let lower = trimmed.lowercased()

            let isUnlock = lower.contains("da:unlock")
            let isLock = !isUnlock && lower.contains("da:lock")

            if isLock {
                // Single-line lock when non-comment content precedes the comment opener before `da:lock`,
                // e.g. `# My Headline <!-- da:lock -->` or `let key = ... // da:lock`.
                let hasContentBeforeMarker: Bool = {
                    guard let markerRange = lower.range(of: "da:lock") else { return false }
                    let prefix = String(lower[..<markerRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    for opener in ["<!--", "//", "/*", "#"] {
                        if prefix.hasSuffix(opener) {
                            let beforeOpener = prefix.dropLast(opener.count).trimmingCharacters(in: .whitespaces)
                            return !beforeOpener.isEmpty
                        }
                    }
                    return !prefix.isEmpty
                }()
                if hasContentBeforeMarker {
                    result.append(WorkspaceLock(
                        id: "inline_\(lineNum)_\(lineNum)",
                        relativePath: relativePath,
                        startLine: lineNum,
                        endLine: lineNum,
                        label: extractInlineLabel(from: trimmed),
                        anchorText: previewAnchor(lines: lines, startLine: lineNum, endLine: lineNum),
                        source: .inline,
                        createdAt: Date(timeIntervalSince1970: 0)
                    ))
                } else if openStart == nil {
                    openStart = lineNum
                    openLabel = extractInlineLabel(from: trimmed)
                }
            } else if isUnlock, let start = openStart {
                result.append(WorkspaceLock(
                    id: "inline_\(start)_\(lineNum)",
                    relativePath: relativePath,
                    startLine: start,
                    endLine: lineNum,
                    label: openLabel,
                    anchorText: previewAnchor(lines: lines, startLine: start, endLine: lineNum),
                    source: .inline,
                    createdAt: Date(timeIntervalSince1970: 0)
                ))
                openStart = nil
                openLabel = nil
            }
        }
        if let start = openStart {
            result.append(WorkspaceLock(
                id: "inline_\(start)_\(lines.count)",
                relativePath: relativePath,
                startLine: start,
                endLine: lines.count,
                label: openLabel,
                anchorText: previewAnchor(lines: lines, startLine: start, endLine: lines.count),
                source: .inline,
                createdAt: Date(timeIntervalSince1970: 0)
            ))
        }
        return result
    }

    private static func extractInlineLabel(from line: String) -> String? {
        guard let range = line.range(of: "da:lock", options: .caseInsensitive) else { return nil }
        var rest = String(line[range.upperBound...])
        if let endComment = rest.range(of: "-->") {
            rest = String(rest[..<endComment.lowerBound])
        }
        if let endBlock = rest.range(of: "*/") {
            rest = String(rest[..<endBlock.lowerBound])
        }
        let cleaned = rest.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":-")))
        return cleaned.isEmpty ? nil : String(cleaned.prefix(60))
    }

    private static func previewAnchor(lines: [String], startLine: Int, endLine: Int) -> String {
        guard !lines.isEmpty else { return "" }
        let lo = max(0, startLine - 1)
        let hi = min(lines.count, endLine)
        guard lo < hi else { return "" }
        for line in lines[lo..<hi] {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty && !t.lowercased().hasPrefix("<!-- da:lock") && !t.lowercased().hasPrefix("// da:lock") && !t.lowercased().hasPrefix("# da:lock") {
                return t.count > 72 ? String(t.prefix(69)) + "..." : t
            }
        }
        let fallback = lines[lo].trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.count > 72 ? String(fallback.prefix(69)) + "..." : fallback
    }

    // MARK: - Persistence

    private struct LocksEnvelope: Codable {
        let schemaVersion: Int
        let locks: [WorkspaceLock]
    }

    private static func load(from url: URL) -> [WorkspaceLock] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let env = try? dec.decode(LocksEnvelope.self, from: data) {
            return env.locks
        }
        if let legacy = try? dec.decode([WorkspaceLock].self, from: data) {
            return legacy
        }
        return []
    }

    private func reloadFromDiskLocked() {
        guard let url = storageFile else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            entries = Self.load(from: url)
        } else {
            entries = []
        }
    }

    private var holdingDiskLock = false

    private func withDiskLockAndReloadLocked<T>(_ body: () -> T) -> T {
        guard let url = storageFile else {
            return body()
        }
        if let result = try? IntegrationFileIO.withFileLock(for: url, body: {
            self.holdingDiskLock = true
            defer { self.holdingDiskLock = false }
            self.reloadFromDiskLocked()
            return body()
        }) {
            return result
        }
        // Fail closed on disk persistence when the lock cannot be acquired;
        // reload the latest on-disk view without writing unlocked.
        reloadFromDiskLocked()
        return body()
    }

    /// Writes `{ "schemaVersion": 1, "locks": [...] }` atomically with `0600` permissions while
    /// preserving any unknown top-level keys and unknown per-lock keys written by external clients.
    private func savePreservingUnknownLocked() {
        guard let url = storageFile, holdingDiskLock else { return }
        var root = IntegrationFileIO.readJSONObject(from: url)
        var existingByID: [String: [String: Any]] = [:]
        if let rawLocks = root["locks"] as? [[String: Any]] {
            for dict in rawLocks {
                if let id = dict["id"] as? String {
                    existingByID[id] = dict
                }
            }
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(secondsFromGMT: 0)

        let serializedLocks: [[String: Any]] = entries.map { item in
            var dict = existingByID[item.id] ?? [:]
            dict["id"] = item.id
            dict["relativePath"] = item.relativePath
            dict["startLine"] = item.startLine
            dict["endLine"] = item.endLine
            if let label = item.label {
                dict["label"] = label
            } else {
                dict["label"] = NSNull()
            }
            dict["anchorText"] = item.anchorText
            if let lockedText = item.lockedText {
                dict["lockedText"] = lockedText
            } else {
                dict["lockedText"] = NSNull()
            }
            dict["source"] = item.source.rawValue
            dict["createdAt"] = iso.string(from: item.createdAt)
            return dict
        }

        root["schemaVersion"] = 1
        root["locks"] = serializedLocks
        try? IntegrationFileIO.writeJSONObject(root, to: url)
    }
}
