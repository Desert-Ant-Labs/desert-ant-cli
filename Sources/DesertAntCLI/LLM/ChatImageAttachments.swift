import Foundation
import LLM

/// Detects existing local image file paths mentioned inside a user's chat message
/// (matching how macOS Terminal, Ghostty, iTerm2, Swarm, and Claude Code drag/attach photos)
/// and decodes images into `LLMImage` RGB8 buffers for native vision models.
enum ChatImageAttachments {
    static let maxDecodeBytes = 16 * 1024 * 1024

    static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic",
    ]

    struct DetectedImage: Equatable, Sendable {
        let path: String
        let displayPath: String
        let mimeType: String
        let byteCount: Int

        var transcriptAttachment: ChatTranscript.Attachment {
            ChatTranscript.Attachment(
                path: path,
                displayPath: displayPath,
                kind: "image",
                mimeType: mimeType,
                byteCount: byteCount,
                truncated: false
            )
        }

        /// Encodes the image file as a `data:<mime>;base64,...` URI for OpenAI multimodal
        /// `image_url` payloads (capped at `maxBytes`, default 16MB).
        func dataURL(maxBytes: Int = ChatImageAttachments.maxDecodeBytes) -> String? {
            guard byteCount > 0, byteCount <= maxBytes else { return nil }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
                return nil
            }
            return "data:\(mimeType);base64,\(data.base64EncodedString())"
        }

        /// Decodes this local image into an upright RGB8 `LLMImage` ready for `LLMMessage.user(_:images:)`.
        func loadLLMImage(maxBytes: Int = ChatImageAttachments.maxDecodeBytes) -> LLMImage? {
            ChatImageAttachments.decodeLLMImage(fromFilePath: path, maxBytes: maxBytes)
        }
    }

    // MARK: - Cross-Platform LLMImage Decoding

    static func decodeLLMImage(fromFilePath path: String, maxBytes: Int = maxDecodeBytes) -> LLMImage? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else { return nil }
        let attrs = try? fm.attributesOfItem(atPath: path)
        if let size = (attrs?[.size] as? NSNumber)?.intValue, size <= 0 || size > maxBytes {
            return nil
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty, data.count <= maxBytes else {
            return nil
        }
        let ext = (path as NSString).pathExtension.lowercased()
        return decodeLLMImage(fromEncodedData: data, extensionHint: ext.isEmpty ? "png" : ext)
    }

    /// Decodes an OpenAI `image_url` value into an `LLMImage`.
    /// Accepts ONLY base64 `data:image/...` URIs and same-origin `/uploads/img-...` paths
    /// (never fetches remote HTTP/HTTPS URLs to prevent SSRF).
    static func decodeLLMImage(fromOpenAIURL rawURL: String, maxBytes: Int = maxDecodeBytes) -> LLMImage? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("data:image/") {
            return decodeLLMImage(fromDataURL: trimmed, maxBytes: maxBytes)
        }
        if trimmed.hasPrefix("/uploads/img-") {
            let filename = String(trimmed.dropFirst("/uploads/".count))
            guard let asset = ServeUI.loadUpload(named: filename),
                  !asset.data.isEmpty, asset.data.count <= maxBytes else {
                return nil
            }
            let ext = (filename as NSString).pathExtension.lowercased()
            return decodeLLMImage(fromEncodedData: asset.data, extensionHint: ext.isEmpty ? "png" : ext)
        }
        return nil
    }

    static func decodeLLMImage(fromDataURL dataURL: String, maxBytes: Int = maxDecodeBytes) -> LLMImage? {
        let trimmed = dataURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comma = trimmed.firstIndex(of: ",") else { return nil }
        let header = String(trimmed[..<comma]).lowercased()
        guard header.hasPrefix("data:image/"), header.contains(";base64") else { return nil }
        let mimeRaw = String(header.dropFirst("data:".count))
            .split(separator: ";", maxSplits: 1)
            .first
            .map(String.init) ?? "image/png"
        let b64 = String(trimmed[trimmed.index(after: comma)...])
        return decodeLLMImage(fromBase64: b64, mediaType: mimeRaw, maxBytes: maxBytes)
    }

    static func decodeLLMImage(fromBase64 base64: String, mediaType: String, maxBytes: Int = maxDecodeBytes) -> LLMImage? {
        let allowedMimes: [String: String] = [
            "image/png": "png",
            "image/jpeg": "jpg",
            "image/jpg": "jpg",
            "image/webp": "webp",
            "image/gif": "gif",
            "image/heic": "heic",
        ]
        guard let ext = allowedMimes[mediaType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] else {
            return nil
        }
        // Reject obviously oversized base64 before decoding (~4/3 expansion).
        guard base64.utf8.count <= (maxBytes / 3) * 4 + 1024 else { return nil }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              !data.isEmpty, data.count <= maxBytes else {
            return nil
        }
        return decodeLLMImage(fromEncodedData: data, extensionHint: ext)
    }

    static func decodeLLMImage(fromEncodedData data: Data, extensionHint: String = "png") -> LLMImage? {
        guard !data.isEmpty, data.count <= maxDecodeBytes else { return nil }
        #if canImport(ImageIO) && canImport(CoreGraphics)
        return try? LLMImage(encodedData: data)
        #else
        let safeExt = supportedExtensions.contains(extensionHint.lowercased()) ? extensionHint.lowercased() : "png"
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-vis-\(UUID().uuidString).\(safeExt)")
        do {
            try IntegrationFileIO.writePrivateAtomic(data, to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let pixels = try Pictures.pixels(tmp.path)
            if pixels.channels == 4 {
                return try LLMImage(width: pixels.width, height: pixels.height, rgba: Data(pixels.bytes))
            }
            return try LLMImage(width: pixels.width, height: pixels.height, rgb: Data(pixels.bytes))
        } catch {
            return nil
        }
        #endif
    }

    static func mimeType(forExtension ext: String) -> String? {
        switch ext.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        default: return nil
        }
    }

    static func isSupportedImagePath(_ rawPath: String) -> Bool {
        let ext = (rawPath as NSString).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// Scans `text` for paths pointing to existing local image files (`.png`, `.jpg`, `.jpeg`,
    /// `.gif`, `.webp`, `.heic`). Missing files and directories are left untouched as plain text.
    /// The caller keeps `text` intact while attaching the returned images.
    static func extract(from text: String, baseDirectory: String? = nil) -> [DetectedImage] {
        guard !text.isEmpty else { return [] }
        let candidates = scanCandidates(in: text)
        guard !candidates.isEmpty else { return [] }

        let fm = FileManager.default
        let baseDir = baseDirectory ?? fm.currentDirectoryPath
        var seenCanonical: Set<String> = []
        var found: [DetectedImage] = []

        for raw in candidates {
            guard let resolved = resolveExistingImage(raw, baseDirectory: baseDir, fm: fm) else {
                continue
            }
            guard seenCanonical.insert(resolved.path).inserted else { continue }
            found.append(resolved)
        }
        return found
    }

    /// Returns true when the user's message consists solely of dragged/pasted image paths
    /// (with optional quotes or whitespace), so callers can supply a clean `"Describe this image."`
    /// prompt instead of sending a raw filesystem path to the vision model.
    static func isImagePathOnlyMessage(_ text: String, images: [DetectedImage]) -> Bool {
        guard !images.isEmpty else { return false }
        var remainder = text
        for img in images {
            for candidate in [img.displayPath, img.path, URL(fileURLWithPath: img.path).absoluteString] {
                let escaped = candidate.replacingOccurrences(of: " ", with: "\\ ")
                remainder = remainder.replacingOccurrences(of: "\"\(candidate)\"", with: " ")
                remainder = remainder.replacingOccurrences(of: "'\(candidate)'", with: " ")
                remainder = remainder.replacingOccurrences(of: escaped, with: " ")
                remainder = remainder.replacingOccurrences(of: candidate, with: " ")
            }
        }
        let cleaned = remainder
            .replacingOccurrences(of: "\\", with: "")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'")))
        return cleaned.isEmpty
    }

    /// Unescapes POSIX shell backslash escapes inserted by macOS Terminal, Ghostty, and iTerm2
    /// when a file is dragged into the prompt (spaces, parentheses, brackets, quotes, `#`, `&`, etc.),
    /// and converts `file://` URLs into local filesystem paths.
    static func normalizeDraggedPath(_ raw: String) -> String {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.lowercased().hasPrefix("file://"),
           let url = URL(string: cleaned),
           url.isFileURL {
            return url.path
        }
        // On Windows paths, backslashes are directory separators unless followed by whitespace.
        if isWindowsDrivePath(cleaned) {
            return cleaned.replacingOccurrences(of: "\\ ", with: " ")
        }
        var out = ""
        out.reserveCapacity(cleaned.count)
        let chars = Array(cleaned)
        var i = 0
        while i < chars.count {
            if chars[i] == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                // Shell-escaped characters common in Finder/terminal drag-and-drop paths.
                if " ()[]{}'\"&;#~$!,`\\*?".contains(next) {
                    out.append(next)
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    /// Resolves one explicit image path (e.g. from `/file <image>`, `-f <image>`, or drag-and-drop).
    static func resolveExistingImage(
        _ raw: String,
        baseDirectory: String? = nil,
        fm: FileManager = .default
    ) -> DetectedImage? {
        let unescaped = normalizeDraggedPath(raw)
        guard !unescaped.isEmpty else { return nil }
        let ext = (unescaped as NSString).pathExtension.lowercased()
        guard let mime = mimeType(forExtension: ext) else { return nil }

        let expanded = WorkspaceConfig.expandPath(unescaped)
        let candidateURL: URL
        if expanded.hasPrefix("/") || isWindowsDrivePath(expanded) {
            candidateURL = URL(fileURLWithPath: expanded).standardizedFileURL
        } else {
            let base = URL(fileURLWithPath: baseDirectory ?? fm.currentDirectoryPath, isDirectory: true)
            candidateURL = base.appendingPathComponent(expanded).standardizedFileURL
        }

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidateURL.path, isDirectory: &isDir), !isDir.boolValue else {
            return nil
        }
        let canonical = candidateURL.resolvingSymlinksInPath().standardizedFileURL.path
        let size = (try? (fm.attributesOfItem(atPath: canonical)[.size] as? NSNumber)?.intValue) ?? 0
        return DetectedImage(
            path: canonical,
            displayPath: unescaped,
            mimeType: mime,
            byteCount: size
        )
    }

    // MARK: - Candidate Scanner

    private static func scanCandidates(in text: String) -> [String] {
        var results: [String] = []
        let chars = Array(text)
        let count = chars.count
        var i = 0

        while i < count {
            let ch = chars[i]
            // 1. Quoted path: "..." or '...'
            if ch == "\"" || ch == "'" {
                let quote = ch
                var j = i + 1
                while j < count && chars[j] != quote && chars[j] != "\n" && chars[j] != "\r" {
                    j += 1
                }
                if j < count && chars[j] == quote {
                    let inside = String(chars[(i + 1)..<j]).trimmingCharacters(in: .whitespaces)
                    if isSupportedImagePath(inside) {
                        results.append(inside)
                    }
                    i = j + 1
                    continue
                }
            }

            // Skip whitespace
            if ch.isWhitespace {
                i += 1
                continue
            }

            // 2. Unquoted token (honoring all POSIX shell backslash escapes from terminal drag-and-drop,
            // such as `/Users/me/Desktop/Screenshot\ 2026-12-23\ \(2\).png`)
            var j = i
            var token = ""
            while j < count {
                let c = chars[j]
                if c == "\\" && j + 1 < count && " ()[]{}'\"&;#~$!,`\\*?".contains(chars[j + 1]) {
                    token.append(c)
                    token.append(chars[j + 1])
                    j += 2
                    continue
                }
                if c.isWhitespace { break }
                token.append(c)
                j += 1
            }

            let trimmed = stripSurroundingPunctuation(token)
            let candidate = normalizeDraggedPath(trimmed)
            if !candidate.isEmpty, !looksLikeWebURL(trimmed), isSupportedImagePath(candidate) {
                results.append(candidate)
            }
            i = max(i + 1, j)
        }
        return results
    }

    private static func stripSurroundingPunctuation(_ raw: String) -> String {
        let leadingSet = CharacterSet(charactersIn: "([<{\"'`")
        let trailingSet = CharacterSet(charactersIn: ")]}>\"'`,.;:!?")
        var s = raw
        while let first = s.unicodeScalars.first, leadingSet.contains(first) {
            s.removeFirst()
        }
        while let last = s.unicodeScalars.last, trailingSet.contains(last) {
            s.removeLast()
        }
        return s
    }

    private static func looksLikeWebURL(_ s: String) -> Bool {
        let lower = s.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://")
    }

    private static func isWindowsDrivePath(_ s: String) -> Bool {
        guard s.count >= 2, let first = s.first, first.isLetter else { return false }
        return s[s.index(after: s.startIndex)] == ":"
    }
}
