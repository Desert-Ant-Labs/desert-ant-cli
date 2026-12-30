import Foundation

/// High-speed, local-agent-optimized file search, symbol discovery, and file listing for `WorkspaceScope`.
///
/// Search uses a 3-tier strategy tuned for zero dead time and minimal token waste:
/// 1. `rg` (ripgrep) when installed (SIMD-accelerated, respects `.gitignore`).
/// 2. `git grep` inside a Git repository when `rg` is not installed (Git's compiled C index + native pathspec globs,
///    automatically skipping `git grep -E` for PCRE-only regexes like `\d`/`\w`/`\s`/`*?`).
/// 3. Multi-core raw-byte Boyer-Moore-Horspool scanner in Swift (`UnsafeBufferPointer<UInt8>` with branchless
///    ASCII case-folding, zero `String` allocation on non-matching files, and NUL-byte binary rejection).
///
/// Results rank symbol definitions ahead of call sites, support `symbols: true` for definition-only lookup,
/// and return a compact token-saving view alongside structured matches.
/// File listing uses `git ls-files` + `git status` inside Git repos, ranks fuzzy matches by relevance,
/// surfaces git-dirty files first, and provides a directory map on large repositories.
/// Every returned path is strictly validated through `WorkspaceScope.resolve(_:)`.
enum WorkspaceSearch {
    enum Engine: String, Sendable {
        case auto
        case ripgrep = "rg"
        case gitGrep = "git-grep"
        case native
    }

    struct Options: Sendable {
        var query: String
        var subdir: String = ""
        var path: String? = nil
        var glob: String? = nil
        var regex: Bool = false
        var caseSensitive: Bool = false
        var filesOnly: Bool = false
        var symbolsOnly: Bool = false
        var contextLines: Int = 0
        var maxResults: Int = WorkspaceScope.maxSearchMatches
        var engine: Engine = .auto
    }

    struct Response: Sendable, Equatable {
        let matches: [WorkspaceScope.SearchMatch]
        let truncated: Bool
        let engine: String
    }

    struct DirectorySummary: Encodable, Equatable, Sendable {
        let path: String
        let files: Int
    }

    struct ListResponse: Sendable, Equatable {
        let entries: [WorkspaceScope.FileEntry]
        let totalMatched: Int
        let truncated: Bool
        let topDirs: [DirectorySummary]
        let engine: String
        var folders: [DirectorySummary]? = nil
    }

    static let maxSearchDepth = 20
    static let maxSearchScannedFiles = 50_000
    static let maxAllowedResults = 100
    static let maxLineSnippetChars = 500
    static let maxResponseBytes = 50 * 1024

    /// Known binary / media extensions skipped immediately without opening during search.
    static let binaryExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "ico", "tiff", "tif", "psd",
        "wav", "mp3", "m4a", "flac", "ogg", "aac", "aiff", "opus", "wma",
        "mp4", "mov", "mkv", "webm", "m4v", "avi", "wmv",
        "zip", "tar", "gz", "bz2", "xz", "7z", "rar", "dmg", "pkg", "iso", "jar", "war", "aar",
        "pdf", "doc", "docx", "xls", "xlsx", "xlsm", "ods", "ppt", "pptx", "odt",
        "ttf", "otf", "woff", "woff2", "eot",
        "o", "a", "so", "dylib", "dll", "exe", "lib", "class", "pyc", "pyo", "wasm", "node",
        "antk", "gguf", "safetensors", "onnx", "tflite", "mlmodel", "metallib", "spv", "bin",
        "sqlite", "sqlite3", "db", "pack", "idx",
    ]

    // MARK: - Raw-Byte Boyer-Moore-Horspool Scanner (Zero String Allocation on Misses)

    private struct ByteLiteralPattern: Sendable {
        let needle: [UInt8]
        let caseInsensitiveASCII: Bool
        let skipTable: [Int]

        static let asciiLower: [UInt8] = {
            var table = [UInt8](repeating: 0, count: 256)
            for i in 0..<256 {
                table[i] = (i >= 65 && i <= 90) ? UInt8(i + 32) : UInt8(i)
            }
            return table
        }()

        /// Returns a fast byte-level pattern whenever the query can be matched in raw UTF-8 bytes
        /// (always for case-sensitive queries; for case-insensitive queries when purely ASCII).
        init?(query: String, caseSensitive: Bool) {
            let bytes = Array(query.utf8)
            guard !bytes.isEmpty else { return nil }
            if !caseSensitive {
                // Only use ASCII case-folding table when every byte of the query is ASCII.
                guard bytes.allSatisfy({ $0 < 0x80 }) else { return nil }
                let lower = bytes.map { Self.asciiLower[Int($0)] }
                self.needle = lower
                self.caseInsensitiveASCII = true
            } else {
                self.needle = bytes
                self.caseInsensitiveASCII = false
            }

            let m = self.needle.count
            var table = [Int](repeating: m, count: 256)
            if m > 1 {
                for i in 0..<(m - 1) {
                    let b = Int(self.needle[i])
                    table[b] = m - 1 - i
                    if self.caseInsensitiveASCII && b >= 97 && b <= 122 {
                        table[b - 32] = m - 1 - i
                    }
                }
            }
            self.skipTable = table
        }

        /// Finds the first byte offset >= `start` where `needle` appears in `haystack`, or `nil`.
        @inline(__always)
        func firstMatch(in haystack: UnsafeBufferPointer<UInt8>, from start: Int = 0) -> Int? {
            let n = haystack.count
            let m = needle.count
            guard m > 0, start + m <= n else { return nil }

            let lastIdx = m - 1
            let lastByte = needle[lastIdx]

            if !caseInsensitiveASCII {
                var i = start
                while i <= n - m {
                    let tail = haystack[i + lastIdx]
                    if tail == lastByte {
                        var j = lastIdx - 1
                        while j >= 0 && haystack[i + j] == needle[j] {
                            j -= 1
                        }
                        if j < 0 { return i }
                    }
                    i += skipTable[Int(tail)]
                }
                return nil
            } else {
                var i = start
                while i <= n - m {
                    let rawTail = haystack[i + lastIdx]
                    if Self.asciiLower[Int(rawTail)] == lastByte {
                        var j = lastIdx - 1
                        while j >= 0 && Self.asciiLower[Int(haystack[i + j])] == needle[j] {
                            j -= 1
                        }
                        if j < 0 { return i }
                    }
                    i += skipTable[Int(rawTail)]
                }
                return nil
            }
        }
    }

    // MARK: - Main Search Entry Point

    static func search(in workspace: WorkspaceScope, options rawOptions: Options) throws -> Response {
        var options = rawOptions
        options.contextLines = options.filesOnly ? 0 : max(0, min(3, options.contextLines))
        options.maxResults = max(1, min(maxAllowedResults, options.maxResults))

        guard !options.query.isEmpty else {
            throw RunError("Missing required 'query' argument.")
        }

        // Validate regex early so all engines return the same clear error message.
        let compiledRegex: NSRegularExpression?
        if options.regex {
            let rxOpts: NSRegularExpression.Options = options.caseSensitive ? [] : [.caseInsensitive]
            do {
                compiledRegex = try NSRegularExpression(pattern: options.query, options: rxOpts)
            } catch {
                throw RunError("Invalid search regex '\(options.query)': \(error.localizedDescription)")
            }
        } else {
            compiledRegex = nil
        }

        let bytePattern = options.regex ? nil : ByteLiteralPattern(query: options.query, caseSensitive: options.caseSensitive)

        // Single-file search: fast in-process without subprocess spawn overhead.
        if let singlePath = options.path?.trimmingCharacters(in: .whitespacesAndNewlines), !singlePath.isEmpty {
            let resolved = try workspace.resolve(singlePath)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir), !isDir.boolValue else {
                throw RunError("File not found: \(singlePath)")
            }
            let rel = workspace.relativePath(for: resolved)
            let result = scanSingleFile(
                url: resolved,
                relativePath: rel,
                query: options.query,
                bytePattern: bytePattern,
                regex: compiledRegex,
                caseSensitive: options.caseSensitive,
                filesOnly: options.filesOnly,
                symbolsOnly: options.symbolsOnly,
                contextLines: options.contextLines,
                limit: options.maxResults + 1,
                workspaceRoot: workspace.rootURL
            )
            return rankAndCap(result, query: options.query, options: options, engine: "native", alreadyTruncated: false)
        }

        // Validate starting directory inside the sandbox.
        let startURL = try workspace.resolve(options.subdir)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: startURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw RunError("Directory not found: \(options.subdir)")
        }

        // Tier 1: ripgrep (rg) when available.
        if options.engine == .auto || options.engine == .ripgrep {
            if let rgPath = findRipgrepBinary(),
               let rgResponse = try searchWithRipgrep(
                   rgPath: rgPath,
                   workspace: workspace,
                   startURL: startURL,
                   options: options
               ) {
                return mergeRichDocumentHits(into: rgResponse, workspace: workspace, startURL: startURL, options: options)
            }
        }

        // Tier 2: git grep inside a Git repository (fast C-indexed multi-threaded search).
        // Skip POSIX ERE `git grep -E` for PCRE-only regexes (`\d`, `\w`, `\s`, `\b`, `*?`, `(?`)
        // so those patterns never silently return 0 matches.
        let canUseGitGrep = !options.regex || !regexNeedsPCRE(options.query)
        if (options.engine == .auto || options.engine == .gitGrep), canUseGitGrep {
            if WorkspaceGit.isGitRepository(at: workspace.rootURL),
               let gitResponse = searchWithGitGrep(
                   workspace: workspace,
                   startURL: startURL,
                   options: options
               ) {
                return mergeRichDocumentHits(into: gitResponse, workspace: workspace, startURL: startURL, options: options)
            }
        }

        // Tier 3: multi-core parallel raw-byte native Swift scanner.
        return searchNative(
            workspace: workspace,
            startURL: startURL,
            options: options,
            bytePattern: bytePattern,
            compiledRegex: compiledRegex
        )
    }

    /// True if `pattern` uses PCRE/ICU regex features that POSIX ERE (`git grep -E`) does not understand.
    static func regexNeedsPCRE(_ pattern: String) -> Bool {
        let pcreTokens = [
            "\\d", "\\D", "\\w", "\\W", "\\s", "\\S", "\\b", "\\B",
            "*?", "+?", "??", "}?", "(?", "\\x", "\\u",
        ]
        return pcreTokens.contains { pattern.contains($0) }
    }

    // MARK: - Smart File Listing (git ls-files + git status + fuzzy relevance + directory map)

    static func listFilesFast(
        in workspace: WorkspaceScope,
        startURL: URL,
        filter: String?,
        glob: String?,
        limit: Int
    ) -> ListResponse {
        let clampedLimit = max(1, min(1000, limit))
        let trimmedGlob = glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        let trimmedFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilter = (trimmedFilter?.isEmpty == false) ? trimmedFilter : nil

        let gitRepo = WorkspaceGit.isGitRepository(at: workspace.rootURL)
        let gitStatusMap: [String: String] = gitRepo ? WorkspaceGit.fileStatusMap(in: workspace) : [:]

        var allEntries: [WorkspaceScope.FileEntry]
        let engine: String

        if gitRepo, let gitEntries = collectFilesWithGit(in: workspace, startURL: startURL, gitStatusMap: gitStatusMap) {
            allEntries = gitEntries
            engine = "git"
        } else {
            allEntries = collectFilesNative(in: workspace, startURL: startURL, gitStatusMap: gitStatusMap)
            engine = "native"
        }

        // Apply glob filter first.
        if let activeGlob {
            allEntries = allEntries.filter { matchesGlob($0.path, pattern: activeGlob) }
        }

        // Compute top-level directory breakdown across the matching set before truncating.
        let topDirs = computeTopDirectories(for: allEntries)

        // Apply fuzzy/substring path ranking when `filter` is provided; otherwise rank dirty + shallow files cleanly.
        if let activeFilter {
            let scored: [(entry: WorkspaceScope.FileEntry, score: Int)] = allEntries.compactMap { entry in
                guard let score = fuzzyPathScore(path: entry.path, query: activeFilter) else { return nil }
                let dirtyBoost = entry.gitStatus != nil ? 15 : 0
                return (entry, score + dirtyBoost)
            }
            let sorted = scored.sorted { a, b in
                if a.score != b.score { return a.score > b.score }
                return a.entry.path < b.entry.path
            }
            let total = sorted.count
            let limited = sorted.prefix(clampedLimit).map(\.entry)
            return ListResponse(
                entries: limited,
                totalMatched: total,
                truncated: total > clampedLimit,
                topDirs: topDirs,
                engine: engine
            )
        }

        let total = allEntries.count
        if total <= clampedLimit {
            allEntries.sort { $0.path < $1.path }
            return ListResponse(
                entries: allEntries,
                totalMatched: total,
                truncated: false,
                topDirs: topDirs,
                engine: engine
            )
        }

        // Large repo (> limit files) with no filter: surface git-dirty files first, then shallower
        // files (root docs/config/manifests before deeply nested files), keeping alphabetical order within each tier.
        allEntries.sort { a, b in
            let aDirty = a.gitStatus != nil
            let bDirty = b.gitStatus != nil
            if aDirty != bDirty { return aDirty }
            let aDepth = a.path.reduce(0) { $0 + ($1 == "/" ? 1 : 0) }
            let bDepth = b.path.reduce(0) { $0 + ($1 == "/" ? 1 : 0) }
            if aDepth != bDepth { return aDepth < bDepth }
            return a.path < b.path
        }

        return ListResponse(
            entries: Array(allEntries.prefix(clampedLimit)),
            totalMatched: total,
            truncated: true,
            topDirs: topDirs,
            engine: engine,
            folders: activeGlob == nil ? folderOverview(for: allEntries.map(\.path), under: startRelative(startURL, in: workspace)) : nil
        )
    }

    private static func startRelative(_ url: URL, in workspace: WorkspaceScope) -> String {
        let rel = workspace.relativePath(for: url)
        return rel == "." || rel.isEmpty ? "" : rel + "/"
    }

    /// The folders under `prefix` with the number of files in them. The largest ones open up first,
    /// for as long as everything fits in `limit` lines.
    static func folderOverview(for paths: [String], under prefix: String, limit: Int = 80) -> [DirectorySummary] {
        func children(of folder: String) -> [String: Int] {
            var counts: [String: Int] = [:]
            for path in paths where path.hasPrefix(folder) {
                let rest = path.dropFirst(folder.count)
                if let slash = rest.firstIndex(of: "/") { counts[folder + rest[...slash], default: 0] += 1 }
            }
            return counts
        }
        var shown = children(of: prefix)
        var closed = shown
        while let next = closed.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }), next.value >= 20, shown.count < limit {
            closed[next.key] = nil
            let inside = children(of: next.key)
            guard shown.count + inside.count <= limit else { continue }
            shown.merge(inside) { a, _ in a }
            closed.merge(inside) { a, _ in a }
        }
        return shown.sorted { $0.key < $1.key }.prefix(limit * 2).map { DirectorySummary(path: $0.key, files: $0.value) }
    }

    /// Scores how well `path` matches a user/agent filter query (exact name > prefix > substring > fuzzy subsequence).
    static func fuzzyPathScore(path: String, query: String) -> Int? {
        let q = query.lowercased()
        let p = path.lowercased()
        let fileName = (p as NSString).lastPathComponent
        let stem = (fileName as NSString).deletingPathExtension

        if fileName == q || stem == q { return 1000 }
        if fileName.hasPrefix(q) { return 800 - min(200, fileName.count) }
        if fileName.contains(q) { return 600 - min(200, fileName.count) }
        if p.contains(q) { return 400 - min(200, p.count) }

        // Fuzzy subsequence match (e.g. "wssearch" -> "WorkspaceSearch.swift" or "chrepl" -> "ChatREPL.swift").
        var qIdx = q.startIndex
        var consecutive = 0
        var maxConsecutive = 0
        var boundaryHits = 0
        var prevWasSep = true
        for ch in p {
            if qIdx < q.endIndex && ch == q[qIdx] {
                qIdx = q.index(after: qIdx)
                consecutive += 1
                if consecutive > maxConsecutive { maxConsecutive = consecutive }
                if prevWasSep { boundaryHits += 1 }
            } else {
                consecutive = 0
            }
            prevWasSep = (ch == "/" || ch == "_" || ch == "-" || ch == ".")
        }
        guard qIdx == q.endIndex else { return nil }
        return 150 + maxConsecutive * 15 + boundaryHits * 20 - min(120, p.count)
    }

    private static func computeTopDirectories(for entries: [WorkspaceScope.FileEntry]) -> [DirectorySummary] {
        var counts: [String: Int] = [:]
        for e in entries {
            if let slash = e.path.firstIndex(of: "/") {
                let top = String(e.path[..<slash]) + "/"
                counts[top, default: 0] += 1
            } else {
                counts["(root)", default: 0] += 1
            }
        }
        return counts
            .map { DirectorySummary(path: $0.key, files: $0.value) }
            .sorted { a, b in
                if a.files != b.files { return a.files > b.files }
                return a.path < b.path
            }
            .prefix(12)
            .map { $0 }
    }

    private static func collectFilesWithGit(
        in workspace: WorkspaceScope,
        startURL: URL,
        gitStatusMap: [String: String]
    ) -> [WorkspaceScope.FileEntry]? {
        let startRel = workspace.relativePath(for: startURL)
        var gitArgs = ["ls-files", "--cached", "--others", "--exclude-standard", "-z"]
        if startRel != "." {
            gitArgs.append("--")
            gitArgs.append(startRel)
        }
        let res = WorkspaceGit.runGit(gitArgs, in: workspace.rootURL, timeoutSeconds: 8.0)
        guard !res.timedOut, res.exitCode == 0 else { return nil }

        let fm = FileManager.default
        var entries: [WorkspaceScope.FileEntry] = []
        var seen: Set<String> = []

        for slice in res.stdout.split(separator: 0x00) {
            if entries.count >= maxSearchScannedFiles { break }
            guard let rawPath = String(data: slice, encoding: .utf8), !rawPath.isEmpty else { continue }
            let rel = rawPath.replacingOccurrences(of: "\\", with: "/")
            if !seen.insert(rel).inserted { continue }
            let parts = rel.split(separator: "/")
            if parts.contains(where: { $0.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(String($0)) }) {
                continue
            }
            // Verify path exists without expensive symlink resolution on every tracked file unless it's a symlink.
            let fullURL = workspace.rootURL.appendingPathComponent(rel)
            guard let vals = try? fullURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey]) else {
                continue
            }
            if vals.isDirectory == true { continue }
            if vals.isSymbolicLink == true {
                guard (try? workspace.resolve(rel)) != nil else { continue }
            }
            guard fm.fileExists(atPath: fullURL.path) else { continue }
            entries.append(WorkspaceScope.FileEntry(
                path: rel,
                bytes: vals.fileSize ?? 0,
                kind: WorkspaceScope.classifyKind(ext: fullURL.pathExtension.lowercased()),
                gitStatus: gitStatusMap[rel]
            ))
        }
        return entries
    }

    private static func collectFilesNative(
        in workspace: WorkspaceScope,
        startURL: URL,
        gitStatusMap: [String: String]
    ) -> [WorkspaceScope.FileEntry] {
        let startRel = workspace.relativePath(for: startURL)
        let startRelClean = startRel == "." ? "" : startRel
        let matchers = GitIgnoreMatcher.loadChain(rootURL: workspace.rootURL, relativeSubdir: startRelClean)
        var entries: [WorkspaceScope.FileEntry] = []

        func walk(dir: URL, relDir: String, depth: Int, activeMatchers: [GitIgnoreMatcher]) {
            guard depth <= WorkspaceScope.maxDepth, entries.count < maxSearchScannedFiles else { return }
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }

            var currentMatchers = activeMatchers
            if depth > 0, !relDir.isEmpty, let nested = GitIgnoreMatcher.load(fromDirectory: dir, baseRelativePath: relDir) {
                currentMatchers.append(nested)
            }

            for name in names.sorted() {
                if entries.count >= maxSearchScannedFiles { break }
                if name.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(name) { continue }
                let item = dir.appendingPathComponent(name)
                guard let resolved = try? workspace.resolve(item.path), fm.fileExists(atPath: resolved.path) else { continue }
                let vals = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                let isDir = vals?.isDirectory == true
                let rel = workspace.relativePath(for: resolved)
                if GitIgnoreMatcher.isIgnored(relativePath: rel, isDirectory: isDir, matchers: currentMatchers) {
                    continue
                }
                if isDir {
                    walk(dir: resolved, relDir: rel, depth: depth + 1, activeMatchers: currentMatchers)
                    continue
                }
                entries.append(WorkspaceScope.FileEntry(
                    path: rel,
                    bytes: vals?.fileSize ?? 0,
                    kind: WorkspaceScope.classifyKind(ext: resolved.pathExtension.lowercased()),
                    gitStatus: gitStatusMap[rel]
                ))
            }
        }

        walk(dir: startURL, relDir: startRelClean, depth: 0, activeMatchers: matchers)
        return entries
    }

    // MARK: - Tier 1: Ripgrep Engine

    private static let cachedRipgrepLock = NSLock()
    nonisolated(unsafe) private static var didProbeRipgrep = false
    nonisolated(unsafe) private static var cachedRipgrepPath: String? = nil

    static func findRipgrepBinary() -> String? {
        cachedRipgrepLock.lock()
        if didProbeRipgrep {
            let hit = cachedRipgrepPath
            cachedRipgrepLock.unlock()
            return hit
        }
        cachedRipgrepLock.unlock()

        let found = probeRipgrepBinary()
        cachedRipgrepLock.lock()
        didProbeRipgrep = true
        cachedRipgrepPath = found
        cachedRipgrepLock.unlock()
        return found
    }

    private static func probeRipgrepBinary() -> String? {
        let fm = FileManager.default
        #if os(Windows)
        let fallbacks: [String] = []
        #else
        let home = userHomeDirectory()
        let fallbacks = [
            "/opt/homebrew/bin/rg",
            "/usr/local/bin/rg",
            "/usr/bin/rg",
            "\(home)/.cargo/bin/rg",
            "\(home)/.local/bin/rg",
        ]
        #endif

        return SearchPath.find("rg") ?? fallbacks.first { fm.fileExists(atPath: $0) && fm.isExecutableFile(atPath: $0) }
    }

    struct RawMatchHit: Equatable, Sendable {
        let relPath: String
        let line: Int
        let text: String
    }

    private static func searchWithRipgrep(
        rgPath: String,
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options
    ) throws -> Response? {
        let targetRel = workspace.relativePath(for: startURL)
        let searchArg = targetRel == "." ? "." : targetRel

        // Collect a slightly wider candidate pool before symbol filtering / definition-first ranking.
        let poolMultiplier = options.symbolsOnly ? 8 : 3
        let rawCollectLimit = min(600, max(options.maxResults + 1, options.maxResults * poolMultiplier))

        var args: [String] = [
            "--json",
            "--no-config",
            "--color", "never",
            "--max-filesize", "\(WorkspaceScope.maxSearchFileBytes)",
            "--max-columns", "\(maxLineSnippetChars)",
            "--max-columns-preview",
            "--max-count", "\(options.filesOnly ? 1 : (options.symbolsOnly ? 80 : (options.maxResults + 1)))",
        ]
        if !WorkspaceGit.isGitRepository(at: workspace.rootURL) {
            args.append("--no-require-git")
        }
        if !options.regex {
            args.append("--fixed-strings")
        }
        if !options.caseSensitive {
            args.append("--ignore-case")
        }

        let pruneGlobs = [
            "!.git/**", "!node_modules/**", "!.build/**", "!DerivedData/**",
            "!__pycache__/**", "!.venv/**", "!venv/**", "!target/**", "!.next/**",
            "!.env", "!.env.*", "!*.pem", "!*.key", "!*.p12", "!*.pfx", "!*.p8",
            "!id_rsa*", "!id_ed25519*", "!credentials*", "!secrets.*",
        ]
        for g in pruneGlobs {
            args.append("--glob")
            args.append(g)
        }
        if let rawGlob = options.glob?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawGlob.isEmpty,
           !rawGlob.unicodeScalars.contains(where: { $0.value == 0 }) {
            let cleanGlob = rawGlob.replacingOccurrences(of: #"^(!?)(?:\./)+"#, with: "$1", options: .regularExpression)
            args.append("--glob")
            args.append(cleanGlob)
        }

        args.append("--")
        args.append(options.query)
        args.append(searchArg)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: rgPath)
        proc.arguments = args
        proc.currentDirectoryURL = workspace.rootURL

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return nil
        }

        final class DataBox: @unchecked Sendable { var data = Data() }
        let errBox = DataBox()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }

        var hits: [RawMatchHit] = []
        var validatedPaths: [String: String?] = [:]
        var seenFiles: Set<String> = []
        var terminatedEarly = false
        var lineBuffer = Data()
        let outHandle = outPipe.fileHandleForReading

        while true {
            let chunk: Data
            do {
                guard let read = try outHandle.read(upToCount: 65536), !read.isEmpty else { break }
                chunk = read
            } catch {
                break
            }
            lineBuffer.append(chunk)
            while let nlIdx = lineBuffer.firstIndex(of: 0x0A) {
                let lineData = lineBuffer.prefix(upTo: nlIdx)
                lineBuffer.removeSubrange(...nlIdx)
                guard !lineData.isEmpty else { continue }
                if let hit = parseRipgrepJSONLine(lineData) {
                    if let safeRel = validateCachedPath(hit.relPath, workspace: workspace, cache: &validatedPaths) {
                        if options.symbolsOnly {
                            let ext = (safeRel as NSString).pathExtension
                            guard WorkspaceOutline.matchDeclarationLine(hit.text, pathExtension: ext) != nil else { continue }
                        }
                        if options.filesOnly && !seenFiles.insert(safeRel).inserted { continue }
                        hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
                        if hits.count >= rawCollectLimit {
                            terminatedEarly = true
                            break
                        }
                    }
                }
            }
            if terminatedEarly {
                if proc.isRunning { proc.terminate() }
                break
            }
        }

        if !terminatedEarly && !lineBuffer.isEmpty, let hit = parseRipgrepJSONLine(lineBuffer) {
            if let safeRel = validateCachedPath(hit.relPath, workspace: workspace, cache: &validatedPaths) {
                let ext = (safeRel as NSString).pathExtension
                if !options.symbolsOnly || WorkspaceOutline.matchDeclarationLine(hit.text, pathExtension: ext) != nil {
                    if !options.filesOnly || seenFiles.insert(safeRel).inserted {
                        hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
                    }
                }
            }
        }

        try? outHandle.close()
        errGroup.wait()
        proc.waitUntilExit()

        let code = proc.terminationStatus
        if !terminatedEarly && code != 0 && code != 1 {
            return nil
        }

        return materializeHits(hits, workspace: workspace, options: options, engine: "rg", alreadyTruncated: terminatedEarly)
    }

    static func parseRipgrepJSONLine(_ data: Data) -> RawMatchHit? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["type"] as? String == "match",
              let payload = obj["data"] as? [String: Any],
              let pathDict = payload["path"] as? [String: Any],
              let rawPath = decodeRipgrepText(pathDict),
              let lineNumber = (payload["line_number"] as? NSNumber)?.intValue,
              let linesDict = payload["lines"] as? [String: Any],
              let rawText = decodeRipgrepText(linesDict) else {
            return nil
        }
        var rel = rawPath.replacingOccurrences(of: "\\", with: "/")
        while rel.hasPrefix("./") { rel = String(rel.dropFirst(2)) }
        return RawMatchHit(relPath: rel, line: lineNumber, text: rawText)
    }

    private static func decodeRipgrepText(_ dict: [String: Any]) -> String? {
        if let t = dict["text"] as? String { return t }
        if let b64 = dict["bytes"] as? String,
           let decoded = Data(base64Encoded: b64),
           let s = String(data: decoded, encoding: .utf8) {
            return s
        }
        return nil
    }

    // MARK: - Tier 2: Git Grep Engine (Native Pathspec Globs + Fast C Index)

    private static func searchWithGitGrep(
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options
    ) -> Response? {
        guard let gitPath = WorkspaceGit.findGitBinary() else { return nil }
        let targetRel = workspace.relativePath(for: startURL)
        let poolMultiplier = options.symbolsOnly ? 8 : 3
        let rawCollectLimit = min(600, max(options.maxResults + 1, options.maxResults * poolMultiplier))

        var args = [
            "grep",
            "-n",
            "-I",
            "--no-color",
            "--untracked",
            "--exclude-standard",
            "-z",
        ]
        if options.regex {
            args.append("-E")
        } else {
            args.append("-F")
        }
        if !options.caseSensitive {
            args.append("-i")
        }
        if options.filesOnly && !options.symbolsOnly {
            args.append("-l")
        }
        args.append("-e")
        args.append(options.query)
        args.append("--")

        // Pass glob directly as Git :(glob) pathspec(s) so Git skips non-matching files before opening them!
        let trimmedGlob = options.glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        if let activeGlob {
            let pathspecs = gitPathspecs(forGlob: activeGlob, subdir: targetRel == "." ? "" : targetRel)
            args.append(contentsOf: pathspecs)
        } else {
            args.append(targetRel == "." ? "." : targetRel)
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: gitPath)
        proc.arguments = args
        proc.currentDirectoryURL = workspace.rootURL

        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["LC_ALL"] = "C"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return nil
        }

        final class DataBox: @unchecked Sendable { var data = Data() }
        let errBox = DataBox()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            errGroup.leave()
        }

        let rawFilesOnlyMode = options.filesOnly && !options.symbolsOnly
        var hits: [RawMatchHit] = []
        var validatedPaths: [String: String?] = [:]
        var seenFiles: Set<String> = []
        var terminatedEarly = false
        var buffer = Data()
        let outHandle = outPipe.fileHandleForReading

        while true {
            let chunk: Data
            do {
                guard let read = try outHandle.read(upToCount: 65536), !read.isEmpty else { break }
                chunk = read
            } catch {
                break
            }
            buffer.append(chunk)
            if rawFilesOnlyMode {
                while let nulIdx = buffer.firstIndex(of: 0x00) {
                    let itemData = buffer.prefix(upTo: nulIdx)
                    buffer.removeSubrange(...nulIdx)
                    guard let rawPath = String(data: itemData, encoding: .utf8), !rawPath.isEmpty else { continue }
                    let rel = rawPath.replacingOccurrences(of: "\\", with: "/")
                    if let activeGlob, !matchesGlob(rel, pattern: activeGlob) { continue }
                    if let safeRel = validateCachedPath(rel, workspace: workspace, cache: &validatedPaths),
                       seenFiles.insert(safeRel).inserted {
                        hits.append(RawMatchHit(relPath: safeRel, line: 1, text: ""))
                        if hits.count >= rawCollectLimit {
                            terminatedEarly = true
                            break
                        }
                    }
                }
            } else {
                while let nlIdx = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer.prefix(upTo: nlIdx)
                    buffer.removeSubrange(...nlIdx)
                    guard !lineData.isEmpty else { continue }
                    if let hit = parseGitGrepNullLine(lineData) {
                        if let activeGlob, !matchesGlob(hit.relPath, pattern: activeGlob) { continue }
                        if let safeRel = validateCachedPath(hit.relPath, workspace: workspace, cache: &validatedPaths) {
                            if options.symbolsOnly {
                                let ext = (safeRel as NSString).pathExtension
                                guard WorkspaceOutline.matchDeclarationLine(hit.text, pathExtension: ext) != nil else { continue }
                            }
                            if options.filesOnly && !seenFiles.insert(safeRel).inserted { continue }
                            hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
                            if hits.count >= rawCollectLimit {
                                terminatedEarly = true
                                break
                            }
                        }
                    }
                }
            }
            if terminatedEarly {
                if proc.isRunning { proc.terminate() }
                break
            }
        }

        try? outHandle.close()
        errGroup.wait()
        proc.waitUntilExit()

        let code = proc.terminationStatus
        if !terminatedEarly && code != 0 && code != 1 {
            return nil
        }

        return materializeHits(hits, workspace: workspace, options: options, engine: "git-grep", alreadyTruncated: terminatedEarly)
    }

    /// Converts a user glob (`*.swift`, `Sources/**/*.swift`, `*.{ts,tsx}`) into Git `:(glob)` pathspecs.
    static func gitPathspecs(forGlob rawGlob: String, subdir: String) -> [String] {
        let expanded = expandBraces(rawGlob)
        return expanded.map { pat in
            var p = pat.replacingOccurrences(of: "\\", with: "/")
            while p.hasPrefix("./") { p = String(p.dropFirst(2)) }
            let isNegated = p.hasPrefix("!")
            if isNegated { p.removeFirst() }
            let prefixed: String
            if !subdir.isEmpty {
                if p.contains("/") {
                    prefixed = p.hasPrefix(subdir + "/") ? p : "\(subdir)/\(p)"
                } else {
                    prefixed = "\(subdir)/**/\(p)"
                }
            } else {
                prefixed = p.contains("/") ? p : "**/" + p
            }
            return isNegated ? ":(exclude,glob)\(prefixed)" : ":(glob)\(prefixed)"
        }
    }

    /// Parses one `git grep -n -z` line (`<path>\0<line>\0<text>`).
    static func parseGitGrepNullLine(_ data: Data) -> RawMatchHit? {
        guard let firstNul = data.firstIndex(of: 0x00) else { return nil }
        let afterFirst = data.index(after: firstNul)
        guard afterFirst < data.endIndex,
              let secondNul = data[afterFirst...].firstIndex(of: 0x00) else {
            return nil
        }
        guard let rawPath = String(data: data[..<firstNul], encoding: .utf8),
              let lineStr = String(data: data[afterFirst..<secondNul], encoding: .utf8),
              let lineNum = Int(lineStr) else {
            return nil
        }
        let textStart = data.index(after: secondNul)
        let text = textStart <= data.endIndex ? String(decoding: data[textStart...], as: UTF8.self) : ""
        var rel = rawPath.replacingOccurrences(of: "\\", with: "/")
        while rel.hasPrefix("./") { rel = String(rel.dropFirst(2)) }
        return RawMatchHit(relPath: rel, line: lineNum, text: text)
    }

    private static func validateCachedPath(
        _ rawPath: String,
        workspace: WorkspaceScope,
        cache: inout [String: String?]
    ) -> String? {
        if let cached = cache[rawPath] { return cached }
        if let resolved = try? workspace.resolve(rawPath) {
            let rel = workspace.relativePath(for: resolved)
            cache[rawPath] = rel
            return rel
        }
        cache[rawPath] = nil
        return nil
    }

    private static func materializeHits(
        _ rawHits: [RawMatchHit],
        workspace: WorkspaceScope,
        options: Options,
        engine: String,
        alreadyTruncated: Bool
    ) -> Response {
        // Rank definitions ahead of call sites before selecting the top maxResults + 1 hits.
        let rankedHits = rankRawHits(rawHits, query: options.query, filesOnly: options.filesOnly)
        let limited = rankedHits.prefix(options.maxResults + 1)

        var fileLinesCache: [String: [String]] = [:]
        var matches: [WorkspaceScope.SearchMatch] = []
        matches.reserveCapacity(min(limited.count, options.maxResults))

        for item in limited {
            let hit = item.hit
            var ctxBlock: String? = nil
            if options.contextLines > 0 && !options.filesOnly {
                let allLines: [String]
                if let cached = fileLinesCache[hit.relPath] {
                    allLines = cached
                } else if let url = try? workspace.resolve(hit.relPath),
                          let data = try? WorkspaceScope.readBounded(
                              from: url,
                              maxBytes: WorkspaceScope.maxSearchFileBytes,
                              limitLabel: "2 MB search"
                          ),
                          let text = String(data: data, encoding: .utf8) {
                    let split = WorkspaceDiff.splitLines(text)
                    fileLinesCache[hit.relPath] = split
                    allLines = split
                } else {
                    allLines = []
                }
                if !allLines.isEmpty {
                    let idx = max(0, min(allLines.count - 1, hit.line - 1))
                    let lo = max(0, idx - options.contextLines)
                    let hi = min(allLines.count, idx + options.contextLines + 1)
                    ctxBlock = WorkspaceDiff.formatNumbered(Array(allLines[lo..<hi]), startLine: lo + 1)
                }
            }
            matches.append(WorkspaceScope.SearchMatch(
                path: hit.relPath,
                line: hit.line,
                text: options.filesOnly ? "" : clipSnippet(hit.text),
                context: ctxBlock,
                symbolKind: item.symbolKind
            ))
        }

        return enforceResponseCap(
            matches,
            maxResults: options.maxResults,
            engine: engine,
            alreadyTruncated: alreadyTruncated || rankedHits.count > options.maxResults
        )
    }

    private static func rankRawHits(
        _ hits: [RawMatchHit],
        query: String,
        filesOnly: Bool
    ) -> [(hit: RawMatchHit, symbolKind: String?, score: Int)] {
        if filesOnly {
            return hits
                .sorted { $0.relPath < $1.relPath }
                .map { ($0, nil, 0) }
        }
        let lowerQ = query.lowercased()
        let scored = hits.map { hit -> (hit: RawMatchHit, symbolKind: String?, score: Int) in
            let ext = (hit.relPath as NSString).pathExtension
            let decl = WorkspaceOutline.matchDeclarationLine(hit.text, pathExtension: ext)
            var score = decl != nil ? 100 : 0
            if containsWholeWord(hit.text.lowercased(), word: lowerQ) {
                score += 25
            }
            if !hit.relPath.lowercased().contains("test") {
                score += 5
            }
            return (hit, decl?.kind, score)
        }
        return scored.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.hit.relPath != b.hit.relPath { return a.hit.relPath < b.hit.relPath }
            return a.hit.line < b.hit.line
        }
    }

    private static func rankAndCap(
        _ matches: [WorkspaceScope.SearchMatch],
        query: String,
        options: Options,
        engine: String,
        alreadyTruncated: Bool
    ) -> Response {
        if options.filesOnly {
            let sorted = matches.sorted { $0.path < $1.path }
            return enforceResponseCap(sorted, maxResults: options.maxResults, engine: engine, alreadyTruncated: alreadyTruncated)
        }
        let lowerQ = query.lowercased()
        let scored = matches.map { m -> (match: WorkspaceScope.SearchMatch, score: Int) in
            var score = m.symbolKind != nil ? 100 : 0
            if containsWholeWord(m.text.lowercased(), word: lowerQ) {
                score += 25
            }
            if !m.path.lowercased().contains("test") {
                score += 5
            }
            return (m, score)
        }
        let ordered = scored.sorted { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.match.path != b.match.path { return a.match.path < b.match.path }
            return a.match.line < b.match.line
        }.map(\.match)
        return enforceResponseCap(ordered, maxResults: options.maxResults, engine: engine, alreadyTruncated: alreadyTruncated)
    }

    private static func containsWholeWord(_ text: String, word: String) -> Bool {
        guard !word.isEmpty, let range = text.range(of: word) else { return false }
        let beforeOK: Bool = {
            guard range.lowerBound > text.startIndex else { return true }
            let ch = text[text.index(before: range.lowerBound)]
            return !(ch.isLetter || ch.isNumber || ch == "_")
        }()
        let afterOK: Bool = {
            guard range.upperBound < text.endIndex else { return true }
            let ch = text[range.upperBound]
            return !(ch.isLetter || ch.isNumber || ch == "_")
        }()
        return beforeOK && afterOK
    }

    private static func enforceResponseCap(
        _ matches: [WorkspaceScope.SearchMatch],
        maxResults: Int,
        engine: String,
        alreadyTruncated: Bool
    ) -> Response {
        var truncated = alreadyTruncated || matches.count > maxResults
        var kept: [WorkspaceScope.SearchMatch] = []
        var totalBytes = 0

        for m in matches.prefix(maxResults) {
            let estBytes = m.path.utf8.count + m.text.utf8.count + (m.context?.utf8.count ?? 0) + 32
            if !kept.isEmpty && totalBytes + estBytes > maxResponseBytes {
                truncated = true
                break
            }
            kept.append(m)
            totalBytes += estBytes
        }
        return Response(matches: kept, truncated: truncated, engine: engine)
    }

    // MARK: - Tier 3: Multi-Core Raw-Byte Native Swift Engine

    private static func searchNative(
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options,
        bytePattern: ByteLiteralPattern?,
        compiledRegex: NSRegularExpression?
    ) -> Response {
        let candidates = collectSearchCandidates(
            in: workspace,
            startURL: startURL,
            glob: options.glob
        )
        guard !candidates.isEmpty else {
            return Response(matches: [], truncated: false, engine: "native")
        }

        let poolLimit = min(600, max(options.maxResults + 1, options.maxResults * (options.symbolsOnly ? 8 : 3)))

        if candidates.count < 16 {
            var collected: [WorkspaceScope.SearchMatch] = []
            var hitPool = false
            for item in candidates {
                if collected.count >= poolLimit { hitPool = true; break }
                let remaining = poolLimit - collected.count
                let found = scanSingleFile(
                    url: item.url,
                    relativePath: item.relPath,
                    query: options.query,
                    bytePattern: bytePattern,
                    regex: compiledRegex,
                    caseSensitive: options.caseSensitive,
                    filesOnly: options.filesOnly,
                    symbolsOnly: options.symbolsOnly,
                    contextLines: options.contextLines,
                    limit: remaining,
                    workspaceRoot: workspace.rootURL
                )
                collected.append(contentsOf: found)
            }
            return rankAndCap(collected, query: options.query, options: options, engine: "native", alreadyTruncated: hitPool)
        }

        let workerCount = min(candidates.count, max(2, min(ProcessInfo.processInfo.activeProcessorCount, 8)))
        let chunkSize = (candidates.count + workerCount - 1) / workerCount

        final class SharedCollector: @unchecked Sendable {
            private let lock = NSLock()
            var buckets: [[WorkspaceScope.SearchMatch]]
            var totalCount = 0
            let limit: Int

            init(workerCount: Int, limit: Int) {
                self.buckets = Array(repeating: [], count: workerCount)
                self.limit = limit
            }

            var isFull: Bool {
                lock.withLock { totalCount >= limit }
            }

            func record(worker: Int, matches: [WorkspaceScope.SearchMatch]) -> Bool {
                guard !matches.isEmpty else { return false }
                return lock.withLock {
                    buckets[worker].append(contentsOf: matches)
                    totalCount += matches.count
                    return totalCount >= limit
                }
            }
        }

        let collector = SharedCollector(workerCount: workerCount, limit: poolLimit)
        DispatchQueue.concurrentPerform(iterations: workerCount) { worker in
            let lo = worker * chunkSize
            let hi = min(candidates.count, lo + chunkSize)
            guard lo < hi else { return }
            for idx in lo..<hi {
                if collector.isFull { break }
                let item = candidates[idx]
                let found = scanSingleFile(
                    url: item.url,
                    relativePath: item.relPath,
                    query: options.query,
                    bytePattern: bytePattern,
                    regex: compiledRegex,
                    caseSensitive: options.caseSensitive,
                    filesOnly: options.filesOnly,
                    symbolsOnly: options.symbolsOnly,
                    contextLines: options.contextLines,
                    limit: poolLimit,
                    workspaceRoot: workspace.rootURL
                )
                if collector.record(worker: worker, matches: found) {
                    break
                }
            }
        }

        var merged: [WorkspaceScope.SearchMatch] = []
        for bucket in collector.buckets {
            merged.append(contentsOf: bucket)
        }
        return rankAndCap(
            merged,
            query: options.query,
            options: options,
            engine: "native",
            alreadyTruncated: collector.isFull
        )
    }

    private struct SearchCandidate: Sendable {
        let url: URL
        let relPath: String
    }

    /// Merges matches from rich document files (PDF, Excel, Word, PowerPoint, plugins) that
    /// `rg` and `git grep` skip as binary files.
    private static func mergeRichDocumentHits(
        into response: Response,
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options
    ) -> Response {
        guard !options.symbolsOnly else { return response }
        let richExts = DocumentWorkspaceBridge.richBinaryDocumentExtensions(workspaceRoot: workspace.rootURL)
        guard !richExts.isEmpty else { return response }
        let remaining = options.maxResults - response.matches.count
        guard remaining > 0 else { return response }

        let candidates = collectSearchCandidates(
            in: workspace,
            startURL: startURL,
            glob: options.glob,
            richDocumentsOnly: true
        )
        guard !candidates.isEmpty else { return response }

        let alreadyMatchedPaths = Set(response.matches.map(\.path))
        var extra: [WorkspaceScope.SearchMatch] = []
        for item in candidates {
            if extra.count >= remaining + 1 { break }
            // Avoid duplicating hits for text-based extensions already scanned by rg/git grep.
            if alreadyMatchedPaths.contains(item.relPath) { continue }
            let hits = DocumentWorkspaceBridge.searchDocument(
                url: item.url,
                relativePath: item.relPath,
                query: options.query,
                regex: options.regex,
                caseSensitive: options.caseSensitive,
                filesOnly: options.filesOnly,
                limit: (remaining + 1) - extra.count,
                workspaceRoot: workspace.rootURL
            )
            extra.append(contentsOf: hits)
        }
        guard !extra.isEmpty else { return response }
        let combined = response.matches + extra
        return rankAndCap(
            combined,
            query: options.query,
            options: options,
            engine: response.engine,
            alreadyTruncated: response.truncated || combined.count > options.maxResults
        )
    }

    private static func collectSearchCandidates(
        in workspace: WorkspaceScope,
        startURL: URL,
        glob: String?,
        richDocumentsOnly: Bool = false
    ) -> [SearchCandidate] {
        let trimmedGlob = glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        let richExts = DocumentWorkspaceBridge.richBinaryDocumentExtensions(workspaceRoot: workspace.rootURL)
        var candidates: [SearchCandidate] = []
        var scannedCount = 0

        func walk(dir: URL, relDir: String, depth: Int, matchers: [GitIgnoreMatcher]) {
            guard depth <= maxSearchDepth, scannedCount < maxSearchScannedFiles else { return }
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }

            var activeMatchers = matchers
            if depth > 0, !relDir.isEmpty, let nested = GitIgnoreMatcher.load(fromDirectory: dir, baseRelativePath: relDir) {
                activeMatchers.append(nested)
            }

            for name in names.sorted() {
                if scannedCount >= maxSearchScannedFiles { break }
                if name.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(name) { continue }
                let item = dir.appendingPathComponent(name)
                guard let resolved = try? workspace.resolve(item.path) else { continue }
                let vals = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
                let isDir = vals?.isDirectory == true
                let rel = workspace.relativePath(for: resolved)

                if GitIgnoreMatcher.isIgnored(relativePath: rel, isDirectory: isDir, matchers: activeMatchers) {
                    continue
                }

                if isDir {
                    walk(dir: resolved, relDir: rel, depth: depth + 1, matchers: activeMatchers)
                    continue
                }
                guard vals?.isRegularFile != false else { continue }
                scannedCount += 1

                let ext = resolved.pathExtension.lowercased()
                let isRich = richExts.contains(ext)
                if richDocumentsOnly {
                    if !isRich { continue }
                } else {
                    if binaryExtensions.contains(ext) && !isRich { continue }
                }
                let maxFileSize = isRich ? DocumentWorkspaceBridge.maxRichDocumentBytes : WorkspaceScope.maxSearchFileBytes
                if let size = vals?.fileSize, size > maxFileSize { continue }
                if let activeGlob, !matchesGlob(rel, pattern: activeGlob) { continue }

                candidates.append(SearchCandidate(url: resolved, relPath: rel))
            }
        }

        let startRel = workspace.relativePath(for: startURL)
        let startRelClean = startRel == "." ? "" : startRel
        let initialMatchers = GitIgnoreMatcher.loadChain(rootURL: workspace.rootURL, relativeSubdir: startRelClean)
        walk(dir: startURL, relDir: startRelClean, depth: 0, matchers: initialMatchers)
        return candidates
    }

    private static func scanSingleFile(
        url: URL,
        relativePath: String,
        query: String,
        bytePattern: ByteLiteralPattern?,
        regex: NSRegularExpression?,
        caseSensitive: Bool,
        filesOnly: Bool,
        symbolsOnly: Bool,
        contextLines: Int,
        limit: Int,
        workspaceRoot: URL? = nil
    ) -> [WorkspaceScope.SearchMatch] {
        guard limit > 0 else { return [] }
        if let workspaceRoot, DocumentWorkspaceBridge.isRichDocument(url: url, workspaceRoot: workspaceRoot) {
            guard !symbolsOnly else { return [] }
            return DocumentWorkspaceBridge.searchDocument(
                url: url,
                relativePath: relativePath,
                query: query,
                regex: regex != nil,
                caseSensitive: caseSensitive,
                filesOnly: filesOnly,
                limit: limit,
                workspaceRoot: workspaceRoot
            )
        }
        guard let data = try? WorkspaceScope.readBounded(
            from: url,
            maxBytes: WorkspaceScope.maxSearchFileBytes,
            limitLabel: "2 MB search"
        ), !data.isEmpty else {
            return []
        }

        let ext = (relativePath as NSString).pathExtension

        // Ultra-fast raw-byte path: zero String allocation for non-matching files!
        if let bytePattern {
            return data.withUnsafeBytes { rawBuf -> [WorkspaceScope.SearchMatch] in
                let bytes = rawBuf.bindMemory(to: UInt8.self)
                let count = bytes.count
                let checkLimit = min(512, count)
                for k in 0..<checkLimit where bytes[k] == 0 {
                    return []
                }

                guard var hitPos = bytePattern.firstMatch(in: bytes, from: 0) else {
                    return []
                }

                if filesOnly && !symbolsOnly {
                    return [WorkspaceScope.SearchMatch(path: relativePath, line: 1, text: "", context: nil)]
                }

                // Walk matches incrementally in raw bytes, counting newlines O(1) amortized!
                var matches: [WorkspaceScope.SearchMatch] = []
                var cursorForLines = 0
                var currentLine = 1
                var cachedLines: [String]? = nil

                while true {
                    // Advance newline count up to hitPos
                    while cursorForLines < hitPos {
                        if bytes[cursorForLines] == 0x0A { currentLine += 1 }
                        cursorForLines += 1
                    }
                    // Find line start & line end around hitPos
                    var lineStart = hitPos
                    while lineStart > 0 && bytes[lineStart - 1] != 0x0A {
                        lineStart -= 1
                    }
                    var lineEnd = hitPos + bytePattern.needle.count
                    while lineEnd < count && bytes[lineEnd] != 0x0A {
                        lineEnd += 1
                    }
                    let trimmedEnd = (lineEnd > lineStart && bytes[lineEnd - 1] == 0x0D) ? (lineEnd - 1) : lineEnd
                    let lineSlice = UnsafeBufferPointer(rebasing: bytes[lineStart..<trimmedEnd])
                    let lineText = String(decoding: lineSlice, as: UTF8.self)
                    let decl = WorkspaceOutline.matchDeclarationLine(lineText, pathExtension: ext)

                    if !symbolsOnly || decl != nil {
                        if filesOnly {
                            return [WorkspaceScope.SearchMatch(path: relativePath, line: currentLine, text: "", context: nil, symbolKind: decl?.kind)]
                        }
                        var ctxBlock: String? = nil
                        if contextLines > 0 {
                            if cachedLines == nil, let fullText = String(data: data, encoding: .utf8) {
                                cachedLines = WorkspaceDiff.splitLines(fullText)
                            }
                            if let allLines = cachedLines, !allLines.isEmpty {
                                let idx = max(0, min(allLines.count - 1, currentLine - 1))
                                let lo = max(0, idx - contextLines)
                                let hi = min(allLines.count, idx + contextLines + 1)
                                ctxBlock = WorkspaceDiff.formatNumbered(Array(allLines[lo..<hi]), startLine: lo + 1)
                            }
                        }
                        matches.append(WorkspaceScope.SearchMatch(
                            path: relativePath,
                            line: currentLine,
                            text: clipSnippet(lineText),
                            context: ctxBlock,
                            symbolKind: decl?.kind
                        ))
                        if matches.count >= limit { break }
                    }

                    // Advance past end of this line so we report at most one match per line.
                    let nextSearch = lineEnd + 1
                    guard nextSearch < count, let nextHit = bytePattern.firstMatch(in: bytes, from: nextSearch) else {
                        break
                    }
                    hitPos = nextHit
                }
                return matches
            }
        }

        // Regex or non-ASCII case-insensitive path.
        if data.prefix(512).contains(0) {
            return []
        }
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        if let regex {
            let fullRange = NSRange(location: 0, length: (text as NSString).length)
            guard regex.firstMatch(in: text, options: [], range: fullRange) != nil else {
                return []
            }
        } else {
            let compareOpts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            guard text.range(of: query, options: compareOpts) != nil else {
                return []
            }
        }

        if filesOnly && !symbolsOnly {
            return [WorkspaceScope.SearchMatch(path: relativePath, line: 1, text: "", context: nil)]
        }

        let allLines = WorkspaceDiff.splitLines(text)
        let compareOpts: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
        var matches: [WorkspaceScope.SearchMatch] = []

        for (idx, rawLine) in allLines.enumerated() {
            let matched: Bool
            if let regex {
                let nsRange = NSRange(location: 0, length: (rawLine as NSString).length)
                matched = regex.firstMatch(in: rawLine, options: [], range: nsRange) != nil
            } else {
                matched = rawLine.range(of: query, options: compareOpts) != nil
            }
            guard matched else { continue }

            let decl = WorkspaceOutline.matchDeclarationLine(rawLine, pathExtension: ext)
            if symbolsOnly && decl == nil { continue }

            if filesOnly {
                return [WorkspaceScope.SearchMatch(path: relativePath, line: idx + 1, text: "", context: nil, symbolKind: decl?.kind)]
            }

            let ctxBlock: String?
            if contextLines > 0 {
                let lo = max(0, idx - contextLines)
                let hi = min(allLines.count, idx + contextLines + 1)
                ctxBlock = WorkspaceDiff.formatNumbered(Array(allLines[lo..<hi]), startLine: lo + 1)
            } else {
                ctxBlock = nil
            }
            matches.append(WorkspaceScope.SearchMatch(
                path: relativePath,
                line: idx + 1,
                text: clipSnippet(rawLine),
                context: ctxBlock,
                symbolKind: decl?.kind
            ))
            if matches.count >= limit { break }
        }
        return matches
    }

    private static func clipSnippet(_ rawLine: String) -> String {
        let snippet = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return snippet.count > maxLineSnippetChars
            ? String(snippet.prefix(maxLineSnippetChars)) + "... [truncated]"
            : snippet
    }

    // MARK: - Glob Matching

    /// Matches a relative workspace path against a glob pattern (`*.swift`, `docs/**/*.md`, `*.{ts,tsx}`).
    static func matchesGlob(_ relativePath: String, pattern rawPattern: String) -> Bool {
        let normPath = relativePath.replacingOccurrences(of: "\\", with: "/")
        let trimmed = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let patterns = expandBraces(trimmed)
        for pat in patterns {
            var p = pat.replacingOccurrences(of: "\\", with: "/")
            if p.hasPrefix("./") { p = String(p.dropFirst(2)) }
            let hasWildcard = p.contains("*") || p.contains("?") || p.contains("[")
            if !hasWildcard {
                let clean = p.hasSuffix("/") ? String(p.dropLast()) : p
                if normPath == clean || normPath.hasPrefix(clean + "/") || (normPath as NSString).lastPathComponent == clean {
                    return true
                }
                continue
            }
            let target: String
            if p.contains("/") {
                target = normPath
            } else {
                target = (normPath as NSString).lastPathComponent
            }
            if matchGlobRegex(target, pattern: p) {
                return true
            }
        }
        return false
    }

    private static func expandBraces(_ pattern: String) -> [String] {
        guard let open = pattern.firstIndex(of: "{"),
              let close = pattern[open...].firstIndex(of: "}"),
              close > open else {
            return [pattern]
        }
        let prefix = String(pattern[..<open])
        let inner = String(pattern[pattern.index(after: open)..<close])
        let suffix = String(pattern[pattern.index(after: close)...])
        let parts = inner.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return [pattern] }
        return parts.flatMap { expandBraces(prefix + $0 + suffix) }
    }

    private static func matchGlobRegex(_ text: String, pattern: String) -> Bool {
        var rx = "^"
        let chars = Array(pattern)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "*" {
                if i + 1 < chars.count && chars[i + 1] == "*" {
                    if i + 2 < chars.count && chars[i + 2] == "/" {
                        rx += "(?:.*/)?"
                        i += 3
                    } else {
                        rx += ".*"
                        i += 2
                    }
                } else {
                    rx += "[^/]*"
                    i += 1
                }
            } else if c == "?" {
                rx += "[^/]"
                i += 1
            } else {
                rx += NSRegularExpression.escapedPattern(for: String(c))
                i += 1
            }
        }
        rx += "$"
        guard let re = try? NSRegularExpression(pattern: rx, options: [.caseInsensitive]) else {
            return false
        }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return re.firstMatch(in: text, options: [], range: range) != nil
    }

    // MARK: - Lightweight .gitignore Support

    struct GitIgnoreMatcher: Sendable {
        struct Rule: Sendable {
            let pattern: String
            let negated: Bool
            let directoryOnly: Bool
            let anchored: Bool
        }

        let baseRelativePath: String
        let rules: [Rule]

        static func loadChain(rootURL: URL, relativeSubdir: String) -> [GitIgnoreMatcher] {
            var out: [GitIgnoreMatcher] = []
            if let root = load(fromDirectory: rootURL, baseRelativePath: "") {
                out.append(root)
            }
            guard !relativeSubdir.isEmpty else { return out }
            var currentURL = rootURL
            var currentRel = ""
            for part in relativeSubdir.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
                let name = String(part)
                currentURL = currentURL.appendingPathComponent(name)
                currentRel = currentRel.isEmpty ? name : "\(currentRel)/\(name)"
                if let m = load(fromDirectory: currentURL, baseRelativePath: currentRel) {
                    out.append(m)
                }
            }
            return out
        }

        static func load(fromDirectory dir: URL, baseRelativePath: String) -> GitIgnoreMatcher? {
            let file = dir.appendingPathComponent(".gitignore")
            guard let data = try? WorkspaceScope.readBounded(from: file, maxBytes: 128 * 1024, limitLabel: "128 KB .gitignore"),
                  let text = String(data: data, encoding: .utf8) else {
                return nil
            }
            var rules: [Rule] = []
            for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                var line = String(rawLine).trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                var negated = false
                if line.hasPrefix("!") {
                    negated = true
                    line.removeFirst()
                }
                var directoryOnly = false
                if line.hasSuffix("/") {
                    directoryOnly = true
                    while line.hasSuffix("/") { line.removeLast() }
                }
                var anchored = false
                if line.hasPrefix("/") {
                    anchored = true
                    line.removeFirst()
                } else if line.contains("/") {
                    anchored = true
                }
                guard !line.isEmpty else { continue }
                rules.append(Rule(pattern: line, negated: negated, directoryOnly: directoryOnly, anchored: anchored))
            }
            guard !rules.isEmpty else { return nil }
            return GitIgnoreMatcher(baseRelativePath: baseRelativePath, rules: rules)
        }

        static func isIgnored(relativePath: String, isDirectory: Bool, matchers: [GitIgnoreMatcher]) -> Bool {
            var ignored = false
            for matcher in matchers {
                let scopedPath: String
                if matcher.baseRelativePath.isEmpty {
                    scopedPath = relativePath
                } else if relativePath.hasPrefix(matcher.baseRelativePath + "/") {
                    scopedPath = String(relativePath.dropFirst(matcher.baseRelativePath.count + 1))
                } else {
                    continue
                }
                let fileName = (scopedPath as NSString).lastPathComponent
                for rule in matcher.rules {
                    if rule.directoryOnly && !isDirectory { continue }
                    let target = rule.anchored ? scopedPath : fileName
                    if WorkspaceSearch.matchGlobRegex(target, pattern: rule.pattern) {
                        ignored = !rule.negated
                    }
                }
            }
            return ignored
        }
    }
}
