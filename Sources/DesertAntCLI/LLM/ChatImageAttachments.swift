import Foundation

/// Detects existing local image file paths mentioned inside a user's chat message
/// (matching how Swarm and Claude Code attach photos by path) without removing the path
/// from the message text.
enum ChatImageAttachments {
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
        /// `image_url` payloads (capped at `maxBytes`, default 16 MB).
        func dataURL(maxBytes: Int = 16 * 1024 * 1024) -> String? {
            guard byteCount > 0, byteCount <= maxBytes else { return nil }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.isEmpty else {
                return nil
            }
            return "data:\(mimeType);base64,\(data.base64EncodedString())"
        }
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

    /// Resolves one explicit image path (e.g. from `/file <image>` or `-f <image>`).
    static func resolveExistingImage(
        _ raw: String,
        baseDirectory: String? = nil,
        fm: FileManager = .default
    ) -> DetectedImage? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let unescaped = cleaned.replacingOccurrences(of: "\\ ", with: " ")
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

            // 2. Unquoted token (honoring backslash-escaped spaces such as `/tmp/my\ photo.png`)
            var j = i
            var token = ""
            while j < count {
                let c = chars[j]
                if c == "\\" && j + 1 < count && chars[j + 1] == " " {
                    token.append("\\ ")
                    j += 2
                    continue
                }
                if c.isWhitespace { break }
                token.append(c)
                j += 1
            }

            let trimmed = stripSurroundingPunctuation(token)
            if !trimmed.isEmpty, !looksLikeWebURL(trimmed), isSupportedImagePath(trimmed) {
                results.append(trimmed)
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
