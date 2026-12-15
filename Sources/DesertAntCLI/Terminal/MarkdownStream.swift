import Foundation

/// Lightweight streaming terminal Markdown renderer.
/// Passes text through unchanged when `enabled` is false (piped stdout, `--no-color`, `--json`).
/// On a color TTY, renders headings, box-drawn code blocks, aligned GFM tables, blockquotes,
/// bullet/numbered/task lists, bold/italic/strikethrough, inline code, and OSC 8 hyperlinks.
struct MarkdownStreamRenderer {
    let enabled: Bool
    let palette: Palette
    let indent: String
    let maxWidth: Int

    private var lineBuffer = ""
    private var inCodeFence = false
    private var activeFenceMarker = "```"
    private var tableBuffer: [String] = []

    init(enabled: Bool, palette: Palette, indent: String = "", maxWidth: Int = 86) {
        self.enabled = enabled && palette.enabled
        self.palette = palette
        self.indent = indent
        self.maxWidth = max(40, maxWidth)
    }

    mutating func push(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        guard enabled else { return chunk }

        var out = ""
        lineBuffer += chunk
        while let nl = lineBuffer.firstIndex(of: "\n") {
            let line = String(lineBuffer[..<nl])
            lineBuffer.removeSubrange(...nl)
            out += processLine(line)
        }
        return out
    }

    mutating func finish() -> String {
        guard enabled else { return "" }
        var out = ""
        if !lineBuffer.isEmpty {
            let tail = lineBuffer
            lineBuffer = ""
            out += processLine(tail, trailingNewline: false)
        }
        if !tableBuffer.isEmpty {
            out += flushTableBuffer(trailingNewline: false)
        }
        if inCodeFence {
            inCodeFence = false
            out += "\n" + indent + palette.paint(palette.theme.hairline, String(repeating: "─", count: boxWidth))
        }
        return out
    }

    private var boxWidth: Int {
        min(maxWidth - indent.count - 2, 76)
    }

    private mutating func processLine(_ line: String, trailingNewline: Bool = true) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let nl = trailingNewline ? "\n" : ""

        // Inside a fenced code block: keep code lines border-free so terminal copy-paste stays clean.
        if inCodeFence {
            if trimmed.hasPrefix(activeFenceMarker),
               trimmed.dropFirst(3).trimmingCharacters(in: .whitespaces).isEmpty {
                inCodeFence = false
                return indent + palette.paint(palette.theme.hairline, String(repeating: "─", count: boxWidth)) + nl
            }
            let isComment = trimmed.hasPrefix("//") || trimmed.hasPrefix("# ") || trimmed.hasPrefix("/*") || trimmed.hasPrefix("* ")
            let body = isComment ? palette.faint(line) : palette.ink(line)
            return indent + body + nl
        }

        // A line that already carries escape codes was styled upstream, such as the dimmed
        // thinking block, which wraps every streamed chunk on its own. Parsing it as Markdown
        // splits markers across those codes and mangles lists and bold text, so pass it as is.
        if line.contains("\u{1B}") {
            let prefix = tableBuffer.isEmpty ? "" : flushTableBuffer(trailingNewline: true)
            return prefix + line + nl
        }

        // Buffer potential GFM table rows until a non-table line arrives.
        if looksLikeTableRow(trimmed) {
            tableBuffer.append(line)
            return ""
        }

        var prefix = ""
        if !tableBuffer.isEmpty {
            prefix = flushTableBuffer(trailingNewline: true)
        }

        return prefix + renderNormalLine(line) + nl
    }

    private mutating func renderNormalLine(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            return ""
        }

        // Opening fenced code block (top/bottom rules only so code copies cleanly without gutter glyphs)
        if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
            inCodeFence = true
            activeFenceMarker = String(trimmed.prefix(3))
            let lang = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            if lang.isEmpty {
                return indent + palette.paint(palette.theme.hairline, String(repeating: "─", count: boxWidth))
            }
            let headPrefix = "── "
            let pad = max(2, boxWidth - headPrefix.count - lang.count - 1)
            return indent
                + palette.paint(palette.theme.hairline, headPrefix)
                + palette.dim(lang)
                + palette.paint(palette.theme.hairline, " " + String(repeating: "─", count: pad))
        }

        // ATX headings (#, ##, ###, ####)
        if let (level, heading) = parseHeading(line) {
            let styled = renderInline(heading)
            switch level {
            case 1:
                return indent + "\u{1B}[4m" + palette.heading(styled) + "\u{1B}[24m"
            case 2:
                return indent + palette.heading(styled)
            case 3:
                return indent + palette.model(styled)
            default:
                return indent + palette.bold(palette.dim(styled))
            }
        }

        // Horizontal rule
        if trimmed == "---" || trimmed == "***" || trimmed == "___" {
            return indent + palette.rule(min(48, boxWidth))
        }

        // Blockquote
        if trimmed.hasPrefix("> ") || trimmed == ">" {
            let body = trimmed.count > 2 ? String(trimmed.dropFirst(2)) : ""
            return indent + palette.accent("▎ ") + palette.dim(renderInline(body))
        }

        // Unordered list or task list (preserves leading nesting spaces)
        let leadingSpaces = line.prefix { $0 == " " }
        let afterSpaces = line.dropFirst(leadingSpaces.count)
        if afterSpaces.hasPrefix("- ") || afterSpaces.hasPrefix("* ") || afterSpaces.hasPrefix("+ ") {
            let body = String(afterSpaces.dropFirst(2))
            if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
                return indent + String(leadingSpaces) + palette.ok("☑ ") + renderInline(String(body.dropFirst(4)))
            }
            if body.hasPrefix("[ ] ") {
                return indent + String(leadingSpaces) + palette.dim("☐ ") + renderInline(String(body.dropFirst(4)))
            }
            return indent + String(leadingSpaces) + palette.accent("• ") + renderInline(body)
        }

        // Ordered list (e.g. "1. Item")
        if let (num, rest) = parseOrderedList(afterSpaces) {
            return indent + String(leadingSpaces) + palette.dim("\(num). ") + renderInline(rest)
        }

        return indent + renderInline(line)
    }

    // MARK: - GFM Tables

    private func looksLikeTableRow(_ trimmed: String) -> Bool {
        guard trimmed.contains("|") else { return false }
        let pipes = trimmed.filter { $0 == "|" }.count
        return pipes >= 2 || (trimmed.hasPrefix("|") && pipes >= 1)
    }

    private func isTableSeparator(_ line: String) -> Bool {
        let cells = splitTableCells(line)
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let s = cell.trimmingCharacters(in: .whitespaces)
            guard s.count >= 3 else { return false }
            return s.allSatisfy { $0 == "-" || $0 == ":" } && s.contains("-")
        }
    }

    private func splitTableCells(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") { s.removeLast() }
        return s.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private mutating func flushTableBuffer(trailingNewline: Bool) -> String {
        let lines = tableBuffer
        tableBuffer.removeAll(keepingCapacity: true)
        guard lines.count >= 2, isTableSeparator(lines[1]) else {
            // Not a valid GFM table; fall back to normal line rendering.
            let rendered = lines.map { renderNormalLine($0) }.joined(separator: "\n")
            return trailingNewline ? rendered + "\n" : rendered
        }

        enum TableAlign { case left, center, right }
        let alignments: [TableAlign] = splitTableCells(lines[1]).map { raw in
            let s = raw.trimmingCharacters(in: .whitespaces)
            let left = s.hasPrefix(":")
            let right = s.hasSuffix(":")
            if left && right { return .center }
            if right { return .right }
            return .left
        }

        let headers = splitTableCells(lines[0])
        let dataRows = lines.dropFirst(2).map { splitTableCells($0) }
        let colCount = max(headers.count, dataRows.map(\.count).max() ?? 0)
        guard colCount > 0 else { return "" }

        var widths = [Int](repeating: 3, count: colCount)
        func visibleWidth(_ raw: String) -> Int {
            stripMarkdownMarkers(raw).count
        }
        for c in 0..<colCount {
            if c < headers.count { widths[c] = max(widths[c], visibleWidth(headers[c])) }
            for row in dataRows where c < row.count {
                widths[c] = max(widths[c], visibleWidth(row[c]))
            }
        }

        // Clamp wide columns softly if total exceeds boxWidth.
        let sepWidth = (colCount - 1) * 3
        let total = widths.reduce(0, +) + sepWidth
        if total > boxWidth {
            let maxCol = max(12, (boxWidth - sepWidth) / colCount)
            widths = widths.map { min($0, maxCol) }
        }

        func formatCell(_ raw: String, width: Int, align: TableAlign, isHeader: Bool) -> String {
            let vis = visibleWidth(raw)
            let pad = max(0, width - vis)
            let styled = isHeader ? palette.heading(renderInline(raw)) : renderInline(raw)
            switch align {
            case .left:
                return styled + String(repeating: " ", count: pad)
            case .right:
                return String(repeating: " ", count: pad) + styled
            case .center:
                let leftPad = pad / 2
                let rightPad = pad - leftPad
                return String(repeating: " ", count: leftPad) + styled + String(repeating: " ", count: rightPad)
            }
        }

        let vbar = palette.paint(palette.theme.hairline, " │ ")
        let headerLine = indent + (0..<colCount).map { c in
            let align = c < alignments.count ? alignments[c] : .left
            return formatCell(c < headers.count ? headers[c] : "", width: widths[c], align: align, isHeader: true)
        }.joined(separator: vbar)

        let dividerLine = indent + palette.paint(
            palette.theme.hairline,
            widths.map { String(repeating: "─", count: $0) }.joined(separator: "─┼─")
        )

        var outLines = [headerLine, dividerLine]
        for row in dataRows {
            let line = indent + (0..<colCount).map { c in
                let align = c < alignments.count ? alignments[c] : .left
                return formatCell(c < row.count ? row[c] : "", width: widths[c], align: align, isHeader: false)
            }.joined(separator: vbar)
            outLines.append(line)
        }
        let joined = outLines.joined(separator: "\n")
        return trailingNewline ? joined + "\n" : joined
    }

    private func stripMarkdownMarkers(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "~~", with: "")
            .replacingOccurrences(of: "`", with: "")
        // Collapse [label](url) to label for width measurement
        while let open = t.firstIndex(of: "["),
              let mid = t[open...].range(of: "]("),
              let close = t[mid.upperBound...].firstIndex(of: ")") {
            let label = String(t[t.index(after: open)..<mid.lowerBound])
            t.replaceSubrange(open...close, with: label)
        }
        return t
    }

    // MARK: - Block & Inline Parsing

    private func parseHeading(_ line: String) -> (Int, String)? {
        var hashes = 0
        var idx = line.startIndex
        while idx < line.endIndex && line[idx] == "#" && hashes < 6 {
            hashes += 1
            idx = line.index(after: idx)
        }
        guard hashes > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        return (hashes, String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces))
    }

    private func parseOrderedList(_ s: Substring) -> (String, String)? {
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].isNumber {
            idx = s.index(after: idx)
        }
        guard idx > s.startIndex, idx < s.endIndex, s[idx] == "." else { return nil }
        let next = s.index(after: idx)
        guard next < s.endIndex, s[next] == " " else { return nil }
        let num = String(s[..<idx])
        let rest = String(s[s.index(after: next)...])
        return (num, rest)
    }

    /// Styles inline code, links (OSC 8), bare URLs, bold, italic, and strikethrough.
    func renderInline(_ line: String) -> String {
        let chars = Array(line)
        var i = 0
        var out = ""

        while i < chars.count {
            // 1. Inline code: `...`
            if chars[i] == "`" {
                if let end = findClosing(chars, from: i + 1, needle: "`") {
                    let code = String(chars[(i + 1)..<end])
                    out += palette.model(code)
                    i = end + 1
                    continue
                }
            }

            // 2. Markdown link: [label](url) -> clickable OSC 8 hyperlink
            if chars[i] == "[",
               let closeBracket = findClosing(chars, from: i + 1, needle: "]"),
               closeBracket + 1 < chars.count, chars[closeBracket + 1] == "(",
               let closeParen = findClosing(chars, from: closeBracket + 2, needle: ")") {
                let label = String(chars[(i + 1)..<closeBracket])
                let url = String(chars[(closeBracket + 2)..<closeParen]).trimmingCharacters(in: .whitespaces)
                if url.hasPrefix("http://") || url.hasPrefix("https://") {
                    out += osc8Link(label: label, url: url)
                    i = closeParen + 1
                    continue
                }
            }

            // 3. Bare URL: http://... or https://...
            if chars[i] == "h", let (url, endIdx) = matchBareURL(chars, from: i) {
                out += osc8Link(label: url, url: url)
                i = endIdx
                continue
            }

            // 4. Bold: **...**
            if chars[i] == "*", i + 1 < chars.count, chars[i + 1] == "*" {
                if let end = findClosingPair(chars, from: i + 2, char: "*") {
                    let inner = String(chars[(i + 2)..<end])
                    if !inner.isEmpty {
                        out += "\u{1B}[1m\(inner)\u{1B}[22m"
                        i = end + 2
                        continue
                    }
                }
            }

            // 5. Strikethrough: ~~...~~
            if chars[i] == "~", i + 1 < chars.count, chars[i + 1] == "~" {
                if let end = findClosingPair(chars, from: i + 2, char: "~") {
                    let inner = String(chars[(i + 2)..<end])
                    if !inner.isEmpty {
                        out += "\u{1B}[9m\(palette.dim(inner))\u{1B}[29m"
                        i = end + 2
                        continue
                    }
                }
            }

            // 6. Italic: *...* (only when not a lone bullet or spaces inside)
            if chars[i] == "*", i + 1 < chars.count, chars[i + 1] != " ", chars[i + 1] != "*" {
                if let end = findClosing(chars, from: i + 1, needle: "*"),
                   end > i + 1, chars[end - 1] != " " {
                    let inner = String(chars[(i + 1)..<end])
                    out += "\u{1B}[3m\(inner)\u{1B}[23m"
                    i = end + 1
                    continue
                }
            }

            out.append(chars[i])
            i += 1
        }
        return out
    }

    private func osc8Link(label: String, url: String) -> String {
        guard palette.enabled else { return label }
        return "\u{1B}]8;;\(url)\u{1B}\\\u{1B}[4m\(palette.ink(label))\u{1B}[24m\u{1B}]8;;\u{1B}\\"
    }

    private func matchBareURL(_ chars: [Character], from start: Int) -> (String, Int)? {
        let rest = String(chars[start..<min(chars.count, start + 8)])
        guard rest.hasPrefix("http://") || rest.hasPrefix("https://") else { return nil }
        var j = start
        while j < chars.count && !chars[j].isWhitespace && chars[j] != "<" && chars[j] != ">" && chars[j] != "\"" {
            j += 1
        }
        // Trim trailing sentence punctuation
        while j > start && [".", ",", ";", ":", "!", "?", ")"].contains(chars[j - 1]) {
            j -= 1
        }
        guard j > start + 8 else { return nil }
        return (String(chars[start..<j]), j)
    }

    private func findClosing(_ chars: [Character], from start: Int, needle: Character) -> Int? {
        var j = start
        while j < chars.count {
            if chars[j] == needle { return j }
            j += 1
        }
        return nil
    }

    private func findClosingPair(_ chars: [Character], from start: Int, char: Character) -> Int? {
        var j = start
        while j + 1 < chars.count {
            if chars[j] == char && chars[j + 1] == char { return j }
            j += 1
        }
        return nil
    }
}
