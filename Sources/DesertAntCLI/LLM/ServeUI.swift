import Foundation

enum ServeUI {
    struct Asset {
        let data: Data
        let contentType: String
        let cacheControl: String
        let etag: String
    }

    struct UploadInfo: Encodable {
        let id: String
        let filename: String
        let displayName: String
        let url: String
        let path: String
        let mime: String
        let kind: String
        let bytes: Int
        let textContent: String?
        let truncated: Bool
    }

    private struct BootConfig: Encodable {
        let model: String
        let displayName: String
        let edition: String
        let hardware: String
        let isDiffusion: Bool
        let supportsVision: Bool
        let workspace: String?
        let workspaceWritable: Bool
        let workspacePath: String?
        let defaultWorkspacePath: String
        let titleSpecialistReady: Bool
        let versions: String
    }

    static let maxUploadBytes = 50 * 1024 * 1024
    static let maxTextUploadBytes = 512 * 1024

    static func html(
        activeModelID: String,
        displayName: String,
        edition: String,
        hardware: String,
        isDiffusion: Bool = false,
        supportsVision: Bool = false,
        workspace: String? = nil,
        workspaceWritable: Bool = false,
        workspacePath: String? = nil,
        titleSpecialistReady: Bool = false
    ) -> String {
        let safeDisplay = escapeHTML(displayName)
        let safeEdition = escapeHTML(edition)
        let safeHW = escapeHTML(hardware)

        let boot = BootConfig(
            model: activeModelID,
            displayName: displayName,
            edition: edition,
            hardware: hardware,
            isDiffusion: isDiffusion,
            supportsVision: supportsVision,
            workspace: workspace,
            workspaceWritable: workspaceWritable,
            workspacePath: workspacePath,
            defaultWorkspacePath: WorkspaceConfig.defaultDisplayPath,
            titleSpecialistReady: titleSpecialistReady,
            versions: "Desert Ant CLI \(Version.cli) · SDK \(Version.core)"
        )
        let bootJSON = escapeScriptJSON(encodeJSON(boot))

        let template = Embedded.webTextAssets["index.html"] ?? "<!doctype html><html><body>Web UI assets missing.</body></html>"
        return template
            .replacingOccurrences(of: "__TITLE__", with: safeDisplay)
            .replacingOccurrences(of: "__DISPLAY_NAME__", with: safeDisplay)
            .replacingOccurrences(of: "__EDITION__", with: safeEdition)
            .replacingOccurrences(of: "__HARDWARE__", with: safeHW)
            .replacingOccurrences(of: "__BOOT_JSON__", with: bootJSON)
    }

    /// Resolves `@import url("/assets/...");` inside `chat.css` into a single cached stylesheet
    /// payload so browsers fetch all modular CSS files in 1 HTTP request with zero waterfall.
    private static let bundledChatCSSData: Data? = {
        guard let manifest = Embedded.webTextAssets["chat.css"] else { return nil }
        var parts: [String] = []
        for rawLine in manifest.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("@import url(\"/assets/"), trimmed.hasSuffix("\");") {
                let start = trimmed.index(trimmed.startIndex, offsetBy: "@import url(\"/assets/".count)
                let end = trimmed.index(trimmed.endIndex, offsetBy: -"\");".count)
                let rel = String(trimmed[start..<end])
                if let sub = Embedded.webTextAssets[rel] {
                    parts.append("/* @inlined /assets/\(rel) */\n\(sub)")
                    continue
                }
            }
            parts.append(line)
        }
        return Data(parts.joined(separator: "\n").utf8)
    }()

    /// Fast deterministic FNV-1a 64-bit weak ETag for instant `304 Not Modified` revalidation.
    private static func computeETag(_ data: Data) -> String {
        var h: UInt64 = 14695981039346656037
        for byte in data {
            h ^= UInt64(byte)
            h = h &* 1099511628211
        }
        return "\"\(String(h, radix: 16))-\(data.count)\""
    }

    static func asset(at relativePath: String) -> Asset? {
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty, !clean.contains(".."), !clean.contains("\\") else {
            return nil
        }

        if clean == "chat.css", let bundled = bundledChatCSSData {
            return Asset(
                data: bundled,
                contentType: mimeType(for: clean),
                cacheControl: "no-cache",
                etag: computeETag(bundled)
            )
        }

        if let text = Embedded.webTextAssets[clean] {
            let data = Data(text.utf8)
            return Asset(
                data: data,
                contentType: mimeType(for: clean),
                cacheControl: "no-cache",
                etag: computeETag(data)
            )
        }
        if let b64 = Embedded.webBinaryAssets[clean], let data = Data(base64Encoded: b64) {
            return Asset(
                data: data,
                contentType: mimeType(for: clean),
                cacheControl: "public, max-age=86400, immutable",
                etag: computeETag(data)
            )
        }
        return nil
    }

    /// The icon a browser asks for at the site root: `/favicon.ico`, and `/apple-touch-icon.png`
    /// with any `-precomposed` and `-NNxNN` variant Safari tries, all mapped to the one 180x180 PNG.
    static func rootIcon(at path: String) -> Asset? {
        if path == "/favicon.ico" { return asset(at: "icons/favicon.ico") }
        let touchIcon = #"^/apple-touch-icon(-precomposed)?(-[0-9]{1,4}x[0-9]{1,4})?(-precomposed)?\.png$"#
        guard path.range(of: touchIcon, options: .regularExpression) != nil else { return nil }
        return asset(at: "icons/apple-touch-icon.png")
    }

    static func saveUpload(data: Data, contentType: String, originalName: String?) throws -> UploadInfo {
        guard !data.isEmpty else {
            throw NSError(domain: "ServeUI", code: 400, userInfo: [
                NSLocalizedDescriptionKey: "Upload body cannot be empty."
            ])
        }
        guard data.count <= maxUploadBytes else {
            throw NSError(domain: "ServeUI", code: 413, userInfo: [
                NSLocalizedDescriptionKey: "Upload exceeds the 50MB limit."
            ])
        }
        let ext = safeExtension(contentType: contentType, originalName: originalName, data: data)
        let kind = WorkspaceScope.classifyKind(ext: ext)
        if kind == "text" && data.count > maxTextUploadBytes {
            throw NSError(domain: "ServeUI", code: 413, userInfo: [
                NSLocalizedDescriptionKey: "Text and code uploads are limited to 512KB."
            ])
        }

        let dir = uploadsDirectory()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        pruneUploadsIfNeeded(in: dir, incomingBytes: data.count)

        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        let prefix = kind == "image" ? "img" : "file"
        let filename = "\(prefix)-\(id).\(ext)"
        let fileURL = dir.appendingPathComponent(filename)
        try data.write(to: fileURL, options: .atomic)

        var textContent: String? = nil
        var truncated = false
        if kind == "text" {
            truncated = data.count > LLMFileAttachments.maxBytesPerFile
            let slice = truncated ? WorkspaceScope.trimIncompleteUTF8Tail(data.prefix(LLMFileAttachments.maxBytesPerFile)) : data
            textContent = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1)
        }
        let cleanDisplay = originalName.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap { $0.isEmpty ? nil : $0 } ?? filename

        return UploadInfo(
            id: String(id),
            filename: filename,
            displayName: cleanDisplay,
            url: "/uploads/\(filename)",
            path: fileURL.path,
            mime: mimeType(for: filename),
            kind: kind,
            bytes: data.count,
            textContent: textContent,
            truncated: truncated
        )
    }

    static func loadUpload(named filename: String) -> Asset? {
        let clean = filename.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty,
              !clean.contains("/"),
              !clean.contains(".."),
              !clean.contains("\\"),
              (clean.hasPrefix("img-") || clean.hasPrefix("file-")) else {
            return nil
        }
        let fileURL = uploadsDirectory().appendingPathComponent(clean)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        var contentType = mimeType(for: clean)
        if contentType.hasPrefix("text/html") || contentType.hasPrefix("text/javascript") || contentType.hasPrefix("image/svg") {
            // An uploaded page or script must never render or run on the server's origin.
            contentType = "text/plain; charset=utf-8"
        }
        return Asset(
            data: data,
            contentType: contentType,
            cacheControl: "private, max-age=3600",
            etag: computeETag(data)
        )
    }

    private static let maxTotalUploadBytes = 256 * 1024 * 1024
    private static let maxUploadFiles = 200

    /// Evicts oldest files in `dir` when total size or count would exceed the local upload quota.
    private static func pruneUploadsIfNeeded(in dir: URL, incomingBytes: Int) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return
        }
        var items: [(url: URL, bytes: Int, mtime: Date)] = []
        var totalBytes = 0
        for url in urls {
            guard let vals = try? url.resourceValues(forKeys: Set(keys)),
                  vals.isRegularFile == true else { continue }
            let size = max(0, vals.fileSize ?? 0)
            let mtime = vals.contentModificationDate ?? .distantPast
            items.append((url, size, mtime))
            totalBytes += size
        }
        guard totalBytes + incomingBytes > maxTotalUploadBytes || items.count >= maxUploadFiles else {
            return
        }
        items.sort { $0.mtime < $1.mtime }
        var remainingCount = items.count
        for item in items {
            if totalBytes + incomingBytes <= maxTotalUploadBytes && remainingCount < maxUploadFiles {
                break
            }
            try? fm.removeItem(at: item.url)
            totalBytes = max(0, totalBytes - item.bytes)
            remainingCount -= 1
        }
    }

    static func uploadsDirectory() -> URL {
        #if canImport(Darwin)
        // The temporary directory is per user on Apple platforms.
        return FileManager.default.temporaryDirectory.appendingPathComponent("da-serve-uploads", isDirectory: true)
        #else
        // /tmp is shared by every user on Linux, where another account could create
        // da-serve-uploads first, so uploads live in this user's cache instead.
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: userHomeDirectory()).appendingPathComponent(".cache")
        return caches.appendingPathComponent("desertant/serve-uploads", isDirectory: true)
        #endif
    }

    private static let allowedUploadExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "avif", "bmp", "tiff",
        "wav", "mp3", "m4a", "flac", "ogg", "aac", "aiff", "opus",
        "mp4", "mov", "mkv", "webm", "m4v", "avi",
        "pdf",
        "txt", "md", "markdown", "mdx", "rst", "org", "adoc", "tex",
        "swift", "py", "ts", "tsx", "js", "jsx", "mjs", "cjs",
        "json", "jsonl", "ndjson", "yaml", "yml", "toml", "ini", "cfg", "conf",
        "csv", "tsv", "html", "css", "scss", "less", "svg", "sql",
        "sh", "zsh", "bash", "fish", "ps1", "bat",
        "rs", "go", "kt", "kts", "java", "scala", "dart", "rb", "php", "lua", "zig", "ex", "exs",
        "c", "h", "cpp", "cc", "cxx", "hpp", "hh", "m", "mm", "cs", "r", "jl",
        "graphql", "proto", "prisma", "vue", "svelte", "astro",
        "xml", "log", "diff", "patch", "lock", "cmake", "gradle",
    ]

    private static let extensionlessTextNames: Set<String> = [
        "makefile", "dockerfile", "containerfile", "gemfile", "podfile", "procfile",
        "rakefile", "brewfile", "vagrantfile", "justfile", "license", "readme", "notice", "changelog",
    ]

    private static func looksLikeUTF8Text(_ data: Data) -> Bool {
        guard !data.isEmpty, data.count <= maxTextUploadBytes else { return false }
        let sample = data.prefix(4096)
        if sample.contains(0) { return false }
        return String(data: data, encoding: .utf8) != nil
    }

    private static func safeExtension(contentType: String, originalName: String?, data: Data = Data()) -> String {
        if let name = originalName {
            let url = URL(fileURLWithPath: name)
            let ext = url.pathExtension.lowercased()
            if allowedUploadExtensions.contains(ext) {
                return ext == "jpeg" ? "jpg" : ext
            }
            if ext.isEmpty && extensionlessTextNames.contains(url.lastPathComponent.lowercased()) {
                return "txt"
            }
        }
        let lowerType = contentType.lowercased()
        if lowerType.contains("png") { return "png" }
        if lowerType.contains("jpeg") || lowerType.contains("jpg") { return "jpg" }
        if lowerType.contains("webp") { return "webp" }
        if lowerType.contains("gif") { return "gif" }
        if lowerType.contains("heic") { return "heic" }
        if lowerType.contains("heif") { return "heif" }
        if lowerType.contains("wav") { return "wav" }
        if lowerType.contains("mpeg") || lowerType.contains("mp3") { return "mp3" }
        if lowerType.contains("video/mp4") { return "mp4" }
        if lowerType.contains("mp4") || lowerType.contains("m4a") { return "m4a" }
        if lowerType.contains("pdf") { return "pdf" }
        if lowerType.contains("json") { return "json" }
        if lowerType.contains("markdown") { return "md" }
        if lowerType.contains("text/") { return "txt" }
        if looksLikeUTF8Text(data) { return "txt" }
        return "bin"
    }

    private static func mimeType(for path: String) -> String {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        switch ext {
        case "html": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs", "cjs": return "text/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "woff2": return "font/woff2"
        case "png": return "image/png"
        case "ico": return "image/x-icon"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic": return "image/heic"
        case "heif": return "image/heif"
        case "avif": return "image/avif"
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "mp4": return "video/mp4"
        case "pdf": return "application/pdf"
        default:
            if WorkspaceScope.classifyKind(ext: ext) == "text" {
                return "text/plain; charset=utf-8"
            }
            return "application/octet-stream"
        }
    }

    private static func encodeJSON<T: Encodable>(_ value: T) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(value),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func escapeScriptJSON(_ json: String) -> String {
        json.replacingOccurrences(of: "<", with: "\\u003c")
            .replacingOccurrences(of: "\u{2028}", with: "\\u2028")
            .replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    private static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
