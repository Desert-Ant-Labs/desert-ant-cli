import Foundation

/// Builds compact, line-numbered diff previews, line anchors, and self-healing match hints
/// for both terminal approval prompts and the Web Chat split-pane viewer.
enum WorkspaceDiff {
    struct Preview: Sendable, Equatable {
        let added: Int
        let removed: Int
        /// Compact preview lines (capped for terminal prompts).
        let lines: [ToolPreviewLine]
        /// Full untruncated diff lines (used for interactive `d` full-diff view and Web Chat).
        let allLines: [ToolPreviewLine]

        var isTruncated: Bool { allLines.count > lines.count }

        /// Concise stats label such as "+3 -2 lines" or "+14 lines".
        var statsLabel: String {
            switch (added > 0, removed > 0) {
            case (true, true):
                return "+\(added) -\(removed) lines"
            case (true, false):
                return "+\(added) \(added == 1 ? "line" : "lines")"
            case (false, true):
                return "-\(removed) \(removed == 1 ? "line" : "lines")"
            case (false, false):
                return "no line changes"
            }
        }
    }

    struct ClosestMatch: Encodable, Equatable, Sendable {
        let startLine: Int
        let endLine: Int
        let snippet: String
    }

    /// A contiguous line-level edit hunk from `before` to `after` (1-based line numbers).
    /// When `oldCount == 0`, lines were inserted *before* line `oldStart` (i.e. between `oldStart - 1` and `oldStart`).
    struct ChangedSpan: Equatable, Sendable {
        let oldStart: Int
        let oldCount: Int
        let newStart: Int
        let newCount: Int

        var oldEnd: Int { oldCount > 0 ? oldStart + oldCount - 1 : oldStart - 1 }
        var delta: Int { newCount - oldCount }
    }

    static let defaultContextLines = 2
    static let defaultMaxPreviewLines = 24
    static let defaultMaxCreatePreviewLines = 16

    /// Splits text into logical lines without a phantom trailing empty line when the text ends in `\n`.
    static func splitLines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if normalized.hasSuffix("\n"), lines.last == "" {
            lines.removeLast()
        }
        return lines
    }

    /// Short 4-hex-char deterministic anchor hash for a line (whitespace-trimmed FNV-1a).
    static func lineAnchor(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        var hash: UInt32 = 2166136261
        for byte in trimmed.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16777619
        }
        let low16 = UInt16(truncatingIfNeeded: hash ^ (hash >> 16))
        return String(format: "%04x", low16)
    }

    /// Formats a line slice with 1-based line numbers for compact post-edit feedback.
    static func formatNumbered(_ lines: [String], startLine: Int) -> String {
        guard !lines.isEmpty else { return "" }
        let width = max(2, String(startLine + lines.count - 1).count)
        return lines.enumerated().map { idx, text in
            let num = String(startLine + idx)
            let pad = String(repeating: " ", count: max(0, width - num.count))
            return "\(pad)\(num)| \(text)"
        }.joined(separator: "\n")
    }

    /// Finds the closest matching line region when `old_text` fails to match verbatim,
    /// so small-context models can self-correct without re-reading the entire file.
    /// Pre-filters candidate anchor lines so multi-megabyte files stay under a few milliseconds.
    static func findClosestRegion(needle: String, in text: String, maxSnippetLines: Int = 12) -> ClosestMatch? {
        let needleLines = splitLines(needle).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let fileLines = splitLines(text)
        guard !needleLines.isEmpty, !fileLines.isEmpty else { return nil }

        let needleLineSet = Set(needleLines)
        let needleTokens = Set(needleLines.flatMap { tokenize($0) })
        guard !needleTokens.isEmpty else { return nil }

        let windowSize = max(1, min(fileLines.count, min(20, max(needleLines.count, 3))))

        // Pick anchor tokens (longest rare tokens first) to skip non-overlapping regions on huge files.
        let maxStart = fileLines.count - windowSize
        var candidateStarts: [Int] = []
        if fileLines.count > 1200 {
            let anchorTokens = Array(needleTokens.sorted { $0.count > $1.count }.prefix(6))
            var hitStarts = Set<Int>()
            for idx in 0..<fileLines.count {
                let lower = fileLines[idx].lowercased()
                if anchorTokens.contains(where: { lower.contains($0) }) {
                    let s = max(0, min(maxStart, idx - windowSize / 2))
                    hitStarts.insert(s)
                    if hitStarts.count >= 256 { break }
                }
            }
            guard !hitStarts.isEmpty else { return nil }
            candidateStarts = hitStarts.sorted()
        } else {
            candidateStarts = Array(0...maxStart)
        }

        // Tokenize only lines that participate in candidate windows.
        var tokenCache: [Int: [String]] = [:]
        var trimmedCache: [Int: String] = [:]
        func lineInfo(_ idx: Int) -> (trimmed: String, tokens: [String]) {
            if let t = trimmedCache[idx], let toks = tokenCache[idx] { return (t, toks) }
            let t = fileLines[idx].trimmingCharacters(in: .whitespaces)
            let toks = tokenize(t)
            trimmedCache[idx] = t
            tokenCache[idx] = toks
            return (t, toks)
        }

        var bestScore = 0.0
        var bestStart = 0

        for start in candidateStarts {
            var windowTokens = Set<String>()
            var lineHits = 0
            for offset in 0..<windowSize {
                let info = lineInfo(start + offset)
                if needleLineSet.contains(info.trimmed) { lineHits += 1 }
                for tok in info.tokens { windowTokens.insert(tok) }
            }
            let inter = needleTokens.intersection(windowTokens).count
            guard inter > 0 || lineHits > 0 else { continue }
            let union = needleTokens.union(windowTokens).count
            let jaccard = Double(inter) / Double(max(1, union))
            let lineBonus = Double(lineHits) / Double(needleLines.count)
            let score = jaccard + lineBonus
            if score > bestScore {
                bestScore = score
                bestStart = start
            }
        }

        guard bestScore >= 0.35 else { return nil }
        let lo = max(0, bestStart - 1)
        let hi = min(fileLines.count, lo + min(maxSnippetLines, windowSize + 2))
        let slice = Array(fileLines[lo..<hi])
        return ClosestMatch(
            startLine: lo + 1,
            endLine: hi,
            snippet: formatNumbered(slice, startLine: lo + 1)
        )
    }

    private static func tokenize(_ line: String) -> [String] {
        line.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") })
            .map(String.init)
            .filter { $0.count >= 2 }
    }

    /// Unified line-numbered diff between `before` and `after`, collapsed to hunks around changes.
    static func previewEdit(
        before: String,
        after: String,
        contextLines: Int = defaultContextLines,
        maxLines: Int = defaultMaxPreviewLines
    ) -> Preview {
        let oldLines = splitLines(before)
        let newLines = splitLines(after)

        // Trim common prefix and suffix in O(N) so large files with small edits diff instantaneously.
        var prefix = 0
        let minLen = min(oldLines.count, newLines.count)
        while prefix < minLen && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix)
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        let oldMid = Array(oldLines[prefix..<(oldLines.count - suffix)])
        let newMid = Array(newLines[prefix..<(newLines.count - suffix)])

        enum Op {
            case equal(oldIdx: Int, newIdx: Int, text: String)
            case remove(oldIdx: Int, text: String)
            case add(newIdx: Int, text: String)
        }

        var ops: [Op] = []
        ops.reserveCapacity(oldLines.count + newMid.count)

        for i in 0..<prefix {
            ops.append(.equal(oldIdx: i + 1, newIdx: i + 1, text: oldLines[i]))
        }

        var addedCount = 0
        var removedCount = 0

        if oldMid.count + newMid.count > 4000 {
            // Coarse replace fallback avoids O(D^2) Myers memory spike on huge full-file rewrites.
            for (idx, line) in oldMid.enumerated() {
                ops.append(.remove(oldIdx: prefix + idx + 1, text: line))
                removedCount += 1
            }
            for (idx, line) in newMid.enumerated() {
                ops.append(.add(newIdx: prefix + idx + 1, text: line))
                addedCount += 1
            }
        } else {
            let diff = newMid.difference(from: oldMid)
            var removedSet = Set<Int>()
            var insertedByOffset: [Int: String] = [:]
            for change in diff {
                switch change {
                case .remove(let offset, _, _):
                    removedSet.insert(offset)
                case .insert(let offset, let element, _):
                    insertedByOffset[offset] = element
                }
            }

            var oldPos = 0
            var newPos = 0
            while oldPos < oldMid.count || newPos < newMid.count {
                if oldPos < oldMid.count && removedSet.contains(oldPos) {
                    ops.append(.remove(oldIdx: prefix + oldPos + 1, text: oldMid[oldPos]))
                    removedCount += 1
                    oldPos += 1
                } else if newPos < newMid.count, let inserted = insertedByOffset[newPos] {
                    ops.append(.add(newIdx: prefix + newPos + 1, text: inserted))
                    addedCount += 1
                    newPos += 1
                } else if oldPos < oldMid.count && newPos < newMid.count {
                    ops.append(.equal(oldIdx: prefix + oldPos + 1, newIdx: prefix + newPos + 1, text: oldMid[oldPos]))
                    oldPos += 1
                    newPos += 1
                } else if oldPos < oldMid.count {
                    ops.append(.remove(oldIdx: prefix + oldPos + 1, text: oldMid[oldPos]))
                    removedCount += 1
                    oldPos += 1
                } else {
                    ops.append(.add(newIdx: prefix + newPos + 1, text: newMid[newPos]))
                    addedCount += 1
                    newPos += 1
                }
            }
        }

        let suffixOldStart = oldLines.count - suffix
        let suffixNewStart = newLines.count - suffix
        for i in 0..<suffix {
            ops.append(.equal(oldIdx: suffixOldStart + i + 1, newIdx: suffixNewStart + i + 1, text: oldLines[suffixOldStart + i]))
        }

        var changeIndices: [Int] = []
        for (idx, op) in ops.enumerated() {
            switch op {
            case .add, .remove: changeIndices.append(idx)
            case .equal: break
            }
        }

        guard !changeIndices.isEmpty else {
            let empty = [ToolPreviewLine(kind: .meta, lineNumber: nil, text: "(no line changes)")]
            return Preview(added: 0, removed: 0, lines: empty, allLines: empty)
        }

        var hunks: [ClosedRange<Int>] = []
        for idx in changeIndices {
            let lo = max(0, idx - contextLines)
            let hi = min(ops.count - 1, idx + contextLines)
            if let last = hunks.last, lo <= last.upperBound + 1 {
                hunks[hunks.count - 1] = last.lowerBound...max(last.upperBound, hi)
            } else {
                hunks.append(lo...hi)
            }
        }

        var allRendered: [ToolPreviewLine] = []
        for (hunkIndex, hunk) in hunks.enumerated() {
            if hunkIndex > 0 {
                allRendered.append(.init(kind: .meta, lineNumber: nil, text: "..."))
            }
            for idx in hunk {
                switch ops[idx] {
                case .equal(_, let newIdx, let text):
                    allRendered.append(.init(kind: .context, lineNumber: newIdx, text: text))
                case .remove(let oldIdx, let text):
                    allRendered.append(.init(kind: .removed, lineNumber: oldIdx, text: text))
                case .add(let newIdx, let text):
                    allRendered.append(.init(kind: .added, lineNumber: newIdx, text: text))
                }
            }
        }

        return Preview(
            added: addedCount,
            removed: removedCount,
            lines: truncate(allRendered, maxLines: maxLines),
            allLines: allRendered
        )
    }

    /// Preview for creating a new file with `workspace_write_file`.
    static func previewCreate(
        content: String,
        maxLines: Int = defaultMaxCreatePreviewLines
    ) -> Preview {
        let lines = splitLines(content)
        if lines.isEmpty {
            let empty = [ToolPreviewLine(kind: .meta, lineNumber: nil, text: "(empty file)")]
            return Preview(added: 0, removed: 0, lines: empty, allLines: empty)
        }
        let rendered = lines.enumerated().map { idx, line in
            ToolPreviewLine(kind: .added, lineNumber: idx + 1, text: line)
        }
        return Preview(added: lines.count, removed: 0, lines: truncate(rendered, maxLines: maxLines), allLines: rendered)
    }

    /// Preview for appending to an existing file with `workspace_write_file(append: true)`.
    static func previewAppend(
        existing: String,
        appended: String,
        contextLines: Int = defaultContextLines,
        maxLines: Int = defaultMaxCreatePreviewLines
    ) -> Preview {
        let oldLines = splitLines(existing)
        let newLines = splitLines(appended)
        var rendered: [ToolPreviewLine] = []
        let tailCount = min(contextLines, oldLines.count)
        if tailCount > 0 {
            let start = oldLines.count - tailCount
            if start > 0 {
                rendered.append(.init(kind: .meta, lineNumber: nil, text: "..."))
            }
            for i in start..<oldLines.count {
                rendered.append(.init(kind: .context, lineNumber: i + 1, text: oldLines[i]))
            }
        }
        let baseLine = oldLines.count + (existing.isEmpty || existing.hasSuffix("\n") ? 1 : 0)
        for (i, line) in newLines.enumerated() {
            rendered.append(.init(kind: .added, lineNumber: baseLine + i, text: line))
        }
        return Preview(added: newLines.count, removed: 0, lines: truncate(rendered, maxLines: maxLines), allLines: rendered)
    }

    /// Computes exact changed line spans between `before` and `after` (1-based).
    /// Used for lock-overlap detection and automatic lock-range shifting after edits.
    static func changedSpans(before: String, after: String) -> [ChangedSpan] {
        let oldLines = splitLines(before)
        let newLines = splitLines(after)
        var prefix = 0
        let minLen = min(oldLines.count, newLines.count)
        while prefix < minLen && oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < (minLen - prefix)
            && oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }

        let oldMid = Array(oldLines[prefix..<(oldLines.count - suffix)])
        let newMid = Array(newLines[prefix..<(newLines.count - suffix)])
        guard !oldMid.isEmpty || !newMid.isEmpty else { return [] }
        if oldMid.count + newMid.count > 4000 {
            return [ChangedSpan(
                oldStart: prefix + 1,
                oldCount: oldMid.count,
                newStart: prefix + 1,
                newCount: newMid.count
            )]
        }

        let diff = newMid.difference(from: oldMid)
        var removedSet = Set<Int>()
        var insertedByOffset: [Int: String] = [:]
        for change in diff {
            switch change {
            case .remove(let offset, _, _): removedSet.insert(offset)
            case .insert(let offset, let element, _): insertedByOffset[offset] = element
            }
        }

        enum Step { case equal(Int, Int), remove(Int), add(Int) }
        var steps: [Step] = []
        var oldPos = 0
        var newPos = 0
        while oldPos < oldMid.count || newPos < newMid.count {
            if oldPos < oldMid.count && removedSet.contains(oldPos) {
                steps.append(.remove(prefix + oldPos + 1))
                oldPos += 1
            } else if newPos < newMid.count && insertedByOffset[newPos] != nil {
                steps.append(.add(prefix + newPos + 1))
                newPos += 1
            } else if oldPos < oldMid.count && newPos < newMid.count {
                steps.append(.equal(prefix + oldPos + 1, prefix + newPos + 1))
                oldPos += 1
                newPos += 1
            } else if oldPos < oldMid.count {
                steps.append(.remove(prefix + oldPos + 1))
                oldPos += 1
            } else {
                steps.append(.add(prefix + newPos + 1))
                newPos += 1
            }
        }

        var spans: [ChangedSpan] = []
        var curOldStart: Int? = nil
        var curOldCount = 0
        var curNewStart: Int? = nil
        var curNewCount = 0
        var nextOldLine = prefix + 1
        var nextNewLine = prefix + 1

        func flush() {
            guard curOldCount > 0 || curNewCount > 0 else { return }
            spans.append(ChangedSpan(
                oldStart: curOldStart ?? nextOldLine,
                oldCount: curOldCount,
                newStart: curNewStart ?? nextNewLine,
                newCount: curNewCount
            ))
            curOldStart = nil
            curOldCount = 0
            curNewStart = nil
            curNewCount = 0
        }

        for step in steps {
            switch step {
            case .equal(let o, let n):
                flush()
                nextOldLine = o + 1
                nextNewLine = n + 1
            case .remove(let o):
                if curOldStart == nil { curOldStart = o }
                if curNewStart == nil { curNewStart = nextNewLine }
                curOldCount += 1
                nextOldLine = o + 1
            case .add(let n):
                if curOldStart == nil { curOldStart = nextOldLine }
                if curNewStart == nil { curNewStart = n }
                curNewCount += 1
                nextNewLine = n + 1
            }
        }
        flush()
        return spans
    }

    private static func truncate(_ lines: [ToolPreviewLine], maxLines: Int) -> [ToolPreviewLine] {
        guard maxLines > 1, lines.count > maxLines else { return lines }
        let kept = Array(lines.prefix(maxLines - 1))
        let hidden = lines.count - kept.count
        return kept + [.init(kind: .meta, lineNumber: nil, text: "... \(hidden) more \(hidden == 1 ? "line" : "lines")")]
    }
}
