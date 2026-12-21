import Foundation

/// Fast, sandbox-enforced local file search, file listing, and `.gitignore`/glob matching.
///
/// Search uses a 3-tier strategy so large repositories stay fast on every machine:
/// 1. `rg` (ripgrep) when installed (SIMD-accelerated, respects `.gitignore`).
/// 2. `git grep` inside a Git repository when `rg` is not installed (Git's compiled C index + threads).
/// 3. Multi-core parallel native Swift scanner with `.gitignore` chain, binary detection, and whole-file pre-filtering.
///
/// File listing uses `git ls-files` inside Git repositories for instant `.gitignore`-accurate listing
/// at arbitrary depth, falling back to a deep `.gitignore`-aware walker outside Git repos.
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
        var contextLines: Int = 0
        var maxResults: Int = WorkspaceScope.maxSearchMatches
        var engine: Engine = .auto
    }

    struct Response: Sendable, Equatable {
        let matches: [WorkspaceScope.SearchMatch]
        let truncated: Bool
        let engine: String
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
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "odt",
        "ttf", "otf", "woff", "woff2", "eot",
        "o", "a", "so", "dylib", "dll", "exe", "lib", "class", "pyc", "pyo", "wasm", "node",
        "antk", "gguf", "safetensors", "onnx", "tflite", "mlmodel", "metallib", "spv", "bin",
        "sqlite", "sqlite3", "db", "pack", "idx",
    ]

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
                regex: compiledRegex,
                caseSensitive: options.caseSensitive,
                filesOnly: options.filesOnly,
                contextLines: options.contextLines,
                limit: options.maxResults + 1
            )
            return enforceResponseCap(result, maxResults: options.maxResults, engine: "native", alreadyTruncated: false)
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
                return rgResponse
            }
        }

        // Tier 2: git grep inside a Git repository (fast C-indexed multi-threaded search).
        if options.engine == .auto || options.engine == .gitGrep {
            if WorkspaceGit.isGitRepository(at: workspace.rootURL),
               let gitResponse = searchWithGitGrep(
                   workspace: workspace,
                   startURL: startURL,
                   options: options
               ) {
                return gitResponse
            }
        }

        // Tier 3: multi-core parallel native Swift scanner.
        return searchNative(
            workspace: workspace,
            startURL: startURL,
            options: options,
            compiledRegex: compiledRegex
        )
    }

    // MARK: - Fast File Listing (git ls-files -> native deep walker)

    static func listFilesFast(
        in workspace: WorkspaceScope,
        startURL: URL,
        filter: String?,
        glob: String?,
        limit: Int
    ) -> (entries: [WorkspaceScope.FileEntry], truncated: Bool) {
        let clampedLimit = max(1, min(1000, limit))
        let trimmedGlob = glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        let activeFilter = (filter?.isEmpty == false) ? filter?.lowercased() : nil

        // Fast path inside Git repos: git ls-files returns tracked + unignored untracked files in milliseconds.
        if WorkspaceGit.isGitRepository(at: workspace.rootURL),
           let gitList = listFilesWithGit(
               in: workspace,
               startURL: startURL,
               filter: activeFilter,
               glob: activeGlob,
               limit: clampedLimit
           ) {
            return gitList
        }

        // Fallback: deep .gitignore-aware native walker (scans past limit when filtering).
        let startRel = workspace.relativePath(for: startURL)
        let startRelClean = startRel == "." ? "" : startRel
        let matchers = GitIgnoreMatcher.loadChain(rootURL: workspace.rootURL, relativeSubdir: startRelClean)
        var entries: [WorkspaceScope.FileEntry] = []
        var truncated = false
        var visited = 0

        func walk(dir: URL, relDir: String, depth: Int, activeMatchers: [GitIgnoreMatcher]) {
            guard depth <= WorkspaceScope.maxDepth, visited < maxSearchScannedFiles else { return }
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }

            var currentMatchers = activeMatchers
            if depth > 0, !relDir.isEmpty, let nested = GitIgnoreMatcher.load(fromDirectory: dir, baseRelativePath: relDir) {
                currentMatchers.append(nested)
            }

            for name in names.sorted() {
                if visited >= maxSearchScannedFiles { break }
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
                visited += 1
                if let activeFilter, !rel.lowercased().contains(activeFilter) { continue }
                if let activeGlob, !matchesGlob(rel, pattern: activeGlob) { continue }
                if entries.count >= clampedLimit {
                    truncated = true
                    return
                }
                let size = vals?.fileSize ?? 0
                entries.append(WorkspaceScope.FileEntry(
                    path: rel,
                    bytes: size,
                    kind: WorkspaceScope.classifyKind(ext: resolved.pathExtension.lowercased())
                ))
            }
        }

        walk(dir: startURL, relDir: startRelClean, depth: 0, activeMatchers: matchers)
        entries.sort { $0.path < $1.path }
        return (entries, truncated)
    }

    private static func listFilesWithGit(
        in workspace: WorkspaceScope,
        startURL: URL,
        filter: String?,
        glob: String?,
        limit: Int
    ) -> (entries: [WorkspaceScope.FileEntry], truncated: Bool)? {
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
        var truncated = false
        var seen: Set<String> = []

        for slice in res.stdout.split(separator: 0x00) {
            guard let rawPath = String(data: slice, encoding: .utf8), !rawPath.isEmpty else { continue }
            let rel = rawPath.replacingOccurrences(of: "\\", with: "/")
            if !seen.insert(rel).inserted { continue }
            // Quick lexical reject before filesystem stat.
            let parts = rel.split(separator: "/")
            if parts.contains(where: { $0.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(String($0)) }) {
                continue
            }
            if let filter, !rel.lowercased().contains(filter) { continue }
            if let glob, !matchesGlob(rel, pattern: glob) { continue }

            guard let resolved = try? workspace.resolve(rel), fm.fileExists(atPath: resolved.path) else { continue }
            let vals = try? resolved.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if vals?.isDirectory == true { continue }
            if entries.count >= limit {
                truncated = true
                break
            }
            entries.append(WorkspaceScope.FileEntry(
                path: workspace.relativePath(for: resolved),
                bytes: vals?.fileSize ?? 0,
                kind: WorkspaceScope.classifyKind(ext: resolved.pathExtension.lowercased())
            ))
        }

        entries.sort { $0.path < $1.path }
        return (entries, truncated)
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
        let exeName = "rg.exe"
        let sep: Character = ";"
        let fallbacks: [String] = []
        #else
        let exeName = "rg"
        let sep: Character = ":"
        let home = userHomeDirectory()
        let fallbacks = [
            "/opt/homebrew/bin/rg",
            "/usr/local/bin/rg",
            "/usr/bin/rg",
            "\(home)/.cargo/bin/rg",
            "\(home)/.local/bin/rg",
        ]
        #endif

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: sep) where !dir.isEmpty {
                let candidate = (String(dir) as NSString).appendingPathComponent(exeName)
                if fm.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        for candidate in fallbacks where fm.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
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

        var args: [String] = [
            "--json",
            "--no-config",
            "--color", "never",
            "--max-filesize", "\(WorkspaceScope.maxSearchFileBytes)",
            "--max-columns", "\(maxLineSnippetChars)",
            "--max-columns-preview",
            "--max-count", "\(options.filesOnly ? 1 : (options.maxResults + 1))",
        ]
        // Outside a git repo, keep --no-require-git so .gitignore still works; inside a git repo,
        // use rg's native git-aware rules so parent .gitignore stops at repo boundaries.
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

        let targetLimit = options.maxResults + 1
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
                        if options.filesOnly && !seenFiles.insert(safeRel).inserted { continue }
                        hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
                        if hits.count >= targetLimit {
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
                if !options.filesOnly || seenFiles.insert(safeRel).inserted {
                    hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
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

    // MARK: - Tier 2: Git Grep Engine (Fast C-Indexed Search When rg Is Not Installed)

    private static func searchWithGitGrep(
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options
    ) -> Response? {
        guard let gitPath = WorkspaceGit.findGitBinary() else { return nil }
        let targetRel = workspace.relativePath(for: startURL)

        // Note: `git grep --untracked` searches both tracked and unignored untracked files
        // using Git's compiled C index and multi-threaded worker pool while skipping binaries (-I).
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
        if options.filesOnly {
            args.append("-l")
        }
        args.append("-e")
        args.append(options.query)
        args.append("--")
        args.append(targetRel == "." ? "." : targetRel)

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

        let trimmedGlob = options.glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
        let targetLimit = options.maxResults + 1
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
            if options.filesOnly {
                while let nulIdx = buffer.firstIndex(of: 0x00) {
                    let itemData = buffer.prefix(upTo: nulIdx)
                    buffer.removeSubrange(...nulIdx)
                    guard let rawPath = String(data: itemData, encoding: .utf8), !rawPath.isEmpty else { continue }
                    let rel = rawPath.replacingOccurrences(of: "\\", with: "/")
                    if let activeGlob, !matchesGlob(rel, pattern: activeGlob) { continue }
                    if let safeRel = validateCachedPath(rel, workspace: workspace, cache: &validatedPaths),
                       seenFiles.insert(safeRel).inserted {
                        hits.append(RawMatchHit(relPath: safeRel, line: 1, text: ""))
                        if hits.count >= targetLimit {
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
                            hits.append(RawMatchHit(relPath: safeRel, line: hit.line, text: hit.text))
                            if hits.count >= targetLimit {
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
        // git grep returns 0 (matches), 1 (no matches), 2/128 (error, e.g. regex syntax not supported by ERE).
        if !terminatedEarly && code != 0 && code != 1 {
            return nil
        }

        return materializeHits(hits, workspace: workspace, options: options, engine: "git-grep", alreadyTruncated: terminatedEarly)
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
        var ordered = rawHits
        ordered.sort { a, b in
            if a.relPath != b.relPath { return a.relPath < b.relPath }
            return a.line < b.line
        }

        let limited = ordered.prefix(options.maxResults + 1)
        var fileLinesCache: [String: [String]] = [:]
        var matches: [WorkspaceScope.SearchMatch] = []
        matches.reserveCapacity(min(limited.count, options.maxResults))

        for hit in limited {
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
                context: ctxBlock
            ))
        }

        return enforceResponseCap(matches, maxResults: options.maxResults, engine: engine, alreadyTruncated: alreadyTruncated)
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

    // MARK: - Tier 3: Parallel Native Swift Engine

    private static func searchNative(
        workspace: WorkspaceScope,
        startURL: URL,
        options: Options,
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

        let targetLimit = options.maxResults + 1

        if candidates.count < 16 {
            var collected: [WorkspaceScope.SearchMatch] = []
            for item in candidates {
                if collected.count >= targetLimit { break }
                let remaining = targetLimit - collected.count
                let found = scanSingleFile(
                    url: item.url,
                    relativePath: item.relPath,
                    query: options.query,
                    regex: compiledRegex,
                    caseSensitive: options.caseSensitive,
                    filesOnly: options.filesOnly,
                    contextLines: options.contextLines,
                    limit: remaining
                )
                collected.append(contentsOf: found)
            }
            return enforceResponseCap(collected, maxResults: options.maxResults, engine: "native", alreadyTruncated: false)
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

        let collector = SharedCollector(workerCount: workerCount, limit: targetLimit)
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
                    regex: compiledRegex,
                    caseSensitive: options.caseSensitive,
                    filesOnly: options.filesOnly,
                    contextLines: options.contextLines,
                    limit: targetLimit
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
        merged.sort { a, b in
            if a.path != b.path { return a.path < b.path }
            return a.line < b.line
        }
        return enforceResponseCap(merged, maxResults: options.maxResults, engine: "native", alreadyTruncated: false)
    }

    private struct SearchCandidate: Sendable {
        let url: URL
        let relPath: String
    }

    private static func collectSearchCandidates(
        in workspace: WorkspaceScope,
        startURL: URL,
        glob: String?
    ) -> [SearchCandidate] {
        let trimmedGlob = glob?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeGlob = (trimmedGlob?.isEmpty == false) ? trimmedGlob : nil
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
                if binaryExtensions.contains(ext) { continue }
                if let size = vals?.fileSize, size > WorkspaceScope.maxSearchFileBytes { continue }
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
        regex: NSRegularExpression?,
        caseSensitive: Bool,
        filesOnly: Bool,
        contextLines: Int,
        limit: Int
    ) -> [WorkspaceScope.SearchMatch] {
        guard limit > 0 else { return [] }
        guard let data = try? WorkspaceScope.readBounded(
            from: url,
            maxBytes: WorkspaceScope.maxSearchFileBytes,
            limitLabel: "2 MB search"
        ), !data.isEmpty else {
            return []
        }

        // Fast binary check: NUL byte in the first 512 bytes indicates a binary file.
        if data.prefix(512).contains(0) {
            return []
        }

        guard let text = String(data: data, encoding: .utf8) else { return [] }

        // Whole-file pre-filter: skip splitting lines on non-matching files.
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

        if filesOnly {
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
                context: ctxBlock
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
