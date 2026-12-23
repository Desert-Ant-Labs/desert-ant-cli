import Foundation

/// Self-healing edit helpers designed for smaller local models (3B to 9B) and prose/Markdown drafts.
///
/// Complements `WorkspaceScope.planEdit` with:
/// 1. Typographic normalization (curly quotes, non-breaking spaces) when exact and trimmed matches miss.
/// 2. Heading-targeted section resolution (`heading: "Section Name"`) using `WorkspaceOutline`
///    so writers and small models can rewrite one Markdown section without copying huge blocks.
enum EditRecovery {
    struct LineSpan: Equatable, Sendable {
        let startLine: Int
        let endLine: Int
        let originalBlock: String
    }

    struct HeadingResolution: Equatable, Sendable {
        let title: String
        let startLine: Int
        let endLine: Int
        let headingLine: String
    }

    /// Normalizes common typographic drift between human prose and LLM output:
    /// curly single/double quotes -> ASCII quotes, non-breaking spaces -> regular spaces,
    /// trailing/leading line whitespace trimmed.
    static func normalizeTypographicLine(_ line: String) -> String {
        var out = String()
        out.reserveCapacity(line.count)
        for scalar in line.unicodeScalars {
            switch scalar.value {
            case 0x2018, 0x2019, 0x201A, 0x201B, 0x2032: // curly single quotes / prime
                out.append("'")
            case 0x201C, 0x201D, 0x201E, 0x201F, 0x2033: // curly double quotes / double prime
                out.append("\"")
            case 0x00A0, 0x2007, 0x202F: // non-breaking / figure / narrow no-break space
                out.append(" ")
            case 0x2026: // horizontal ellipsis
                out.append("...")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// Finds a strictly unique contiguous block in `haystack` whose lines match `needle`
    /// after typographic + whitespace normalization. Returns `nil` if 0 or >= 2 matches exist
    /// so we never apply an ambiguous edit.
    static func findUniqueTypographicBlock(needle: String, in haystack: String) -> LineSpan? {
        let needleLines = WorkspaceDiff.splitLines(needle).map(normalizeTypographicLine)
        guard !needleLines.isEmpty, needleLines.contains(where: { !$0.isEmpty }) else { return nil }
        let hayLines = WorkspaceDiff.splitLines(haystack)
        guard hayLines.count >= needleLines.count else { return nil }
        let hayNorm = hayLines.map(normalizeTypographicLine)

        var matchStart: Int? = nil
        let limit = hayNorm.count - needleLines.count
        for i in 0...limit {
            var ok = true
            for j in 0..<needleLines.count {
                if hayNorm[i + j] != needleLines[j] {
                    ok = false
                    break
                }
            }
            if ok {
                if matchStart != nil {
                    // Ambiguous: more than one block matches.
                    return nil
                }
                matchStart = i
            }
        }
        guard let start = matchStart else { return nil }
        let end = start + needleLines.count
        let block = hayLines[start..<end].joined(separator: "\n")
        return LineSpan(startLine: start + 1, endLine: end, originalBlock: block)
    }

    /// Resolves a Markdown heading name (exact case-insensitive match, then unique substring match)
    /// to its 1-based inclusive section line range.
    static func resolveHeading(
        _ query: String,
        in content: String,
        pathExtension: String
    ) throws -> HeadingResolution {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RunError("'heading' cannot be empty.")
        }
        let entries = WorkspaceOutline.extract(from: content, pathExtension: pathExtension, maxEntries: 500)
        let headingEntries = entries.filter { $0.kind.hasPrefix("h") }
        guard !headingEntries.isEmpty else {
            throw RunError("No Markdown headings were found in this file. Use old_text or start_line/end_line instead.")
        }

        let needle = trimmed.lowercased()
        let exact = headingEntries.filter { $0.title.lowercased() == needle }
        let chosen: WorkspaceOutline.Entry
        if exact.count == 1 {
            chosen = exact[0]
        } else if exact.count > 1 {
            let locs = exact.map { "L\($0.line)" }.joined(separator: ", ")
            throw RunError("Heading '\(trimmed)' appears \(exact.count) times (\(locs)). Use start_line/end_line instead.")
        } else {
            let partial = headingEntries.filter { $0.title.lowercased().contains(needle) }
            if partial.count == 1 {
                chosen = partial[0]
            } else if partial.count > 1 {
                let names = partial.prefix(5).map { "\"\($0.title)\" (L\($0.line))" }.joined(separator: ", ")
                throw RunError("Heading '\(trimmed)' matched multiple sections: \(names). Name the exact heading or use start_line/end_line.")
            } else {
                let available = headingEntries.prefix(8).map { "\"\($0.title)\" (L\($0.line))" }.joined(separator: ", ")
                throw RunError("Heading '\(trimmed)' was not found. Available headings: \(available).")
            }
        }

        let lines = WorkspaceDiff.splitLines(content)
        let start = max(1, min(chosen.line, lines.count))
        let end = max(start, min(chosen.endLine ?? lines.count, lines.count))
        let headingLine = lines[start - 1]
        return HeadingResolution(title: chosen.title, startLine: start, endLine: end, headingLine: headingLine)
    }

    /// Formats replacement text for a heading-targeted edit: if `newText` does not already begin
    /// with a Markdown heading line (`# ...`), preserves the original heading line above the new body
    /// so models can rewrite just the body of a section cleanly.
    static func formatHeadingReplacement(newText: String, resolution: HeadingResolution) -> String {
        let norm = newText.replacingOccurrences(of: "\r\n", with: "\n")
        let firstNonEmpty = WorkspaceDiff.splitLines(norm).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
        if firstNonEmpty.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            return norm
        }
        let body = norm.trimmingCharacters(in: CharacterSet(charactersIn: "\n"))
        if body.isEmpty {
            return resolution.headingLine
        }
        return "\(resolution.headingLine)\n\n\(body)"
    }
}
