import Foundation

/// Extracts a compact structural outline (headings for Markdown, declarations for code)
/// with exact 1-based line numbers so small-context models can navigate large files
/// before reading targeted line slices.
enum WorkspaceOutline {
    struct Entry: Encodable, Equatable, Sendable {
        let line: Int
        let endLine: Int?
        let kind: String
        let title: String
        let wordCount: Int?

        init(line: Int, endLine: Int?, kind: String, title: String, wordCount: Int? = nil) {
            self.line = line
            self.endLine = endLine
            self.kind = kind
            self.title = title
            self.wordCount = wordCount
        }
    }

    struct DocumentStats: Encodable, Equatable, Sendable {
        let lines: Int
        let words: Int
        let readingMinutes: Int
    }

    private static let alphanumerics = CharacterSet.alphanumerics

    static func countWords(_ text: String) -> Int {
        var count = 0
        var inWord = false
        for scalar in text.unicodeScalars {
            if alphanumerics.contains(scalar) {
                if !inWord {
                    count += 1
                    inWord = true
                }
            } else if scalar != "'" && scalar != "-" {
                inWord = false
            }
        }
        return count
    }

    static func documentStats(for text: String) -> DocumentStats {
        let lines = WorkspaceDiff.splitLines(text).count
        let words = countWords(text)
        let minutes = words == 0 ? 0 : max(1, Int((Double(words) / 220.0).rounded()))
        return DocumentStats(lines: lines, words: words, readingMinutes: minutes)
    }

    static let defaultMaxEntries = 120

    static func extract(
        from text: String,
        pathExtension rawExt: String,
        maxEntries: Int = defaultMaxEntries
    ) -> [Entry] {
        let lines = WorkspaceDiff.splitLines(text)
        guard !lines.isEmpty else { return [] }
        let ext = rawExt.lowercased()
        if ext == "md" || ext == "markdown" || ext == "mdx" {
            return extractMarkdown(lines: lines, maxEntries: maxEntries)
        }
        if ext == "toml" || ext == "ini" || ext == "cfg" {
            return extractSections(lines: lines, maxEntries: maxEntries)
        }
        if ext == "json" {
            return extractJSONTopLevel(lines: lines, maxEntries: maxEntries)
        }
        return extractCode(lines: lines, ext: ext, maxEntries: maxEntries)
    }

    static func format(_ entries: [Entry], totalLines: Int) -> String {
        guard !entries.isEmpty else {
            return "(no outline entries detected; \(totalLines) total lines)"
        }
        return entries.map { entry in
            let range = entry.endLine.map { "L\(entry.line)-L\($0)" } ?? "L\(entry.line)"
            let wc = entry.wordCount.map { " (\($0) words)" } ?? ""
            return "\(range)  [\(entry.kind)] \(entry.title)\(wc)"
        }.joined(separator: "\n")
    }

    // MARK: - Markdown Headings

    private static func extractMarkdown(lines: [String], maxEntries: Int) -> [Entry] {
        var raw: [(line: Int, level: Int, title: String)] = []
        var inFence = false
        var fenceChar: Character = "`"

        for (idx, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let ch = trimmed.first!
                if !inFence {
                    inFence = true
                    fenceChar = ch
                } else if ch == fenceChar {
                    inFence = false
                }
                continue
            }
            guard !inFence, trimmed.hasPrefix("#") else { continue }
            var level = 0
            for c in trimmed {
                if c == "#" { level += 1 } else { break }
            }
            guard level >= 1, level <= 6 else { continue }
            let rest = trimmed.dropFirst(level)
            guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { continue }
            let heading = rest.trimmingCharacters(in: .whitespaces)
            guard !heading.isEmpty else { continue }
            raw.append((line: idx + 1, level: level, title: clip(heading, maxChars: 96)))
            if raw.count >= maxEntries { break }
        }

        // Precompute prefix sums of per-line word counts so nested headings sum in O(1).
        var prefixWords = [Int](repeating: 0, count: lines.count + 1)
        for i in 0..<lines.count {
            prefixWords[i + 1] = prefixWords[i] + countWords(lines[i])
        }

        // Compute section endLine up to the next heading of same or higher level.
        var entries: [Entry] = []
        entries.reserveCapacity(raw.count)
        for i in 0..<raw.count {
            let cur = raw[i]
            var endLine = lines.count
            for j in (i + 1)..<raw.count {
                if raw[j].level <= cur.level {
                    endLine = raw[j].line - 1
                    break
                }
            }
            let prefix = String(repeating: "#", count: cur.level)
            let clampedEnd = max(cur.line, min(lines.count, endLine))
            let sectionWords = prefixWords[clampedEnd] - prefixWords[cur.line - 1]
            entries.append(Entry(
                line: cur.line,
                endLine: clampedEnd,
                kind: "h\(cur.level)",
                title: "\(prefix) \(cur.title)",
                wordCount: sectionWords
            ))
        }
        return entries
    }

    // MARK: - Code Declarations

    private static func extractCode(lines: [String], ext: String, maxEntries: Int) -> [Entry] {
        var entries: [Entry] = []
        var inBlockComment = false

        for (idx, rawLine) in lines.enumerated() {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if inBlockComment {
                if trimmed.contains("*/") { inBlockComment = false }
                continue
            }
            if trimmed.hasPrefix("/*") {
                if !trimmed.contains("*/") { inBlockComment = true }
                continue
            }
            if trimmed.hasPrefix("// MARK:") {
                let title = trimmed.dropFirst("// MARK:".count).trimmingCharacters(in: .whitespaces)
                if !title.isEmpty {
                    entries.append(Entry(line: idx + 1, endLine: nil, kind: "mark", title: clip(title, maxChars: 96)))
                }
                continue
            }
            if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("--") || trimmed.hasPrefix("*") {
                continue
            }

            if let match = matchCodeDeclaration(trimmed, rawLine: rawLine, ext: ext) {
                entries.append(Entry(line: idx + 1, endLine: nil, kind: match.kind, title: clip(match.title, maxChars: 96)))
                if entries.count >= maxEntries { break }
            }
        }
        return entries
    }

    /// Fast single-line check used by `WorkspaceSearch` for symbol-only search and definition-first ranking.
    static func matchDeclarationLine(_ rawLine: String, pathExtension rawExt: String) -> (kind: String, title: String)? {
        let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let ext = rawExt.lowercased()
        if ext == "md" || ext == "markdown" {
            guard trimmed.hasPrefix("#") else { return nil }
            var level = 0
            for c in trimmed {
                if c == "#" { level += 1 } else { break }
            }
            guard level >= 1, level <= 6 else { return nil }
            let rest = trimmed.dropFirst(level)
            guard rest.first == " " || rest.first == "\t" else { return nil }
            let heading = rest.trimmingCharacters(in: .whitespaces)
            return heading.isEmpty ? nil : ("h\(level)", clip(heading, maxChars: 96))
        }
        if ext == "toml" || ext == "ini" || ext == "cfg" {
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && trimmed.count > 2 {
                return ("section", clip(trimmed, maxChars: 96))
            }
            return nil
        }
        if trimmed.hasPrefix("//") || trimmed.hasPrefix("#") || trimmed.hasPrefix("--") || trimmed.hasPrefix("*") || trimmed.hasPrefix("/*") {
            if (ext == "c" || ext == "h" || ext == "cpp" || ext == "hpp" || ext == "cu" || ext == "cuh" || ext == "metal"),
               trimmed.hasPrefix("#define ") {
                return ("macro", cleanSignature(trimmed))
            }
            return nil
        }
        return matchCodeDeclaration(trimmed, rawLine: rawLine, ext: ext)
    }

    private static func matchCodeDeclaration(_ trimmed: String, rawLine: String, ext: String) -> (kind: String, title: String)? {
        // Ignore deeply indented local helpers (> 8 spaces) to keep large-file outlines crisp.
        let indent = rawLine.prefix { $0 == " " || $0 == "\t" }.count
        guard indent <= 8 else { return nil }

        let tokens = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard !tokens.isEmpty else { return nil }

        switch ext {
        case "py":
            if tokens[0] == "class" || tokens[0] == "def" {
                return (tokens[0], cleanSignature(trimmed))
            }
            if tokens.count >= 2 && tokens[0] == "async" && tokens[1] == "def" {
                return ("def", cleanSignature(trimmed))
            }
            return nil

        case "rs":
            let stripped = stripLeadingModifiers(tokens, modifiers: ["pub", "pub(crate)", "pub(super)", "async", "unsafe", "const", "extern"])
            if let kw = stripped.first, ["struct", "enum", "trait", "impl", "fn", "mod", "type"].contains(kw) {
                return (kw, cleanSignature(trimmed))
            }
            return nil

        case "go":
            if tokens[0] == "func" || tokens[0] == "type" {
                return (tokens[0], cleanSignature(trimmed))
            }
            return nil

        case "ts", "tsx", "js", "jsx", "mjs", "cjs":
            let stripped = stripLeadingModifiers(tokens, modifiers: ["export", "default", "declare", "abstract", "async"])
            if let kw = stripped.first, ["class", "interface", "type", "enum", "function"].contains(kw) {
                return (kw, cleanSignature(trimmed))
            }
            if indent == 0, let kw = stripped.first, (kw == "const" || kw == "let"),
               trimmed.contains("=>") || trimmed.contains("function(") || trimmed.contains("function (") {
                return ("fn", cleanSignature(trimmed))
            }
            return nil

        case "c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "cu", "cuh", "metal", "glsl", "comp":
            let stripped = stripLeadingModifiers(tokens, modifiers: [
                "static", "inline", "extern", "const", "constexpr", "virtual", "template",
                "kernel", "vertex", "fragment", "__global__", "__device__", "__host__",
                "__forceinline__", "METAL_FUNC", "unsigned", "signed", "long", "short",
            ])
            if let kw = stripped.first, ["struct", "class", "enum", "union", "namespace", "typedef", "using"].contains(kw) {
                return (kw, cleanSignature(trimmed))
            }
            // Top-level C/C++/Metal/CUDA function definition (has '(' and isn't a control statement or call)
            if indent <= 4,
               let first = stripped.first,
               !["if", "for", "while", "switch", "return", "else", "case", "sizeof"].contains(first),
               trimmed.contains("("),
               !trimmed.hasSuffix(";") || ext == "h" || ext == "hpp" || ext == "cuh",
               stripped.count >= 2 {
                let fnWord = stripped[1]
                if fnWord.contains("(") || (stripped.count >= 3 && stripped[2].contains("(")) {
                    return ("fn", cleanSignature(trimmed))
                }
            }
            return nil

        case "rb":
            if ["class", "module", "def"].contains(tokens[0]) {
                return (tokens[0], cleanSignature(trimmed))
            }
            return nil

        case "zig":
            let stripped = stripLeadingModifiers(tokens, modifiers: ["pub", "export", "inline", "extern"])
            if stripped.first == "fn" {
                return ("fn", cleanSignature(trimmed))
            }
            if stripped.first == "const", (trimmed.contains("= struct") || trimmed.contains("= enum") || trimmed.contains("= union")) {
                return ("type", cleanSignature(trimmed))
            }
            return nil

        case "sql":
            let upper0 = tokens[0].uppercased()
            if upper0 == "CREATE", tokens.count >= 2 {
                return ("sql", cleanSignature(trimmed))
            }
            return nil

        case "sh", "zsh", "bash":
            if tokens[0] == "function" || (indent == 0 && tokens[0].hasSuffix("()")) {
                return ("fn", cleanSignature(trimmed))
            }
            return nil

        default:
            // Swift, Kotlin, Java fallback.
            let stripped = stripLeadingModifiers(tokens, modifiers: [
                "public", "private", "fileprivate", "internal", "open", "protected",
                "final", "static", "class", "override", "mutating", "nonmutating",
                "nonisolated", "async", "indirect", "convenience", "required",
                "abstract", "sealed", "data", "suspend", "inline", "extern",
            ])
            let effective = (tokens.contains("class") && stripped.first != "func" && stripped.first != "var" && stripped.first != "let")
                ? stripLeadingModifiers(tokens, modifiers: ["public", "private", "fileprivate", "internal", "open", "protected", "final", "abstract", "sealed", "data"])
                : stripped
            guard let kw = effective.first else { return nil }
            if ["struct", "class", "enum", "actor", "protocol", "extension", "interface", "func", "fun", "init", "typealias"].contains(kw) {
                return (kw, cleanSignature(trimmed))
            }
            if kw.hasPrefix("init(") || kw.hasPrefix("init?(") {
                return ("init", cleanSignature(trimmed))
            }
            return nil
        }
    }

    private static func extractSections(lines: [String], maxEntries: Int) -> [Entry] {
        var entries: [Entry] = []
        for (idx, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("[") && t.hasSuffix("]") && t.count > 2 {
                entries.append(Entry(line: idx + 1, endLine: nil, kind: "section", title: clip(t, maxChars: 96)))
                if entries.count >= maxEntries { break }
            }
        }
        return entries
    }

    private static func extractJSONTopLevel(lines: [String], maxEntries: Int) -> [Entry] {
        var entries: [Entry] = []
        for (idx, line) in lines.enumerated() {
            if line.hasPrefix("  \"") && line.contains("\":") {
                let t = line.trimmingCharacters(in: .whitespaces)
                if let colon = t.firstIndex(of: ":") {
                    let key = String(t[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    if !key.isEmpty {
                        entries.append(Entry(line: idx + 1, endLine: nil, kind: "key", title: clip(key, maxChars: 96)))
                        if entries.count >= maxEntries { break }
                    }
                }
            }
        }
        return entries
    }

    private static func stripLeadingModifiers(_ tokens: [String], modifiers: Set<String>) -> [String] {
        var i = 0
        while i < tokens.count {
            let tok = tokens[i]
            if tok.hasPrefix("@") || modifiers.contains(tok) {
                i += 1
            } else {
                break
            }
        }
        return Array(tokens[i...])
    }

    private static func cleanSignature(_ line: String) -> String {
        var s = line
        if let brace = s.firstIndex(of: "{") {
            s = String(s[..<brace])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func clip(_ s: String, maxChars: Int) -> String {
        guard s.count > maxChars, maxChars > 3 else { return s }
        return String(s.prefix(maxChars - 3)) + "..."
    }
}
