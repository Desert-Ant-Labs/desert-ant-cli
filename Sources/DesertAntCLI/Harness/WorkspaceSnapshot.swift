import Foundation
#if os(macOS)
import Darwin
#elseif os(Linux)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// The files of a workspace as they were when a turn began, to see later what the turn changed.
struct WorkspaceSnapshot: Sendable {
    private struct FileStat: Equatable, Sendable {
        let size: Int64
        let mtimeNanos: Int64
        let ino: UInt64
    }

    let root: URL?
    let files: Set<String>
    /// True when the workspace exceeded the file-enumeration cap (5,000 files), so `files` is
    /// incomplete and must never be mistaken for an empty folder.
    let truncated: Bool
    /// Nil for a file that is too large to keep, and for every file of a very large workspace.
    private let contents: [String: Data]
    /// Nanosecond mtime, size, and inode captured for files without cached bytes (e.g. >400-file folders).
    private let fileStats: [String: FileStat]
    private let start = Date()

    private static func readFileStat(at path: String) -> FileStat? {
        #if os(macOS) || os(Linux)
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        #if os(macOS)
        let nanos = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        #else
        let nanos = Int64(st.st_mtim.tv_sec) * 1_000_000_000 + Int64(st.st_mtim.tv_nsec)
        #endif
        return FileStat(size: Int64(st.st_size), mtimeNanos: nanos, ino: UInt64(st.st_ino))
        #elseif os(Windows)
        var data = WIN32_FILE_ATTRIBUTE_DATA()
        guard path.widePath.withUnsafeBufferPointer({ GetFileAttributesExW($0.baseAddress, GetFileExInfoStandard, &data) }) else { return nil }
        // Windows counts in steps of 100 nanoseconds.
        let time = Int64(data.ftLastWriteTime.dwHighDateTime) << 32 | Int64(data.ftLastWriteTime.dwLowDateTime)
        return FileStat(size: Int64(data.nFileSizeHigh) << 32 | Int64(data.nFileSizeLow), mtimeNanos: time &* 100, ino: 0)
        #else
        return nil
        #endif
    }

    init(root: URL?) {
        self.root = root
        let scanned = Self.scanFiles(in: root)
        files = scanned.files
        truncated = scanned.truncated
        guard let root, !truncated else {
            contents = [:]
            fileStats = [:]
            return
        }
        if files.count > 400 {
            contents = [:]
            var stats: [String: FileStat] = Dictionary(minimumCapacity: files.count)
            for file in files {
                if let st = Self.readFileStat(at: root.appendingPathComponent(file).path) {
                    stats[file] = st
                }
            }
            fileStats = stats
            return
        }
        var kept: [String: Data] = [:], stats: [String: FileStat] = [:], total = 0
        for file in files.sorted() {
            let url = root.appendingPathComponent(file)
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            if size <= 512_000, total + size <= 8_000_000, let data = try? Data(contentsOf: url) {
                kept[file] = data
                total += size
            } else if let st = Self.readFileStat(at: url.path) {
                stats[file] = st
            }
        }
        contents = kept
        fileStats = stats
    }

    subscript(file: String) -> Data? { contents[file] }

    func size(of file: String) -> Int { contents[file]?.count ?? 0 }

    func initialSizes() -> [String: Int] { contents.mapValues(\.count) }

    /// Returns available free bytes on the filesystem containing `url`, or nil if unavailable.
    static func availableDiskBytes(at url: URL) -> Int64? {
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }

    func currentFiles() -> Set<String> {
        let scanned = Self.scanFiles(in: root)
        return scanned.truncated ? [] : scanned.files
    }

    func current(_ file: String) -> Data? {
        root.flatMap { try? Data(contentsOf: $0.appendingPathComponent(file)) }
    }

    func text(of file: String) -> String? {
        current(file).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Unified context diff hunks (with 3 lines of surrounding context) from the start of the turn.
    /// For small changed files (`<= 3_500` chars), includes the full numbered current file so
    /// ordering, headings, blank lines, and table columns are directly visible.
    func changedLines(in file: String, limit: Int) -> String? {
        guard let after = text(of: file) else { return nil }
        guard let beforeData = contents[file] else {
            // New file: show full content if small, or structured head+tail preview instead of just line count.
            let lines = after.components(separatedBy: "\n")
            let cap = min(limit, 2_500)
            guard cap >= 200 else { return nil }
            var numbered: [String] = []
            var used = 0
            if after.count <= cap {
                for (i, line) in lines.enumerated() {
                    let row = "+ \(i + 1)| \(line)"
                    numbered.append(row)
                    used += row.count + 1
                    if used > cap { break }
                }
                return "(new file, \(lines.count) lines)\n" + numbered.joined(separator: "\n")
            }
            let headLines = min(lines.count, 40)
            for i in 0..<headLines {
                let row = "+ \(i + 1)| \(lines[i])"
                if used + row.count + 1 > cap * 2 / 3 { break }
                numbered.append(row)
                used += row.count + 1
            }
            numbered.append("  ... (\(lines.count) total lines) ...")
            let tailStart = max(headLines, lines.count - 15)
            for i in tailStart..<lines.count {
                let row = "+ \(i + 1)| \(lines[i])"
                if used + row.count + 1 > cap { break }
                numbered.append(row)
                used += row.count + 1
            }
            return "(new file, \(lines.count) lines)\n" + numbered.joined(separator: "\n")
        }

        let before = String(decoding: beforeData, as: UTF8.self)
        let old = before.components(separatedBy: "\n")
        let new = after.components(separatedBy: "\n")

        guard old.count <= 2_500, new.count <= 2_500 else { return nil }
        let diff = new.difference(from: old)
        var removedOld: Set<Int> = []
        var insertedNew: Set<Int> = []
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removedOld.insert(offset)
            case .insert(let offset, _, _): insertedNew.insert(offset)
            }
        }
        guard !removedOld.isEmpty || !insertedNew.isEmpty else { return nil }

        // Walk old & new in lockstep to produce ordered unified hunks with 3 lines of context.
        enum Op { case same(Int, Int, String), del(Int, String), ins(Int, String) }
        var ops: [Op] = []
        var oi = 0
        var ni = 0
        while oi < old.count || ni < new.count {
            if oi < old.count && removedOld.contains(oi) {
                ops.append(.del(oi + 1, old[oi]))
                oi += 1
            } else if ni < new.count && insertedNew.contains(ni) {
                ops.append(.ins(ni + 1, new[ni]))
                ni += 1
            } else if oi < old.count && ni < new.count {
                ops.append(.same(oi + 1, ni + 1, new[ni]))
                oi += 1
                ni += 1
            } else if oi < old.count {
                ops.append(.del(oi + 1, old[oi]))
                oi += 1
            } else {
                ops.append(.ins(ni + 1, new[ni]))
                ni += 1
            }
        }

        // Small/medium changed files (e.g. CHANGELOG.md, config JSON, docs, service modules): emit the ENTIRE file
        // with exact + / - edit markers so both full ordering/headers AND what this turn changed are 100% clear.
        let showFullSmallFile = after.count <= min(6_000, limit - 160) && new.count <= 200
        var keep = [Bool](repeating: showFullSmallFile, count: ops.count)
        if !showFullSmallFile {
            let contextRadius = 3
            for idx in ops.indices {
                if case .same = ops[idx] { continue }
                let lo = max(0, idx - contextRadius)
                let hi = min(ops.count - 1, idx + contextRadius)
                for j in lo...hi { keep[j] = true }
            }
        }

        var out: [String] = showFullSmallFile ? ["(full file with +/- edits: +\(insertedNew.count)/-\(removedOld.count) lines, \(new.count) lines total)"] : []
        var used = showFullSmallFile ? 64 : 0
        var inGap = false
        for idx in ops.indices {
            if !keep[idx] {
                if !out.isEmpty && !inGap {
                    out.append("  ...")
                    used += 6
                    inGap = true
                }
                continue
            }
            inGap = false
            let row: String
            switch ops[idx] {
            case .same(_, let nl, let text): row = "  \(nl)| \(text)"
            case .del(let ol, let text): row = "- \(ol)| \(text)"
            case .ins(let nl, let text): row = "+ \(nl)| \(text)"
            }
            if used + row.count + 1 > limit {
                out.append("  ... (diff truncated)")
                break
            }
            out.append(row)
            used += row.count + 1
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }

    /// What this turn did to the files: context-rich diffs and new-file previews bounded cleanly.
    func changes(in paths: [String], limit: Int) -> String {
        let changedPaths = paths.prefix(40).filter(hasChanged)
        guard !changedPaths.isEmpty else { return "" }
        var left = limit
        var parts: [String] = []
        for (idx, path) in changedPaths.enumerated() {
            let remainingFiles = max(1, changedPaths.count - idx)
            let perFileCap = min(left, max(2_200, min(limit * 2 / 3, (left / remainingFiles) * 2)))
            let part: String
            if let lines = changedLines(in: path, limit: perFileCap), !lines.isEmpty {
                part = "\(path)\n\(lines)"
            } else if let text = text(of: path) {
                part = "\(path): \(contents[path] == nil ? "new file" : "changed"), \(text.split(separator: "\n", omittingEmptySubsequences: false).count) lines"
            } else {
                part = "\(path): removed"
            }
            left -= part.count + 2
            parts.append(part)
            if left < 250 { break }
        }
        return parts.joined(separator: "\n\n")
    }

    func hasChanged(_ file: String) -> Bool {
        if !truncated && !files.contains(file) {
            return root.map { FileManager.default.fileExists(atPath: $0.appendingPathComponent(file).path) } ?? false
        }
        if let before = contents[file], let after = current(file) {
            return before != after
        }
        guard let url = root?.appendingPathComponent(file) else { return false }
        if let initialStat = fileStats[file], let currentStat = Self.readFileStat(at: url.path) {
            return currentStat != initialStat
        }
        guard let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return date > start
    }

    struct FileFingerprint: Equatable, Sendable {
        let size: Int
        let hash1: UInt64
        let hash2: UInt64
        let mtimeNanos: Int64?
    }

    /// Hashes every non-hidden workspace file (or records size + mtime for >2 MB files) so a caller
    /// can check whether a command really changed any file on disk rather than rewriting identical bytes.
    static func contentFingerprint(in root: URL?) -> [String: FileFingerprint]? {
        fingerprint(in: root, maxFiles: 5_000, hashLimit: 5_000)
    }

    /// Fast pre/post command fingerprint that scales up to 20,000 files so `/undo` can accurately
    /// list files created, edited, or deleted while a shell command ran without slowing down large repos.
    static func commandFingerprint(in root: URL?) -> [String: FileFingerprint]? {
        fingerprint(in: root, maxFiles: 20_000, hashLimit: 400)
    }

    /// Returns sorted relative paths of every created, modified, or deleted file between two
    /// fingerprints, or `nil` when either snapshot could not be taken (so truncated scans never
    /// masquerade as mass creations or deletions).
    static func diffFingerprints(
        before: [String: FileFingerprint]?,
        after: [String: FileFingerprint]?
    ) -> [String]? {
        guard let before, let after else { return nil }
        var changed: [String] = []
        let allPaths = Set(before.keys).union(after.keys)
        for path in allPaths where before[path] != after[path] {
            changed.append(path)
        }
        return changed.sorted()
    }

    private static func fingerprint(in root: URL?, maxFiles: Int, hashLimit: Int) -> [String: FileFingerprint]? {
        guard let root,
              let walk = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else {
            return nil
        }
        let base = root.resolvingSymlinksInPath().path + "/"
        var entries: [(rel: String, url: URL, size: Int, mtimeNanos: Int64?)] = []
        for case let url as URL in walk {
            if ["node_modules", "__pycache__", "dist", "build"].contains(url.lastPathComponent) {
                walk.skipDescendants()
                continue
            }
            guard let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey]) else {
                continue
            }
            if rv.isSymbolicLink == true || rv.isDirectory == true || rv.isRegularFile == false { continue }
            #if !os(Windows)
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            #endif
            let path = url.resolvingSymlinksInPath().path
            guard path.hasPrefix(base) else { continue }
            let rel = String(path.dropFirst(base.count))
            let size = rv.fileSize ?? 0
            let mtime = rv.contentModificationDate.map { Int64($0.timeIntervalSince1970 * 1_000_000_000) }
            entries.append((rel, url, size, mtime))
            if entries.count >= maxFiles { return nil }
        }
        let shouldHash = entries.count <= hashLimit
        var out: [String: FileFingerprint] = Dictionary(minimumCapacity: entries.count)
        for item in entries {
            if shouldHash && item.size <= 2_000_000, let data = try? Data(contentsOf: item.url) {
                var h1: UInt64 = 14695981039346656037
                var h2: UInt64 = 5381
                data.withUnsafeBytes { raw in
                    for b in raw {
                        h1 ^= UInt64(b)
                        h1 &*= 1099511628211
                        h2 = ((h2 &<< 5) &+ h2) ^ UInt64(b)
                    }
                }
                out[item.rel] = FileFingerprint(size: data.count, hash1: h1, hash2: h2, mtimeNanos: nil)
            } else {
                out[item.rel] = FileFingerprint(size: item.size, hash1: 0, hash2: 0, mtimeNanos: item.mtimeNanos)
            }
        }
        return out
    }

    static func isSymbolicLink(at path: String) -> Bool {
        #if os(macOS) || os(Linux)
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFLNK
        #else
        return (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
        #endif
    }

    private static func scanFiles(in root: URL?) -> (files: Set<String>, truncated: Bool) {
        guard let root else { return ([], false) }
        let resolvedRoot = root.resolvingSymlinksInPath()
        guard let walk = FileManager.default.enumerator(
            at: resolvedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], false)
        }
        let base = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        var out: Set<String> = []
        for case let url as URL in walk {
            if ["node_modules", "__pycache__", "dist", "build"].contains(url.lastPathComponent) { walk.skipDescendants(); continue }
            guard let rv = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            let rawPath = url.standardizedFileURL.path
            guard rawPath.hasPrefix(base) else { continue }
            let rel = String(rawPath.dropFirst(base.count))
            guard !rel.isEmpty else { continue }
            if rv.isSymbolicLink == true {
                // Keep lexical relative path for symlinks without resolving into outside targets.
                out.insert(rel)
            } else if rv.isDirectory == true {
                continue
            } else {
                out.insert(rel)
            }
            if out.count >= 5_000 { return ([], true) }
        }
        return (out, false)
    }

    // MARK: - Fast private copy (CoW clone with text/data fallback)

    struct CopyOptions: Sendable {
        let timeLimitSeconds: Double
        let fallbackMaxFileBytes: Int
        let forceFallback: Bool

        static let `default` = CopyOptions(
            timeLimitSeconds: 4.0,
            fallbackMaxFileBytes: 4_000_000,
            forceFallback: false
        )
    }

    struct CopyStats: Sendable {
        let directory: URL
        let clonedFiles: Int
        let copiedFiles: Int
        let skippedBinaryFiles: Int
        let skippedPaths: Set<String>
        let usedCopyOnWrite: Bool
        let elapsedSeconds: Double
    }

    enum CopyFailure: Error, Equatable {
        case truncatedWorkspace
        case missingRoot
        case missingPreTurnBackup(String)
        case diskFull
        case timedOut
        case ioError(String)
    }

    /// True for text, code, config, data, and spreadsheet files copied when the filesystem has no CoW clone.
    static func isTextOrDataFile(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        if ext.isEmpty {
            let base = (path as NSString).lastPathComponent.lowercased()
            return ["makefile", "dockerfile", "procfile", "justfile", "gemfile", "rakefile", "cmakelists"].contains(base)
        }
        if WorkspaceProfile.codeExtensions.contains(ext) { return true }
        return [
            "md", "markdown", "txt", "rst", "org", "adoc",
            "json", "jsonl", "ndjson", "csv", "tsv", "xml", "html", "htm", "css", "scss",
            "yml", "yaml", "toml", "ini", "cfg", "conf", "env", "properties",
            "sql", "graphql", "proto", "xlsx", "xlsm", "xls", "ods", "docx", "odt", "pptx", "pdf", "tex", "bib", "svg"
        ].contains(ext)
    }

    #if os(Linux)
    private static let linuxIoctlInt: (@convention(c) (Int32, UInt, Int32) -> Int32)? = {
        guard let sym = dlsym(dlopen(nil, RTLD_NOW), "ioctl") else { return nil }
        return unsafeBitCast(sym, to: (@convention(c) (Int32, UInt, Int32) -> Int32).self)
    }()
    private static let ficloneRequest: UInt = 0x4004_9409
    #endif

    /// Attempts a single-file copy-on-write clone (APFS `clonefile` on macOS, `FICLONE` on Linux Btrfs/XFS).
    /// Returns `.cloned` on success, `.unsupported` if the filesystem or cross-volume boundary does not
    /// support CoW (caller should stop trying CoW for remaining files), or `.failed` for a per-file error.
    private enum CloneAttempt { case cloned, unsupported, failed }

    private static func tryCloneFile(from srcPath: String, to dstPath: String) -> CloneAttempt {
        #if os(macOS)
        if clonefile(srcPath, dstPath, UInt32(CLONE_NOFOLLOW)) == 0 {
            return .cloned
        }
        let err = errno
        if err == ENOTSUP || err == EOPNOTSUPP || err == EXDEV || err == ENOSYS {
            return .unsupported
        }
        return .failed
        #elseif os(Linux)
        guard let ioctlFn = linuxIoctlInt else { return .unsupported }
        let srcFd = open(srcPath, O_RDONLY | O_NOFOLLOW)
        guard srcFd >= 0 else { return .failed }
        defer { close(srcFd) }
        var srcStat = stat()
        let mode: mode_t = (fstat(srcFd, &srcStat) == 0) ? (srcStat.st_mode & 0o777) : 0o600
        let dstFd = open(dstPath, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard dstFd >= 0 else { return .failed }
        let rc = ioctlFn(dstFd, ficloneRequest, srcFd)
        let err = errno
        if rc == 0 {
            _ = fchmod(dstFd, mode)
            close(dstFd)
            return .cloned
        }
        close(dstFd)
        unlink(dstPath)
        if err == EOPNOTSUPP || err == EXDEV || err == EINVAL || err == ENOSYS || err == ENOTTY {
            return .unsupported
        }
        return .failed
        #else
        return .unsupported
        #endif
    }

    /// Populates `destination` with the pre-turn state of this workspace up to 4,999 files.
    /// Uses copy-on-write clones where supported (APFS `clonefile`, Linux `FICLONE`) and otherwise
    /// copies only text and data files within `options.timeLimitSeconds`. The copy never has the
    /// turn's own edits: files in `modifiedPaths` are written from `contents` or `preTurnOverrides`.
    func cloneToPrivateCopy(
        at destination: URL,
        preTurnOverrides: [String: Data] = [:],
        modifiedPaths: Set<String> = [],
        overlayFiles: [String: Data] = [:],
        options: CopyOptions = .default
    ) throws -> CopyStats {
        guard !truncated else { throw CopyFailure.truncatedWorkspace }
        guard let srcRoot = root else { throw CopyFailure.missingRoot }

        // Ensure every pre-existing file modified in the turn (whether by da's tools or by a shell
        // command) has an exact pre-turn backup, so the copy never has the turn's edits.
        var allModified = modifiedPaths
        for file in files where overlayFiles[file] == nil {
            if allModified.contains(file) || self.hasChanged(file) {
                allModified.insert(file)
                if contents[file] == nil && preTurnOverrides[file] == nil {
                    throw CopyFailure.missingPreTurnBackup(file)
                }
            }
        }

        let started = Date().timeIntervalSinceReferenceDate
        let deadline = started + max(0.0, options.timeLimitSeconds)
        let fm = FileManager.default
        let canonicalRoot = srcRoot.resolvingSymlinksInPath().path + "/"

        do {
            #if os(Windows)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            #else
            try fm.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            #endif
        } catch {
            throw CopyFailure.ioError(error.localizedDescription)
        }

        var createdDirs: Set<String> = [""]
        func ensureParentDir(for rel: String) throws {
            let parent = (rel as NSString).deletingLastPathComponent
            guard !parent.isEmpty, !createdDirs.contains(parent) else { return }
            try fm.createDirectory(
                at: destination.appendingPathComponent(parent, isDirectory: true),
                withIntermediateDirectories: true
            )
            createdDirs.insert(parent)
        }

        var cowEnabled = !options.forceFallback
        var usedCoW = false
        var clonedCount = 0
        var copiedCount = 0
        var skippedBinary = 0
        var skippedPaths: Set<String> = []
        var processed = 0

        for file in files {
            processed += 1
            if (processed & 63) == 0 && Date().timeIntervalSinceReferenceDate >= deadline {
                throw CopyFailure.timedOut
            }
            if overlayFiles[file] != nil { continue }

            let srcURL = srcRoot.appendingPathComponent(file)
            let destURL = destination.appendingPathComponent(file)

            // Never preserve symlinks in the private copy: writing through a symlink there
            // could otherwise modify files in the real workspace or outside it.
            // - Links outside the workspace, broken links, and linked folders are skipped completely.
            // - Links to regular files inside the workspace are materialized as independent regular files.
            if Self.isSymbolicLink(at: srcURL.path) {
                let resolved = srcURL.resolvingSymlinksInPath().path
                var targetIsRegular = false
                var targetSize: Int64 = Int64.max
                #if os(macOS) || os(Linux)
                var targetSt = stat()
                if stat(resolved, &targetSt) == 0 && (targetSt.st_mode & S_IFMT) == S_IFREG {
                    targetIsRegular = true
                    targetSize = Int64(targetSt.st_size)
                }
                #else
                if let attributes = try? FileManager.default.attributesOfItem(atPath: resolved), attributes[.type] as? FileAttributeType == .typeRegular {
                    targetIsRegular = true
                    targetSize = (attributes[.size] as? NSNumber)?.int64Value ?? .max
                }
                #endif
                guard resolved.hasPrefix(canonicalRoot), targetIsRegular else {
                    skippedBinary += 1
                    skippedPaths.insert(file)
                    continue
                }
                // If the linked target itself was modified during the turn, restore pre-turn bytes instead.
                let targetRel = String(resolved.dropFirst(canonicalRoot.count))
                if allModified.contains(file) || allModified.contains(targetRel) {
                    guard let preBytes = preTurnOverrides[file] ?? preTurnOverrides[targetRel] ?? contents[file] ?? contents[targetRel] else {
                        throw CopyFailure.missingPreTurnBackup(file)
                    }
                    do {
                        try ensureParentDir(for: file)
                        try preBytes.write(to: destURL)
                        copiedCount += 1
                    } catch {
                        throw CopyFailure.ioError(error.localizedDescription)
                    }
                    continue
                }
                do {
                    try ensureParentDir(for: file)
                } catch {
                    throw CopyFailure.ioError(error.localizedDescription)
                }
                if cowEnabled {
                    switch Self.tryCloneFile(from: resolved, to: destURL.path) {
                    case .cloned:
                        usedCoW = true
                        clonedCount += 1
                        continue
                    case .unsupported:
                        cowEnabled = false
                    case .failed:
                        break
                    }
                }
                guard Self.isTextOrDataFile(file) || Self.isTextOrDataFile(targetRel),
                      targetSize <= Int64(options.fallbackMaxFileBytes),
                      let data = try? Data(contentsOf: URL(fileURLWithPath: resolved)) else {
                    skippedBinary += 1
                    skippedPaths.insert(file)
                    continue
                }
                do {
                    try data.write(to: destURL)
                    copiedCount += 1
                } catch {
                    throw CopyFailure.ioError(error.localizedDescription)
                }
                continue
            }

            do {
                try ensureParentDir(for: file)
            } catch {
                throw CopyFailure.ioError(error.localizedDescription)
            }

            // Pre-existing file modified during the turn: write its exact pre-turn bytes, never the copy on disk.
            if allModified.contains(file) {
                guard let preBytes = preTurnOverrides[file] ?? contents[file] else {
                    throw CopyFailure.missingPreTurnBackup(file)
                }
                do {
                    try preBytes.write(to: destURL)
                    copiedCount += 1
                } catch {
                    throw CopyFailure.ioError(error.localizedDescription)
                }
                continue
            }

            if cowEnabled {
                switch Self.tryCloneFile(from: srcURL.path, to: destURL.path) {
                case .cloned:
                    usedCoW = true
                    clonedCount += 1
                    continue
                case .unsupported:
                    cowEnabled = false
                case .failed:
                    break
                }
            }

            // Fallback (no CoW or per-file clone failed): copy only text and data files up to fallbackMaxFileBytes.
            guard Self.isTextOrDataFile(file) else {
                skippedBinary += 1
                skippedPaths.insert(file)
                continue
            }
            if let cached = contents[file] {
                guard cached.count <= options.fallbackMaxFileBytes else {
                    skippedBinary += 1
                    skippedPaths.insert(file)
                    continue
                }
                do {
                    try cached.write(to: destURL)
                    copiedCount += 1
                } catch {
                    throw CopyFailure.ioError(error.localizedDescription)
                }
                continue
            }
            let size = (try? srcURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            guard size <= options.fallbackMaxFileBytes else {
                skippedBinary += 1
                skippedPaths.insert(file)
                continue
            }
            do {
                try fm.copyItem(at: srcURL, to: destURL)
                copiedCount += 1
            } catch {
                throw CopyFailure.ioError(error.localizedDescription)
            }
        }

        // Write any explicit overlay files (e.g. a candidate code version or repair base).
        for (file, data) in overlayFiles {
            if Date().timeIntervalSinceReferenceDate >= deadline {
                throw CopyFailure.timedOut
            }
            let destURL = destination.appendingPathComponent(file)
            do {
                try ensureParentDir(for: file)
                try data.write(to: destURL)
                copiedCount += 1
            } catch {
                throw CopyFailure.ioError(error.localizedDescription)
            }
        }

        return CopyStats(
            directory: destination,
            clonedFiles: clonedCount,
            copiedFiles: copiedCount,
            skippedBinaryFiles: skippedBinary,
            skippedPaths: skippedPaths,
            usedCopyOnWrite: usedCoW,
            elapsedSeconds: Date().timeIntervalSinceReferenceDate - started
        )
    }
}
