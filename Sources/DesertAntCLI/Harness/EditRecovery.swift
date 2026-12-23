import Foundation

/// Self-healing edit helpers designed for smaller local models (3B to 9B) and prose/Markdown drafts.
///
/// Complements `WorkspaceScope.planEdit` with:
/// 1. Typographic normalization (curly quotes, non-breaking spaces, ellipsis) when exact and
///    trimmed matches miss, including blank-line-insensitive prose matching.
/// 2. Heading-targeted section resolution (`heading: "Section Name"`) using `WorkspaceOutline`
///    with proper `#` prefix stripping, level-aware heading preservation (never deleting parent
///    headings when body starts with `#tag` or a child `### Subheading`), and trailing separator
///    blank-line preservation.
enum EditRecovery {
    struct LineSpan: Equatable, Sendable {
        let startLine: Int
        let endLine: Int
        let originalBlock: String
    }

    struct HeadingResolution: Equatable, Sendable {
        let title: String
        let level: Int
        let startLine: Int
        let endLine: Int
        let headingLine: String
        let hadTrailingBlankLine: Bool
    }

    /// Normalizes common typographic drift between human prose and LLM output:
    /// curly single/double quotes -> ASCII quotes, non-breaking spaces -> regular spaces,
    /// horizontal ellipsis -> `...`, trailing/leading line whitespace trimmed.
    static func normalizeTypographicLine(_ line: String) -> String {
        var out = String()
        out.reserveCapacity(line.count)
        for scalar in line.unicodeScalars {
            switch scalar.value {
            case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032:
                out.append("'")
            case 0x201C, 0x201D, 0x201E, 0x201F, 0x2033:
                out.append("\"")
            case 0x00A0, 0x2007, 0x202F:
                out.append(" ")
            case 0x2026:
                out.append("...")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Finds a strictly unique contiguous block in `haystack` whose lines match `needle`
    /// after typographic + whitespace normalization (with blank-line-insensitive fallback).
    /// Returns `nil` if 0 or >= 2 matches exist so we never apply an ambiguous edit.
    static func findUniqueTypographicBlock(needle: String, in haystack: String) -> LineSpan? {
        let needleLines = WorkspaceDiff.splitLines(needle).map(normalizeTypographicLine)
        guard !needleLines.isEmpty, needleLines.contains(where: { !$0.isEmpty }) else { return nil }
        let hayLines = WorkspaceDiff.splitLines(haystack)
        guard hayLines.count >= needleLines.count else { return nil }
        let hayNorm = hayLines.map(normalizeTypographicLine)

        // Pass 1: exact line-count typographic match.
        var matchStart: Int? = nil
        let limit = hayNorm.count - needleLines.count
        for i in 0...limit {
            var ok = true
            for j in 0..<needleLines.count where hayNorm[i + j] != needleLines[j] {
                ok = false
                break
            }
            if ok {
                if matchStart != nil { return nil }
                matchStart = i
            }
        }
        if let start = matchStart {
            let end = start + needleLines.count
            return LineSpan(startLine: start + 1, endLine: end, originalBlock: hayLines[start..<end].joined(separator: "\n"))
        }

        // Pass 2: blank-line-insensitive typographic match for multi-paragraph prose.
        let needleNonEmpty = needleLines.filter { !$0.isEmpty }
        guard needleNonEmpty.count >= 2 else { return nil }
        let hayIndexed = hayNorm.enumerated().filter { !$0.element.isEmpty }
        guard hayIndexed.count >= needleNonEmpty.count else { return nil }

        var flexMatch: (Int, Int)? = nil
        for i in 0...(hayIndexed.count - needleNonEmpty.count) {
            var ok = true
            for j in 0..<needleNonEmpty.count where hayIndexed[i + j].element != needleNonEmpty[j] {
                ok = false
                break
            }
            if ok {
                if flexMatch != nil { return nil }
                let firstIdx = hayIndexed[i].offset
                let lastIdx = hayIndexed[i + needleNonEmpty.count - 1].offset
                flexMatch = (firstIdx, lastIdx)
            }
        }
        guard let (firstIdx, lastIdx) = flexMatch else { return nil }
        return LineSpan(
            startLine: firstIdx + 1,
            endLine: lastIdx + 1,
            originalBlock: hayLines[firstIdx...lastIdx].joined(separator: "\n")
        )
    }

    /// Strips leading ATX `#` heading markers and surrounding whitespace (`"## Setup"` -> `"Setup"`).
    static func stripHeadingPrefix(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("#") {
            s.removeFirst()
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Returns ATX heading level (1...6) if `line` is a valid Markdown ATX heading (`^#{1,6}[ \t]+`), else `nil`.
    static func atxHeadingLevel(of line: String) -> Int? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("#") else { return nil }
        var level = 0
        for ch in trimmed {
            if ch == "#" { level += 1 } else { break }
        }
        guard level >= 1, level <= 6 else { return nil }
        let rest = trimmed.dropFirst(level)
        guard let first = rest.first, first == " " || first == "\t" else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : level
    }

    /// Resolves a Markdown heading name (exact case-insensitive match after stripping `#`,
    /// then unique substring match) to its 1-based inclusive section line range.
    static func resolveHeading(
        _ query: String,
        in content: String,
        pathExtension: String
    ) throws -> HeadingResolution {
        let trimmed = stripHeadingPrefix(query)
        guard !trimmed.isEmpty else {
            throw RunError("'heading' cannot be empty.")
        }
        let entries = WorkspaceOutline.extract(from: content, pathExtension: pathExtension, maxEntries: 500)
        let headingEntries = entries.filter { $0.kind.hasPrefix("h") }
        guard !headingEntries.isEmpty else {
            throw RunError("No Markdown headings were found in this file. Use old_text or start_line/end_line instead.")
        }

        let needle = trimmed.lowercased()
        let exact = headingEntries.filter { stripHeadingPrefix($0.title).lowercased() == needle }
        let chosen: WorkspaceOutline.Entry
        if exact.count == 1 {
            chosen = exact[0]
        } else if exact.count > 1 {
            let locs = exact.map { "L\($0.line)" }.joined(separator: ", ")
            throw RunError("Heading '\(trimmed)' appears \(exact.count) times (\(locs)). Use start_line/end_line instead.")
        } else {
            let partial = headingEntries.filter { stripHeadingPrefix($0.title).lowercased().contains(needle) }
            if partial.count == 1 {
                chosen = partial[0]
            } else if partial.count > 1 {
                let names = partial.prefix(5).map { "\"\(stripHeadingPrefix($0.title))\" (L\($0.line))" }.joined(separator: ", ")
                throw RunError("Heading '\(trimmed)' matched multiple sections: \(names). Name the exact heading or use start_line/end_line.")
            } else {
                let available = headingEntries.prefix(8).map { "\"\(stripHeadingPrefix($0.title))\" (L\($0.line))" }.joined(separator: ", ")
                throw RunError("Heading '\(trimmed)' was not found. Available headings: \(available).")
            }
        }

        let lines = WorkspaceDiff.splitLines(content)
        let start = max(1, min(chosen.line, lines.count))
        var end = max(start, min(chosen.endLine ?? lines.count, lines.count))
        let headingLine = lines[start - 1]
        let level = atxHeadingLevel(of: headingLine) ?? Int(chosen.kind.dropFirst()) ?? 2
        // Leave trailing blank separator lines before the next heading outside the replaced range
        // so adjacent headings never get glued together and diffs stay minimal.
        let hadTrailingBlank = end < lines.count && end > start && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty
        while end < lines.count && end > start && lines[end - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            end -= 1
        }
        return HeadingResolution(
            title: stripHeadingPrefix(chosen.title),
            level: level,
            startLine: start,
            endLine: end,
            headingLine: headingLine,
            hadTrailingBlankLine: hadTrailingBlank
        )
    }

    /// Formats replacement text for a heading-targeted edit:
    /// - Preserves the original heading line unless `newText` starts with an ATX heading of
    ///   equal or higher level (`<= resolution.level`), so `#tag` or child `### Subheading`
    ///   lines never accidentally delete the parent heading.
    static func formatHeadingReplacement(newText: String, resolution: HeadingResolution) -> String {
        let norm = newText.replacingOccurrences(of: "\r\n", with: "\n")
        let firstNonEmpty = WorkspaceDiff.splitLines(norm).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        let replacesHeading: Bool = {
            guard let newLevel = atxHeadingLevel(of: firstNonEmpty) else { return false }
            return newLevel <= resolution.level
        }()
        if replacesHeading {
            return norm.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        }
        let body = norm.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        return body.isEmpty ? resolution.headingLine : "\(resolution.headingLine)\n\n\(body)"
    }
}
