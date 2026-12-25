import DesertAntDocuments
import Foundation

/// Computes a deterministic, private per-workspace state directory outside the user's folder
/// so backups and line locks never pollute `git status`, Obsidian vaults, or static builds.
enum WorkspaceStateDirectory {
    static func rootDirectory() -> URL {
        let base: URL
        #if os(macOS)
        if let envHome = ProcessInfo.processInfo.environment["HOME"], !envHome.isEmpty {
            base = URL(fileURLWithPath: envHome, isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
        }
        #elseif os(Windows)
        if let local = ProcessInfo.processInfo.environment["LOCALAPPDATA"], !local.isEmpty {
            base = URL(fileURLWithPath: local, isDirectory: true)
        } else {
            base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        }
        #else
        if let xdg = ProcessInfo.processInfo.environment["XDG_STATE_HOME"], !xdg.isEmpty {
            base = URL(fileURLWithPath: xdg, isDirectory: true)
        } else {
            let home = FileManager.default.homeDirectoryForCurrentUser
            base = home.appendingPathComponent(".local/state", isDirectory: true)
        }
        #endif
        return base
            .appendingPathComponent("desertant", isDirectory: true)
            .appendingPathComponent("workspaces", isDirectory: true)
    }

    static func url(for workspaceRoot: URL) -> URL {
        let canonical = WorkspaceScope.normalizedPathKey(workspaceRoot.resolvingSymlinksInPath().standardizedFileURL.path)
        let rawSlug = workspaceRoot.lastPathComponent.isEmpty ? "workspace" : workspaceRoot.lastPathComponent
        let slug = rawSlug.unicodeScalars.map { scalar -> Character in
            (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_") ? Character(scalar) : "-"
        }.prefix(32)
        let cleanSlug = String(slug).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let hash = fnv64Hex(canonical)
        let folderName = (cleanSlug.isEmpty ? "workspace" : cleanSlug) + "-" + hash
        return rootDirectory().appendingPathComponent(folderName, isDirectory: true)
    }

    private static func fnv64Hex(_ s: String) -> String {
        var hash: UInt64 = 14695981039346656037
        for byte in s.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

/// Durable, disk-backed history of applied workspace mutations so the user can inspect
/// diffs (`/diff`), view past snapshots (`/history`), revert the latest edit (`/revert`),
/// or restore any prior version safely even after a restart or crash.
final class WorkspaceEditHistory: @unchecked Sendable {
    struct Record: Sendable {
        let id: String
        let url: URL
        let relativePath: String
        let toolName: String
        let summary: String
        let existedBefore: Bool
        let beforeBytes: Data?
        let afterBytes: Data
        let addedLines: Int
        let removedLines: Int
        let timestamp: Date
        let turnId: String?
    }

    /// Lightweight metadata returned to CLI `/history` and Web Chat History drawer.
    struct SnapshotSummary: Encodable, Equatable, Sendable {
        let id: String
        let relativePath: String
        let toolName: String
        let summary: String
        let existedBefore: Bool
        let addedLines: Int
        let removedLines: Int
        let beforeBytesCount: Int
        let afterBytesCount: Int
        let timestamp: Date
        let timestampISO: String
    }

    struct RevertResult: Sendable {
        let id: String
        let relativePath: String
        let removedCreatedFile: Bool
        let restoredText: String?
        let previousText: String?
        let safetyRecordId: String?
    }

    struct TurnUndoResult: Sendable {
        let restored: [RevertResult]
        let removed: [RevertResult]
        let skippedModified: [String]
        let skippedChangedOutside: [String]
        let skippedMissingBackup: [String]

        var hasAnyChange: Bool { !restored.isEmpty || !removed.isEmpty }
    }

    private struct StoredEntry: Codable {
        let id: String
        let relativePath: String
        let toolName: String
        let summary: String
        let existedBefore: Bool
        let addedLines: Int
        let removedLines: Int
        let beforeBytesCount: Int
        let afterBytesCount: Int
        let timestamp: Date
        let turnId: String?
    }

    private let lock = NSLock()
    private var records: [Record] = []
    private var activeTurnId: String? = nil
    private let maxRecords: Int
    private let historyDir: URL?
    private let blobsDir: URL?
    private let indexFile: URL?
    private let workspaceRoot: URL?

    var backupDirectoryPath: String? {
        historyDir?.path
    }

    init(
        storageDirectory: URL? = nil,
        workspaceRoot: URL? = nil,
        maxRecords: Int = 200
    ) {
        self.maxRecords = maxRecords
        self.workspaceRoot = workspaceRoot
        if let base = storageDirectory {
            let hDir = base.appendingPathComponent("history", isDirectory: true)
            let bDir = hDir.appendingPathComponent("blobs", isDirectory: true)
            let idx = hDir.appendingPathComponent("index.json")
            self.historyDir = hDir
            self.blobsDir = bDir
            self.indexFile = idx
            self.records = Self.loadFromDisk(indexFile: idx, blobsDir: bDir, workspaceRoot: workspaceRoot)
        } else {
            self.historyDir = nil
            self.blobsDir = nil
            self.indexFile = nil
            self.records = []
        }
    }

    func setActiveTurnId(_ turnId: String?) {
        lock.withLock {
            activeTurnId = turnId
        }
    }

    func hasRecords(forTurnId turnId: String) -> Bool {
        lock.withLock {
            records.contains { $0.turnId == turnId }
        }
    }

    /// Returns ordered unique relative paths modified by `da`'s own tools during `turnId`.
    func changedPaths(forTurnId turnId: String?) -> [String] {
        guard let turnId else { return [] }
        return lock.withLock {
            var seen: Set<String> = []
            var out: [String] = []
            for rec in records where rec.turnId == turnId {
                if seen.insert(rec.relativePath).inserted {
                    out.append(rec.relativePath)
                }
            }
            return out
        }
    }

    /// Returns the earliest pre-turn bytes for each pre-existing file edited by `da` during `turnId`,
    /// so `WorkspaceSnapshot.cloneToPrivateCopy` can reconstruct pre-turn state in large folders
    /// where `WorkspaceSnapshot.contents` was not loaded in RAM.
    func preTurnBytesByPath(forTurnId turnId: String?) -> [String: Data] {
        guard let turnId else { return [:] }
        return lock.withLock {
            var out: [String: Data] = [:]
            for rec in records where rec.turnId == turnId {
                guard out[rec.relativePath] == nil else { continue }
                if rec.existedBefore, let before = rec.beforeBytes {
                    out[rec.relativePath] = before
                }
            }
            return out
        }
    }

    /// Summarizes applied workspace edits directly from `WorkspaceEditHistory` (never from model
    /// prose), for the note about finished work after a fold.
    func workStateEntries(maxFiles: Int = 30) -> [String] {
        lock.withLock {
            struct FileAgg {
                var existedBefore: Bool
                var editCount: Int
                var added: Int
                var removed: Int
                var latestSummary: String
            }
            var order: [String] = []
            var byPath: [String: FileAgg] = [:]
            for rec in records {
                if var existing = byPath[rec.relativePath] {
                    existing.editCount += 1
                    existing.added += rec.addedLines
                    existing.removed += rec.removedLines
                    existing.latestSummary = rec.summary
                    byPath[rec.relativePath] = existing
                } else {
                    order.append(rec.relativePath)
                    byPath[rec.relativePath] = FileAgg(
                        existedBefore: rec.existedBefore,
                        editCount: 1,
                        added: rec.addedLines,
                        removed: rec.removedLines,
                        latestSummary: rec.summary
                    )
                }
            }
            let selected = order.suffix(max(1, maxFiles))
            return selected.compactMap { path in
                guard let agg = byPath[path] else { return nil }
                let action = agg.existedBefore
                    ? "\(agg.editCount) \(agg.editCount == 1 ? "edit" : "edits")"
                    : (agg.editCount == 1 ? "created" : "created + \(agg.editCount - 1) \(agg.editCount == 2 ? "edit" : "edits")")
                let cleanSummary = agg.latestSummary
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let shortSummary = cleanSummary.count > 90 ? String(cleanSummary.prefix(87)) + "..." : cleanSummary
                if shortSummary.isEmpty {
                    return "- \(path) (\(action), +\(agg.added)/-\(agg.removed) lines)"
                }
                return "- \(path) (\(action), +\(agg.added)/-\(agg.removed) lines; latest: \(shortSummary))"
            }
        }
    }

    @discardableResult
    func record(
        mutation: WorkspaceScope.PlannedMutation,
        toolName: String,
        summary: String,
        turnId: String? = nil
    ) -> Record {
        let effectiveTurnId = turnId ?? lock.withLock { activeTurnId }
        let entry: Record
        switch mutation {
        case .edit(let plan):
            entry = Record(
                id: "edit_\(UUID().uuidString.prefix(8))",
                url: plan.url,
                relativePath: plan.relativePath,
                toolName: toolName,
                summary: summary,
                existedBefore: true,
                beforeBytes: plan.originalBytes,
                afterBytes: plan.finalBytes,
                addedLines: plan.preview.added,
                removedLines: plan.preview.removed,
                timestamp: Date(),
                turnId: effectiveTurnId
            )
        case .write(let plan):
            entry = Record(
                id: "edit_\(UUID().uuidString.prefix(8))",
                url: plan.url,
                relativePath: plan.relativePath,
                toolName: toolName,
                summary: summary,
                existedBefore: plan.existed,
                beforeBytes: plan.originalBytes,
                afterBytes: plan.finalBytes,
                addedLines: plan.preview.added,
                removedLines: plan.preview.removed,
                timestamp: Date(),
                turnId: effectiveTurnId
            )
        }
        return appendAndPersist(entry)
    }

    @discardableResult
    func recordDirect(
        url: URL,
        relativePath: String,
        toolName: String,
        summary: String,
        existedBefore: Bool,
        beforeBytes: Data?,
        afterBytes: Data,
        addedLines: Int,
        removedLines: Int,
        turnId: String? = nil
    ) -> Record {
        let effectiveTurnId = turnId ?? lock.withLock { activeTurnId }
        let entry = Record(
            id: "edit_\(UUID().uuidString.prefix(8))",
            url: url,
            relativePath: relativePath,
            toolName: toolName,
            summary: summary,
            existedBefore: existedBefore,
            beforeBytes: beforeBytes,
            afterBytes: afterBytes,
            addedLines: addedLines,
            removedLines: removedLines,
            timestamp: Date(),
            turnId: effectiveTurnId
        )
        if existedBefore && beforeBytes == nil {
            // Never persist an un-revertable record with missing backup bytes.
            return entry
        }
        return appendAndPersist(entry)
    }

    private func appendAndPersist(_ entry: Record) -> Record {
        lock.withLock {
            writeBlobsLocked(for: entry)
            records.append(entry)
            var evictedIDs: Set<String> = []
            if records.count > maxRecords {
                var excess = records.count - maxRecords
                var kept: [Record] = []
                kept.reserveCapacity(records.count)
                for rec in records {
                    // Never evict records from the currently active turn, so /undo retains the full pre-turn chain.
                    if excess > 0 && (activeTurnId == nil || rec.turnId != activeTurnId) {
                        evictedIDs.insert(rec.id)
                        removeBlobsLocked(id: rec.id)
                        excess -= 1
                    } else {
                        kept.append(rec)
                    }
                }
                records = kept
            }
            saveIndexLocked(removedIDs: evictedIDs)
        }
        return entry
    }

    func allRecords() -> [Record] {
        lock.withLock { records }
    }

    func records(for relativePath: String? = nil) -> [Record] {
        lock.withLock {
            guard let path = relativePath, !path.isEmpty else { return records }
            let key = WorkspaceScope.normalizedPathKey(path)
            return records.filter { WorkspaceScope.normalizedPathKey($0.relativePath) == key }
        }
    }

    func summaries(for relativePath: String? = nil, limit: Int = 50) -> [SnapshotSummary] {
        let list = records(for: relativePath).suffix(limit).reversed()
        let iso = ISO8601DateFormatter()
        return list.map { r in
            SnapshotSummary(
                id: r.id,
                relativePath: r.relativePath,
                toolName: r.toolName,
                summary: r.summary,
                existedBefore: r.existedBefore,
                addedLines: r.addedLines,
                removedLines: r.removedLines,
                beforeBytesCount: r.beforeBytes?.count ?? 0,
                afterBytesCount: r.afterBytes.count,
                timestamp: r.timestamp,
                timestampISO: iso.string(from: r.timestamp)
            )
        }
    }

    /// Clears only in-memory session state when `deleteDiskBackups` is false (default keeps disk
    /// backups safe so `/history` can still recover files even after `/clear`).
    func clear(deleteDiskBackups: Bool = false) {
        lock.withLock {
            if deleteDiskBackups {
                for r in records { removeBlobsLocked(id: r.id) }
                records.removeAll()
                saveIndexLocked(replaceAll: true)
            } else if historyDir == nil {
                records.removeAll()
            }
        }
    }

    /// Safely reverts the most recent edit (or a specific edit by `id`), verifying that the file
    /// on disk still matches `afterBytes` so external manual edits are never clobbered.
    func revert(id: String? = nil, in workspace: WorkspaceScope) throws -> RevertResult {
        let target: Record = try lock.withLock {
            if let id {
                guard let found = records.last(where: { $0.id == id }) else {
                    throw RunError("No recorded edit found with id '\(id)'.")
                }
                return found
            }
            guard let last = records.last(where: { !($0.existedBefore && $0.beforeBytes == nil) }) else {
                throw RunError("No edits to revert.")
            }
            return last
        }

        guard !WorkspaceSnapshot.isSymbolicLink(at: workspace.rootURL.appendingPathComponent(target.relativePath).path) else {
            throw RunError("'\(target.relativePath)' is a symbolic link and cannot be reverted automatically.")
        }
        let rechecked = try workspace.resolveForWrite(target.relativePath)
        let fm = FileManager.default
        guard let currentBytes = try? Data(contentsOf: rechecked), currentBytes == target.afterBytes else {
            throw RunError("'\(target.relativePath)' was modified after this edit and cannot be reverted automatically. Use restore with an explicit snapshot id if you want to restore an older backup.")
        }

        let previousText = String(data: currentBytes, encoding: .utf8)
        var restoredText: String? = nil
        var removedCreated = false
        if target.existedBefore {
            guard let before = target.beforeBytes else {
                throw RunError("Backup bytes for '\(target.relativePath)' are missing; refusing to delete existing file.")
            }
            try WorkspaceScope.writeAtomically(before, to: rechecked)
            restoredText = String(data: before, encoding: .utf8)
        } else {
            try fm.removeItem(at: rechecked)
            removedCreated = true
        }

        lock.withLock {
            if let idx = records.lastIndex(where: { $0.id == target.id }) {
                let removed = records.remove(at: idx)
                removeBlobsLocked(id: removed.id)
                saveIndexLocked(removedIDs: [removed.id])
            }
        }

        return RevertResult(
            id: target.id,
            relativePath: target.relativePath,
            removedCreatedFile: removedCreated,
            restoredText: restoredText,
            previousText: previousText,
            safetyRecordId: nil
        )
    }

    var count: Int {
        lock.withLock { records.count }
    }

    /// Reverts every file written by `da` during `turnId` (file tools and background corrections).
    /// Checks all files first, restores each file whose on-disk bytes still match the turn's final
    /// bytes, skips and names any file that changed externally or lacks backup bytes, and never
    /// stops halfway.
    func revertTurn(turnId: String, in workspace: WorkspaceScope, commandChanged: Set<String> = []) -> TurnUndoResult {
        let turnRecords: [Record] = lock.withLock {
            records.filter { $0.turnId == turnId }
        }
        guard !turnRecords.isEmpty else {
            return TurnUndoResult(restored: [], removed: [], skippedModified: [], skippedChangedOutside: [], skippedMissingBackup: [])
        }
        let commandChangedKeys = Set(commandChanged.map(WorkspaceScope.normalizedPathKey))

        // Group records for this turn by normalized relative path in chronological order.
        var order: [String] = []
        var grouped: [String: [Record]] = [:]
        for rec in turnRecords {
            let key = WorkspaceScope.normalizedPathKey(rec.relativePath)
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(rec)
        }

        struct PlannedFileUndo {
            let relativePath: String
            let url: URL
            let earliest: Record
            let latest: Record
            let currentText: String?
            let recordIDs: [String]
        }

        var planned: [PlannedFileUndo] = []
        var skippedModified: [String] = []
        var skippedChangedOutside: [String] = []
        var skippedMissingBackup: [String] = []

        // Phase 1: check all files before writing or deleting anything.
        for key in order {
            guard let recs = grouped[key], let earliest = recs.first, let latest = recs.last else { continue }
            if commandChangedKeys.contains(key) {
                skippedChangedOutside.append(latest.relativePath)
                continue
            }
            guard !WorkspaceSnapshot.isSymbolicLink(at: workspace.rootURL.appendingPathComponent(latest.relativePath).path) else {
                skippedModified.append(latest.relativePath)
                continue
            }
            guard let resolved = try? workspace.resolveForWrite(latest.relativePath) else {
                skippedModified.append(latest.relativePath)
                continue
            }
            // Verify an unbroken chain across all edits of this file in the turn.
            // If a user or command edited, replaced, or deleted the file between two of da's edits,
            // leave the file as it is rather than discarding the outside change.
            var chainBroken = false
            for idx in 1..<recs.count {
                let prev = recs[idx - 1]
                let cur = recs[idx]
                if !cur.existedBefore || cur.beforeBytes != prev.afterBytes {
                    chainBroken = true
                    break
                }
            }
            if chainBroken {
                skippedChangedOutside.append(latest.relativePath)
                continue
            }
            guard let currentBytes = try? Data(contentsOf: resolved), currentBytes == latest.afterBytes else {
                skippedModified.append(latest.relativePath)
                continue
            }
            if earliest.existedBefore && earliest.beforeBytes == nil {
                skippedMissingBackup.append(latest.relativePath)
                continue
            }
            planned.append(PlannedFileUndo(
                relativePath: latest.relativePath,
                url: resolved,
                earliest: earliest,
                latest: latest,
                currentText: String(data: currentBytes, encoding: .utf8),
                recordIDs: recs.map(\.id)
            ))
        }

        // Phase 2: apply each verified file reversion independently so one failure cannot stop the rest.
        let fm = FileManager.default
        var restored: [RevertResult] = []
        var removed: [RevertResult] = []
        var revertedRecordIDs: Set<String> = []

        for item in planned {
            if item.earliest.existedBefore {
                guard let before = item.earliest.beforeBytes else {
                    skippedMissingBackup.append(item.relativePath)
                    continue
                }
                do {
                    try WorkspaceScope.writeAtomically(before, to: item.url)
                    restored.append(RevertResult(
                        id: item.earliest.id,
                        relativePath: item.relativePath,
                        removedCreatedFile: false,
                        restoredText: String(data: before, encoding: .utf8),
                        previousText: item.currentText,
                        safetyRecordId: nil
                    ))
                    revertedRecordIDs.formUnion(item.recordIDs)
                } catch {
                    skippedModified.append(item.relativePath)
                }
            } else {
                do {
                    try fm.removeItem(at: item.url)
                    removed.append(RevertResult(
                        id: item.earliest.id,
                        relativePath: item.relativePath,
                        removedCreatedFile: true,
                        restoredText: nil,
                        previousText: item.currentText,
                        safetyRecordId: nil
                    ))
                    revertedRecordIDs.formUnion(item.recordIDs)
                } catch {
                    skippedModified.append(item.relativePath)
                }
            }
        }

        if !revertedRecordIDs.isEmpty {
            lock.withLock {
                records.removeAll { revertedRecordIDs.contains($0.id) }
                for id in revertedRecordIDs {
                    removeBlobsLocked(id: id)
                }
                saveIndexLocked(removedIDs: revertedRecordIDs)
            }
        }

        return TurnUndoResult(
            restored: restored,
            removed: removed,
            skippedModified: skippedModified.sorted(),
            skippedChangedOutside: skippedChangedOutside.sorted(),
            skippedMissingBackup: skippedMissingBackup.sorted()
        )
    }

    /// Restores a file to the `before` (or `after`) snapshot of any historical edit `id`.
    /// Always saves a fresh safety snapshot of the file's current bytes first, so even a
    /// restore is non-destructive and reversible.
    func restore(
        id: String,
        state: String = "before",
        in workspace: WorkspaceScope
    ) throws -> RevertResult {
        let target: Record = try lock.withLock {
            guard let found = records.last(where: { $0.id == id }) else {
                throw RunError("No snapshot found with id '\(id)'.")
            }
            return found
        }

        guard !WorkspaceSnapshot.isSymbolicLink(at: workspace.rootURL.appendingPathComponent(target.relativePath).path) else {
            throw RunError("'\(target.relativePath)' is a symbolic link and cannot be reverted automatically.")
        }
        let rechecked = try workspace.resolveForWrite(target.relativePath)
        let fm = FileManager.default
        let currentBytes = try? Data(contentsOf: rechecked)
        let currentExisted = currentBytes != nil
        let previousText = currentBytes.flatMap { String(data: $0, encoding: .utf8) }

        let normState = state.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normState == "before" || normState == "after" else {
            throw RunError("Invalid restore state '\(state)'. Use 'before' or 'after'.")
        }
        let useAfter = normState == "after"
        let targetBytes: Data?
        if useAfter {
            targetBytes = target.afterBytes
        } else {
            if target.existedBefore {
                guard let before = target.beforeBytes else {
                    throw RunError("Backup bytes for '\(target.relativePath)' are missing.")
                }
                targetBytes = before
            } else {
                targetBytes = nil
            }
        }

        var restoredText: String? = nil
        var removedCreated = false
        var safetyId: String? = nil

        if let desired = targetBytes {
            if currentBytes == desired {
                restoredText = String(data: desired, encoding: .utf8)
                return RevertResult(
                    id: target.id,
                    relativePath: target.relativePath,
                    removedCreatedFile: false,
                    restoredText: restoredText,
                    previousText: previousText,
                    safetyRecordId: nil
                )
            }
            restoredText = String(data: desired, encoding: .utf8)
            let preview = WorkspaceDiff.previewEdit(
                before: previousText ?? "",
                after: restoredText ?? ""
            )
            // Save safety snapshot BEFORE writing so a mid-write failure never loses current state.
            let saved = recordDirect(
                url: rechecked,
                relativePath: target.relativePath,
                toolName: "restore",
                summary: "restored \(target.relativePath) from \(target.id)",
                existedBefore: currentExisted,
                beforeBytes: currentBytes,
                afterBytes: desired,
                addedLines: preview.added,
                removedLines: preview.removed
            )
            safetyId = saved.id
            try WorkspaceScope.writeAtomically(desired, to: rechecked)
        } else {
            if currentExisted, let cur = currentBytes {
                let preview = WorkspaceDiff.previewEdit(before: previousText ?? "", after: "")
                let saved = recordDirect(
                    url: rechecked,
                    relativePath: target.relativePath,
                    toolName: "restore",
                    summary: "removed \(target.relativePath) (restored pre-creation state of \(target.id))",
                    existedBefore: true,
                    beforeBytes: cur,
                    afterBytes: Data(),
                    addedLines: preview.added,
                    removedLines: preview.removed
                )
                safetyId = saved.id
                try fm.removeItem(at: rechecked)
            }
            removedCreated = true
        }

        return RevertResult(
            id: target.id,
            relativePath: target.relativePath,
            removedCreatedFile: removedCreated,
            restoredText: restoredText,
            previousText: previousText,
            safetyRecordId: safetyId
        )
    }

    /// Computes cumulative per-file diffs (earliest before-state to current on-disk state) for `/diff`.
    func cumulativeDiffs(in workspace: WorkspaceScope) -> [(path: String, preview: WorkspaceDiff.Preview)] {
        let snap = allRecords()
        guard !snap.isEmpty else { return [] }

        var order: [String] = []
        var firstByPath: [String: Record] = [:]
        for r in snap {
            if firstByPath[r.relativePath] == nil {
                order.append(r.relativePath)
                firstByPath[r.relativePath] = r
            }
        }

        var out: [(String, WorkspaceDiff.Preview)] = []
        for path in order {
            guard let first = firstByPath[path],
                  let url = try? workspace.resolve(path),
                  let currentData = try? Data(contentsOf: url) else { continue }
            if DocumentWorkspaceBridge.isRichDocument(url: url, workspaceRoot: workspace.rootURL),
               let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .diff, workspaceRoot: workspace.rootURL),
               let semantic = handler.diff(before: first.existedBefore ? (first.beforeBytes ?? Data()) : Data(), after: currentData, relativePath: path) {
                let preview = DocumentWorkspaceBridge.buildSemanticPreview(from: semantic, fallbackSummary: semantic.summary)
                out.append((path, preview))
                continue
            }
            guard let currentText = String(data: currentData, encoding: .utf8) else { continue }
            let preview: WorkspaceDiff.Preview
            if first.existedBefore, let before = first.beforeBytes, let beforeText = String(data: before, encoding: .utf8) {
                preview = WorkspaceDiff.previewEdit(before: beforeText, after: currentText, maxLines: 60)
            } else {
                preview = WorkspaceDiff.previewCreate(content: currentText, maxLines: 40)
            }
            out.append((path, preview))
        }
        return out
    }

    // MARK: - Disk Persistence Helpers

    private func writeBlobsLocked(for entry: Record) {
        guard let bDir = blobsDir else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: bDir, withIntermediateDirectories: true)
        #if !os(Windows)
        if let hDir = historyDir {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hDir.path)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bDir.path)
        #endif
        if let before = entry.beforeBytes {
            let beforeURL = bDir.appendingPathComponent("\(entry.id).before")
            try? IntegrationFileIO.writePrivateAtomic(before, to: beforeURL)
        }
        let afterURL = bDir.appendingPathComponent("\(entry.id).after")
        try? IntegrationFileIO.writePrivateAtomic(entry.afterBytes, to: afterURL)
    }

    private func removeBlobsLocked(id: String) {
        guard let bDir = blobsDir else { return }
        try? FileManager.default.removeItem(at: bDir.appendingPathComponent("\(id).before"))
        try? FileManager.default.removeItem(at: bDir.appendingPathComponent("\(id).after"))
    }

    private func saveIndexLocked(removedIDs: Set<String> = [], replaceAll: Bool = false) {
        guard let idx = indexFile, let hDir = historyDir else { return }
        try? FileManager.default.createDirectory(at: hDir, withIntermediateDirectories: true)
        let stored = records.map { r in
            StoredEntry(
                id: r.id,
                relativePath: r.relativePath,
                toolName: r.toolName,
                summary: r.summary,
                existedBefore: r.existedBefore,
                addedLines: r.addedLines,
                removedLines: r.removedLines,
                beforeBytesCount: r.beforeBytes?.count ?? 0,
                afterBytesCount: r.afterBytes.count,
                timestamp: r.timestamp,
                turnId: r.turnId
            )
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(secondsFromGMT: 0)
        _ = try? IntegrationFileIO.withFileLock(for: idx) {
            var root = IntegrationFileIO.readJSONObject(from: idx)
            let rawExisting = (root["entries"] as? [[String: Any]]) ?? []
            var existingByID: [String: [String: Any]] = [:]
            for dict in rawExisting {
                if let id = dict["id"] as? String {
                    existingByID[id] = dict
                }
            }
            var storedByID: [String: StoredEntry] = [:]
            for item in stored {
                storedByID[item.id] = item
            }

            func encodeEntry(_ item: StoredEntry) -> [String: Any] {
                var dict = existingByID[item.id] ?? [:]
                dict["id"] = item.id
                dict["relativePath"] = item.relativePath
                dict["toolName"] = item.toolName
                dict["summary"] = item.summary
                dict["existedBefore"] = item.existedBefore
                dict["addedLines"] = item.addedLines
                dict["removedLines"] = item.removedLines
                dict["beforeBytesCount"] = item.beforeBytesCount
                dict["afterBytesCount"] = item.afterBytesCount
                dict["timestamp"] = iso.string(from: item.timestamp)
                if let turnId = item.turnId {
                    dict["turnId"] = turnId
                }
                return dict
            }

            var mergedEntries: [[String: Any]] = []
            var emittedIDs: Set<String> = []
            if !replaceAll {
                for dict in rawExisting {
                    guard let id = dict["id"] as? String else {
                        mergedEntries.append(dict)
                        continue
                    }
                    if removedIDs.contains(id) { continue }
                    if let local = storedByID[id] {
                        mergedEntries.append(encodeEntry(local))
                    } else {
                        // Preserve entries appended by another process (for example client_restore).
                        mergedEntries.append(dict)
                    }
                    emittedIDs.insert(id)
                }
            }
            for item in stored where !emittedIDs.contains(item.id) {
                mergedEntries.append(encodeEntry(item))
                emittedIDs.insert(item.id)
            }

            root["schemaVersion"] = 1
            root["entries"] = mergedEntries
            try IntegrationFileIO.writeJSONObject(root, to: idx)
        }
    }

    private struct HistoryIndexEnvelope: Codable {
        let schemaVersion: Int
        let entries: [StoredEntry]
    }

    private static func loadFromDisk(
        indexFile: URL,
        blobsDir: URL,
        workspaceRoot: URL?
    ) -> [Record] {
        guard let data = try? Data(contentsOf: indexFile) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let stored: [StoredEntry]
        if let env = try? dec.decode(HistoryIndexEnvelope.self, from: data) {
            stored = env.entries
        } else if let legacy = try? dec.decode([StoredEntry].self, from: data) {
            stored = legacy
        } else {
            return []
        }
        var loaded: [Record] = []
        loaded.reserveCapacity(stored.count)
        for item in stored {
            let afterURL = blobsDir.appendingPathComponent("\(item.id).after")
            guard let afterBytes = try? Data(contentsOf: afterURL) else { continue }
            let beforeBytes: Data?
            if item.existedBefore {
                let beforeURL = blobsDir.appendingPathComponent("\(item.id).before")
                beforeBytes = try? Data(contentsOf: beforeURL)
                if beforeBytes == nil { continue }
            } else {
                beforeBytes = nil
            }
            let fileURL = workspaceRoot?.appendingPathComponent(item.relativePath)
                ?? URL(fileURLWithPath: item.relativePath)
            loaded.append(Record(
                id: item.id,
                url: fileURL,
                relativePath: item.relativePath,
                toolName: item.toolName,
                summary: item.summary,
                existedBefore: item.existedBefore,
                beforeBytes: beforeBytes,
                afterBytes: afterBytes,
                addedLines: item.addedLines,
                removedLines: item.removedLines,
                timestamp: item.timestamp,
                turnId: item.turnId
            ))
        }
        return loaded
    }
}

/// Thread-safe store holding pending staged plans, durable edit history, and protected line locks
/// for `da serve` Web Chat. Automatically re-binds to the workspace's persistent state folder.
final class WorkspacePlanStore: @unchecked Sendable {
    struct Entry: Sendable {
        let id: String
        let toolName: String
        let mutation: WorkspaceScope.PlannedMutation
        let workspaceRootPath: String
        let createdAt: Date
    }

    private let lock = NSLock()
    private var pending: [String: Entry] = [:]
    private var order: [String] = []
    private let maxPending: Int
    private var _history: WorkspaceEditHistory
    private var _locks: WorkspaceLockStore

    var history: WorkspaceEditHistory { lock.withLock { _history } }
    var locks: WorkspaceLockStore { lock.withLock { _locks } }

    init(workspace: WorkspaceScope? = nil, maxPending: Int = 32, maxHistory: Int = 200) {
        self.maxPending = maxPending
        if let ws = workspace {
            self._history = WorkspaceEditHistory(
                storageDirectory: ws.stateDirectory,
                workspaceRoot: ws.rootURL,
                maxRecords: maxHistory
            )
            self._locks = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
        } else {
            self._history = WorkspaceEditHistory(maxRecords: maxHistory)
            self._locks = WorkspaceLockStore()
        }
    }

    func rebind(to workspace: WorkspaceScope?) {
        lock.withLock {
            pending.removeAll()
            order.removeAll()
            if let ws = workspace {
                _history = WorkspaceEditHistory(
                    storageDirectory: ws.stateDirectory,
                    workspaceRoot: ws.rootURL
                )
                _locks = WorkspaceLockStore(storageDirectory: ws.stateDirectory)
            } else {
                _history = WorkspaceEditHistory()
                _locks = WorkspaceLockStore()
            }
        }
    }

    func store(toolName: String, mutation: WorkspaceScope.PlannedMutation, workspaceRootPath: String) -> Entry {
        let id = "plan_\(UUID().uuidString.prefix(10))"
        let entry = Entry(id: id, toolName: toolName, mutation: mutation, workspaceRootPath: workspaceRootPath, createdAt: Date())
        lock.withLock {
            pending[id] = entry
            order.append(id)
            while order.count > maxPending {
                let oldest = order.removeFirst()
                pending.removeValue(forKey: oldest)
            }
        }
        return entry
    }

    func take(id: String) -> Entry? {
        lock.withLock {
            if let idx = order.firstIndex(of: id) { order.remove(at: idx) }
            return pending.removeValue(forKey: id)
        }
    }

    @discardableResult
    func discard(id: String) -> Bool {
        take(id: id) != nil
    }

    func clearPending() {
        lock.withLock {
            pending.removeAll()
            order.removeAll()
        }
    }
}
