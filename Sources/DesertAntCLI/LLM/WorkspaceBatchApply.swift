import DesertAntDocuments
import Foundation

/// General open-CLI helper for staging private workspace copies, applying a batch of files
/// together with lock/scope checks, diff preview, and atomic rollback, managing temporary
/// staging directories, and comparing workbook cells via isolated `python3 -I`.
enum WorkspaceBatchApply {
    static let asideManifestName = "manifest.json"

    static let temporaryFolders: [String] = {
        // In Git Bash, /tmp is another folder than for the rest of Windows, so nobody can tell what was there.
        #if os(Windows)
        return []
        #else
        let own = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0) }
        return [own?.path, own?.resolvingSymlinksInPath().path, "/tmp", "/private/tmp"]
            .compactMap { $0 }
            .filter { $0.count > 1 }
        #endif
    }()

    static func tempDirectory() -> URL {
        WorkspaceTempStaging.tempDirectory()
    }

    struct AsideBackup {
        let folder: URL
        let files: [String]
    }

    /// Extracts the PID from a PID-tagged temporary staging folder name (`<prefix>p1234-...`).
    static func parsedPID(fromFolderName name: String, prefixes: [String]) -> Int? {
        for prefix in prefixes {
            guard name.hasPrefix(prefix) else { continue }
            let rest = name.dropFirst(prefix.count)
            guard rest.first == "p" else { return nil }
            let digits = rest.dropFirst().prefix { $0.isNumber }
            let afterDigits = rest.dropFirst(1 + digits.count)
            guard !digits.isEmpty, afterDigits.first == "-" else { return nil }
            return Int(digits)
        }
        return nil
    }

    /// Returns true when `pid` is still alive and (on Linux) looks like a running `da` / `desertant` process.
    static func isRunningDaProcess(_ pid: Int) -> Bool {
        guard pid > 0, DownloadState.isProcessAlive(pid) else { return false }
        #if os(Linux)
        if let raw = try? Data(contentsOf: URL(fileURLWithPath: "/proc/\(pid)/cmdline")), !raw.isEmpty {
            let argv0 = String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
            let base = (argv0 as NSString).lastPathComponent.lowercased()
            if !base.isEmpty && !base.contains("da") && !base.contains("desertant") {
                return false
            }
        }
        #endif
        return true
    }

    /// Moves a set of temporary files into a private `0o700` backup folder with a `manifest.json`
    /// so they can be restored on cleanup or crash recovery.
    static func putAside(files: [String], folderPrefix: String) throws -> AsideBackup {
        let pid = ProcessInfo.processInfo.processIdentifier
        let folder = tempDirectory()
            .appendingPathComponent("\(folderPrefix)p\(pid)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        #if os(Windows)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #else
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #endif
        var moved: [String] = []
        var manifest: [String: String] = [:]
        do {
            for file in files {
                if OutsideEffects.exists(file) {
                    let slot = String(moved.count)
                    try FileManager.default.moveItem(atPath: file, toPath: folder.appendingPathComponent(slot).path)
                    moved.append(file)
                    manifest[slot] = file
                }
            }
        } catch {
            // Roll back already-moved files so a partial failure never orphans user temp files.
            for (index, file) in moved.enumerated().reversed() {
                try? FileManager.default.moveItem(atPath: folder.appendingPathComponent(String(index)).path, toPath: file)
            }
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        if !manifest.isEmpty, let manifestData = try? JSONEncoder().encode(manifest) {
            try? manifestData.write(to: folder.appendingPathComponent(asideManifestName), options: .atomic)
        }
        return AsideBackup(folder: folder, files: moved)
    }

    /// Restores files backed up by `putAside` and deletes the backup folder only if every file restored.
    static func restoreAside(_ backup: AsideBackup) {
        var allRestored = true
        for (index, file) in backup.files.enumerated() {
            let stored = backup.folder.appendingPathComponent(String(index)).path
            guard FileManager.default.fileExists(atPath: stored) else { continue }
            do {
                try FileManager.default.moveItem(atPath: stored, toPath: file)
            } catch {
                allRestored = false
            }
        }
        if allRestored {
            try? FileManager.default.removeItem(at: backup.folder)
        }
    }

    static func removeFiles(_ paths: [String]) {
        for path in paths {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    static func removeDirectories(_ dirs: [URL]) {
        for dir in dirs {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    /// Removes stale temporary staging folders left behind by exited processes, restoring any
    /// backed-up files recorded in `manifest.json` inside `asidePrefix` folders before deletion.
    static func cleanupStaleTempFolders(
        in tempDir: URL = WorkspaceBatchApply.tempDirectory(),
        prefixes: [String],
        asidePrefix: String,
        minAgeSeconds: TimeInterval = 3_600,
        now: Date = Date(),
        isProcessAlive: (Int) -> Bool = WorkspaceBatchApply.isRunningDaProcess
    ) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let allowedRoots: [String] = {
            var roots = [tempDir.resolvingSymlinksInPath().path]
            for extra in [FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path, "/tmp", "/private/tmp"] {
                if !roots.contains(extra) { roots.append(extra) }
            }
            return roots.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        }()
        for url in items {
            let name = url.lastPathComponent
            guard prefixes.contains(where: { name.hasPrefix($0) }) else { continue }
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  vals.isSymbolicLink != true,
                  vals.isDirectory == true,
                  let modDate = vals.contentModificationDate,
                  now.timeIntervalSince(modDate) >= minAgeSeconds else {
                continue
            }
            #if !os(Windows)
            var st = stat()
            guard lstat(url.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  st.st_uid == getuid() else {
                continue
            }
            #endif
            if let pid = parsedPID(fromFolderName: name, prefixes: prefixes), isProcessAlive(pid) {
                continue
            }
            if name.hasPrefix(asidePrefix) {
                let manifestURL = url.appendingPathComponent(asideManifestName)
                if !WorkspaceSnapshot.isSymbolicLink(at: manifestURL.path),
                   let data = try? Data(contentsOf: manifestURL),
                   let manifest = try? JSONDecoder().decode([String: String].self, from: data) {
                    for (slot, originalPath) in manifest.sorted(by: { $0.key < $1.key }) {
                        guard !slot.isEmpty, slot.allSatisfy(\.isNumber) else { continue }
                        let storedURL = url.appendingPathComponent(slot)
                        let destURL = URL(fileURLWithPath: originalPath)
                        let resolvedDest = destURL
                            .deletingLastPathComponent()
                            .resolvingSymlinksInPath()
                            .appendingPathComponent(destURL.lastPathComponent)
                            .standardizedFileURL.path
                        let isSafeDest = !originalPath.split(separator: "/").contains("..")
                            && allowedRoots.contains(where: { resolvedDest.hasPrefix($0) })
                        guard isSafeDest,
                              !WorkspaceSnapshot.isSymbolicLink(at: storedURL.path),
                              !WorkspaceSnapshot.isSymbolicLink(at: originalPath),
                              fm.fileExists(atPath: storedURL.path),
                              !fm.fileExists(atPath: originalPath) else {
                            continue
                        }
                        try? fm.moveItem(atPath: storedURL.path, toPath: originalPath)
                    }
                }
            }
            try? fm.removeItem(at: url)
        }
    }

    /// Clones a workspace snapshot into a new `0o700` temporary folder after checking free disk space.
    static func makePrivateCopy(
        from baseSnapshot: WorkspaceSnapshot,
        preTurnOverrides: [String: Data],
        modifiedPaths: Set<String>,
        overlayFiles: [String: Data],
        forceFallback: Bool,
        minFreeDiskBytes: Int64?,
        availableDiskBytesProvider: ((URL) -> Int64?)?,
        folderPrefix: String
    ) -> Result<(url: URL, skippedPaths: Set<String>), WorkspaceSnapshot.CopyFailure> {
        guard !baseSnapshot.truncated else {
            return .failure(.truncatedWorkspace)
        }
        let tempBase = tempDirectory()
        if let requiredFree = minFreeDiskBytes {
            let freeBytes = availableDiskBytesProvider?(tempBase) ?? WorkspaceSnapshot.availableDiskBytes(at: tempBase)
            if let freeBytes, freeBytes < requiredFree {
                return .failure(.diskFull)
            }
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let dir = tempBase
            .appendingPathComponent("\(folderPrefix)p\(pid)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        do {
            let opts = WorkspaceSnapshot.CopyOptions(
                timeLimitSeconds: WorkspaceSnapshot.CopyOptions.default.timeLimitSeconds,
                fallbackMaxFileBytes: WorkspaceSnapshot.CopyOptions.default.fallbackMaxFileBytes,
                forceFallback: forceFallback
            )
            let stats = try baseSnapshot.cloneToPrivateCopy(
                at: dir,
                preTurnOverrides: preTurnOverrides,
                modifiedPaths: modifiedPaths,
                overlayFiles: overlayFiles,
                options: opts
            )
            return .success((url: dir, skippedPaths: stats.skippedPaths))
        } catch let failure as WorkspaceSnapshot.CopyFailure {
            try? FileManager.default.removeItem(at: dir)
            return .failure(failure)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return .failure(.ioError(error.localizedDescription))
        }
    }

    /// Reads the requested relative paths from `root`, returning nil if any file cannot be read.
    static func readFiles(_ paths: [String], in root: URL) -> [String: Data]? {
        var out: [String: Data] = [:]
        for path in paths {
            guard let data = try? Data(contentsOf: root.appendingPathComponent(path)) else { return nil }
            out[path] = data
        }
        return out
    }

    /// Pre-checks whether `targets` inside the workspace are writable, unlocked, and match
    /// `expectedOnDisk` for any touched files before staging a batch operation.
    static func canStageTargets(
        _ targets: [String],
        baseSnapshot: WorkspaceSnapshot,
        touchedPaths: Set<String>,
        expectedOnDisk: [String: Data],
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?
    ) -> Bool {
        guard !targets.isEmpty else { return false }
        for file in targets {
            if let workspace {
                guard (try? workspace.resolveForWrite(file)) != nil else { return false }
            }
            if let locks {
                let beforeText = baseSnapshot[file].map { String(decoding: $0, as: UTF8.self) }
                let afterText = baseSnapshot.current(file).map { String(decoding: $0, as: UTF8.self) }
                if !locks.locks(for: file, content: beforeText).isEmpty { return false }
                if !locks.locks(for: file, content: afterText).isEmpty { return false }
            }
            if touchedPaths.contains(file), let expected = expectedOnDisk[file] {
                guard let onDisk = baseSnapshot.current(file), onDisk == expected else { return false }
            }
        }
        return true
    }

    /// Verifies that a batch of files can be applied to `root` without violating symlinks,
    /// `WorkspaceScope`, `WorkspaceLockStore`, or external on-disk edits.
    static func canApply(
        files: [String: Data],
        in root: URL,
        baseSnapshot: WorkspaceSnapshot,
        expectedOnDisk: [String: Data],
        skippedPaths: Set<String>,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?
    ) -> Bool {
        for file in files.keys.sorted() {
            guard !skippedPaths.contains(file) else { return false }
            guard !WorkspaceSnapshot.isSymbolicLink(at: root.appendingPathComponent(file).path) else { return false }
            guard let data = files[file] else { return false }
            if let expected = expectedOnDisk[file] {
                guard let onDisk = baseSnapshot.current(file), onDisk == expected else { return false }
            } else if let baseBytes = baseSnapshot[file] {
                guard baseSnapshot.current(file) == baseBytes else { return false }
            } else if baseSnapshot.files.contains(file) {
                guard !baseSnapshot.hasChanged(file) else { return false }
            } else {
                guard baseSnapshot.current(file) == nil else { return false }
            }
            guard let workspace, let targetURL = try? workspace.resolveForWrite(file) else { return false }
            let beforeBytes = try? Data(contentsOf: targetURL)
            if let locks {
                let currentText = beforeBytes.map { String(decoding: $0, as: UTF8.self) }
                let nextText = String(decoding: data, as: UTF8.self)
                guard locks.locks(for: file, content: currentText).isEmpty,
                      locks.locks(for: file, content: nextText).isEmpty else { return false }
            }
        }
        return true
    }

    /// Builds a `ToolAction` with line-numbered diff previews for a batch of file replacements.
    static func previewAction(
        files: [String: Data],
        changedFiles: [String],
        in root: URL,
        workspace: WorkspaceScope?,
        toolName: String,
        summaryPrefix: String,
        scopePrefix: String,
        filesLabel: String
    ) -> ToolAction? {
        let filesToDiff = changedFiles.isEmpty ? files.keys.sorted() : changedFiles.sorted()
        var totalAdded = 0
        var totalRemoved = 0
        var previewLines: [ToolPreviewLine] = []
        var fullPreviewLines: [ToolPreviewLine] = []

        for file in filesToDiff {
            guard let afterData = files[file] else { continue }
            let url = (try? workspace?.resolveForWrite(file)) ?? root.appendingPathComponent(file)
            let beforeData = try? Data(contentsOf: url)
            if beforeData == afterData { continue }
            let diff: WorkspaceDiff.Preview
            if DocumentWorkspaceBridge.isRichDocument(url: url, workspaceRoot: workspace?.rootURL ?? root),
               let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .diff, workspaceRoot: workspace?.rootURL ?? root),
               let semantic = handler.diff(before: beforeData ?? Data(), after: afterData, relativePath: file) {
                diff = DocumentWorkspaceBridge.buildSemanticPreview(from: semantic, fallbackSummary: semantic.summary)
            } else {
                let beforeText = beforeData.map { String(decoding: $0, as: UTF8.self) } ?? ""
                let afterText = String(decoding: afterData, as: UTF8.self)
                diff = WorkspaceDiff.previewEdit(before: beforeText, after: afterText)
            }
            totalAdded += diff.added
            totalRemoved += diff.removed
            if filesToDiff.count > 1 {
                let header = ToolPreviewLine(kind: .meta, lineNumber: nil, text: "--- \(file) (\(diff.statsLabel)) ---")
                previewLines.append(header)
                fullPreviewLines.append(header)
            }
            previewLines.append(contentsOf: diff.lines)
            fullPreviewLines.append(contentsOf: diff.allLines)
        }
        guard !fullPreviewLines.isEmpty || !filesToDiff.isEmpty else { return nil }
        let stats = (totalAdded > 0 || totalRemoved > 0) ? " (+\(totalAdded) -\(totalRemoved) lines)" : ""
        return ToolAction(
            kind: .write,
            tool: toolName,
            summary: "\(summaryPrefix) \(filesLabel)\(stats)",
            scope: filesToDiff.count == 1 ? filesToDiff[0] : "\(scopePrefix):\(filesLabel)",
            matchTarget: filesToDiff.count == 1 ? filesToDiff[0] : nil,
            preview: nil,
            previewLines: Array(previewLines.prefix(24)),
            fullPreviewLines: fullPreviewLines,
            forcePrompt: true
        )
    }

    /// Applies a batch of file bytes atomically to `root` after verifying locks, scope, symlinks,
    /// and expected on-disk contents. On any write error, rolls back every file already written
    /// and records nothing in `history`.
    @discardableResult
    static func apply(
        files: [String: Data],
        in root: URL,
        baseSnapshot: WorkspaceSnapshot,
        expectedOnDisk: [String: Data],
        skippedPaths: Set<String>,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?,
        history: WorkspaceEditHistory? = nil,
        turnId: String? = nil,
        toolName: String,
        historySummary: String,
        writeFile: (Data, URL) throws -> Void = { try WorkspaceScope.writeAtomically($0, to: $1) }
    ) -> Bool {
        guard !baseSnapshot.truncated else { return false }
        var planned: [(file: String, url: URL, before: Data?, after: Data)] = []
        for file in files.keys.sorted() {
            guard !skippedPaths.contains(file) else { return false }
            guard !WorkspaceSnapshot.isSymbolicLink(at: root.appendingPathComponent(file).path) else { return false }
            guard let data = files[file] else { return false }
            if let expected = expectedOnDisk[file] {
                guard let onDisk = baseSnapshot.current(file), onDisk == expected else { return false }
            } else if let baseBytes = baseSnapshot[file] {
                guard baseSnapshot.current(file) == baseBytes else { return false }
            } else if baseSnapshot.files.contains(file) {
                guard !baseSnapshot.hasChanged(file) else { return false }
            } else {
                guard baseSnapshot.current(file) == nil else { return false }
            }
            guard let workspace, let targetURL = try? workspace.resolveForWrite(file) else { return false }
            let beforeBytes = try? Data(contentsOf: targetURL)
            if let locks {
                let currentText = beforeBytes.map { String(decoding: $0, as: UTF8.self) }
                let nextText = String(decoding: data, as: UTF8.self)
                guard locks.locks(for: file, content: currentText).isEmpty,
                      locks.locks(for: file, content: nextText).isEmpty else { return false }
            }
            if beforeBytes != data {
                planned.append((file: file, url: targetURL, before: beforeBytes, after: data))
            }
        }

        for (index, change) in planned.enumerated() {
            do {
                try FileManager.default.createDirectory(at: change.url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try writeFile(change.after, change.url)
            } catch {
                for done in planned[..<index].reversed() {
                    if let before = done.before {
                        try? WorkspaceScope.writeAtomically(before, to: done.url)
                    } else {
                        try? FileManager.default.removeItem(at: done.url)
                    }
                }
                return false
            }
        }

        for change in planned {
            let beforeText = change.before.map { String(decoding: $0, as: UTF8.self) } ?? ""
            let afterText = String(decoding: change.after, as: UTF8.self)
            let lines = WorkspaceDiff.previewEdit(before: beforeText, after: afterText)
            history?.recordDirect(
                url: change.url,
                relativePath: change.file,
                toolName: toolName,
                summary: historySummary,
                existedBefore: change.before != nil,
                beforeBytes: change.before,
                afterBytes: change.after,
                addedLines: lines.added,
                removedLines: lines.removed,
                turnId: turnId
            )
        }
        return true
    }

    /// Compares non-empty cell values/formulas across two `.xlsx`/`.xlsm` workbooks natively via
    /// `DesertAntDocuments.SpreadsheetExtension`, falling back to isolated `python3 -I` + `openpyxl`
    /// only if native parsing fails.
    static func workbookCellDiff(_ left: Data, _ right: Data) -> [(cell: String, left: String, right: String)]? {
        if let native = SpreadsheetExtension().diff(before: left, after: right, relativePath: "workbook.xlsx") {
            return native.cellChanges.map { change in
                let leftDesc: String = {
                    if let f = change.formulaBefore, !f.isEmpty { return "=\(f)" }
                    return change.before ?? "<empty>"
                }()
                let rightDesc: String = {
                    if let f = change.formulaAfter, !f.isEmpty { return "=\(f)" }
                    return change.after ?? "<empty>"
                }()
                return (cell: "\(change.sheet)!\(change.cell)", left: leftDesc, right: rightDesc)
            }
        }
        let tmp = tempDirectory().appendingPathComponent("da-wbdiff-\(UUID().uuidString)")
        #if os(Windows)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        #else
        try? FileManager.default.createDirectory(
            at: tmp,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #endif
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p1 = tmp.appendingPathComponent("a.xlsx")
        let p2 = tmp.appendingPathComponent("b.xlsx")
        guard (try? left.write(to: p1)) != nil, (try? right.write(to: p2)) != nil else { return nil }
        guard let py = WorkspaceFileValidators.python else { return nil }
        let script = """
        import json, sys
        try:
            import openpyxl
        except ImportError:
            sys.exit(2)
        def dump(path):
            wb = openpyxl.load_workbook(path, data_only=False)
            out = {}
            for name in wb.sheetnames:
                ws = wb[name]
                for row in ws.iter_rows():
                    for c in row:
                        if c.value is not None:
                            out[f"{name}!{c.coordinate}"] = repr(c.value)
            return out
        d1, d2 = dump(sys.argv[1]), dump(sys.argv[2])
        rows = []
        for k in sorted(set(d1) | set(d2)):
            v1, v2 = d1.get(k, "<empty>"), d2.get(k, "<empty>")
            if v1 != v2:
                rows.append([k, v1, v2])
        print(json.dumps(rows))
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: py)
        proc.arguments = ["-I", "-c", script, p1.path, p2.path]
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let rows = try? JSONDecoder().decode([[String]].self, from: data) else {
            return nil
        }
        return rows.compactMap { row in
            guard row.count == 3 else { return nil }
            return (cell: row[0], left: row[1], right: row[2])
        }
    }
}
