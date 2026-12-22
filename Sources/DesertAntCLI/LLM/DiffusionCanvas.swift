import Foundation
import LLM

enum DiffusionCanvasText {
    /// Strips leading model thinking/channel markers (such as Gemma 4 / DiffusionGemma's
    /// `<|channel>thought\n...<channel|>` or `<think>...</think>`) from a diffusion canvas step
    /// so internal channel headers never leak into the live Web Chat or terminal canvas.
    static func clean(
        tokens: [Int],
        fallbackText: String,
        tokenizer: LLMTokenizer?,
        canvasIndex: Int
    ) -> String {
        if canvasIndex == 0, let tokenizer, !tokens.isEmpty {
            let pairs: [(open: String, close: String)] = [
                ("<|channel>", "<channel|>"),
                ("<think>", "</think>"),
                ("<|content_thinking|>", "<|end_message|>"),
            ]
            for (openTag, closeTag) in pairs {
                guard let closeID = tokenizer.tokenID(for: closeTag) else { continue }
                let openID = tokenizer.tokenID(for: openTag)
                if let openID, tokens.first == openID {
                    guard let closeIdx = tokens.firstIndex(of: closeID) else {
                        return ""
                    }
                    let tail = Array(tokens[(closeIdx + 1)...])
                    let decoded = tail.isEmpty ? "" : tokenizer.decode(tail)
                    return stripLeadingNewlines(stripThinkingMarkers(decoded, canvasIndex: canvasIndex))
                }
                if let closeIdx = tokens.firstIndex(of: closeID) {
                    let tail = Array(tokens[(closeIdx + 1)...])
                    let decoded = tail.isEmpty ? "" : tokenizer.decode(tail)
                    return stripLeadingNewlines(stripThinkingMarkers(decoded, canvasIndex: canvasIndex))
                }
            }
        }
        return stripThinkingMarkers(fallbackText, canvasIndex: canvasIndex)
    }

    static func stripThinkingMarkers(_ text: String, canvasIndex: Int) -> String {
        guard canvasIndex == 0 else { return text }
        let trimmedLead = text.drop(while: { $0 == "\r" || $0 == "\n" })
        let tagPairs: [(open: String, close: String)] = [
            ("<|channel>thought", "<channel|>"),
            ("<think>", "</think>"),
            ("<|content_thinking|>", "<|end_message|>"),
        ]
        for (openTag, closeTag) in tagPairs {
            if trimmedLead.hasPrefix(openTag) {
                let afterOpen = trimmedLead.index(trimmedLead.startIndex, offsetBy: openTag.count)
                if let closeRange = trimmedLead.range(of: closeTag, range: afterOpen..<trimmedLead.endIndex) {
                    return stripLeadingNewlines(String(trimmedLead[closeRange.upperBound...]))
                }
                return ""
            }
        }
        // When `tokenizer.decode` omits special tokens `<|channel>` and `<channel|>`,
        // DiffusionGemma's empty thought header decodes as a bare leading `"thought\n"`.
        if trimmedLead.hasPrefix("thought\r\n") {
            return stripLeadingNewlines(String(trimmedLead.dropFirst("thought\r\n".count)))
        }
        if trimmedLead.hasPrefix("thought\n") {
            return stripLeadingNewlines(String(trimmedLead.dropFirst("thought\n".count)))
        }
        if trimmedLead == "thought" || trimmedLead == "thought " {
            return ""
        }
        return text
    }

    private static func stripLeadingNewlines(_ s: String) -> String {
        var idx = s.startIndex
        while idx < s.endIndex && (s[idx] == "\n" || s[idx] == "\r") {
            idx = s.index(after: idx)
        }
        return String(s[idx...])
    }
}

enum DiffusionPreset: String, CaseIterable, Sendable {
    case fast
    case balanced
    case quality

    var canvasLength: Int {
        switch self {
        case .fast: 256
        case .balanced: 128
        case .quality: 64
        }
    }

    var entropyBound: Float {
        switch self {
        case .fast: 0.25
        case .balanced: 0.10
        case .quality: 0.04
        }
    }

    var maxSteps: Int {
        switch self {
        case .fast: 24
        case .balanced: 48
        case .quality: 64
        }
    }

    var summary: String {
        String(format: "%d canvas · H=%.2f · %d steps", canvasLength, entropyBound, maxSteps)
    }
}

final class DiffusionCanvasRenderer: @unchecked Sendable {
    let palette: Palette
    let maxWidth: Int
    let maxPreviewLines: Int
    private var renderedLines = 0
    private var lastCommittedLength = 0
    private var lastCanvasIndex = -1

    init(palette: Palette, maxWidth: Int = 88, maxPreviewLines: Int = 5) {
        self.palette = palette
        self.maxWidth = max(48, min(maxWidth, 108))
        self.maxPreviewLines = max(1, maxPreviewLines)
    }

    func formatHeader(for event: LLMDiffusionEvent) -> String {
        let total = max(1, event.acceptedMask.count)
        let locked = event.committedTokens.count
        let ratio = Double(locked) / Double(total)
        let bar = palette.bar(ratio, width: 14)
        let delta = event.tokensAcceptedThisStep > 0 ? " +\(event.tokensAcceptedThisStep)" : ""
        return String(
            format: "canvas %d · step %d/%d  %@  %d/%d tok%@  H=%.3f",
            event.canvasIndex + 1,
            event.step,
            event.maxSteps,
            bar,
            locked,
            total,
            delta,
            event.meanEntropy
        )
    }

    func formatLine(for event: LLMDiffusionEvent) -> String {
        let header = formatHeader(for: event)
        let visibleDraft = DiffusionCanvasText.stripThinkingMarkers(event.draftText, canvasIndex: event.canvasIndex)
        let cleaned = sanitizeInline(visibleDraft).trimmingCharacters(in: .whitespaces)
        if !cleaned.isEmpty {
            return "\(palette.dim(header))  \(palette.faint(cleaned))"
        }
        return palette.dim(header)
    }

    func formatBlock(for event: LLMDiffusionEvent) -> [String] {
        if event.canvasIndex != lastCanvasIndex {
            lastCanvasIndex = event.canvasIndex
            lastCommittedLength = 0
        }

        var lines: [String] = []
        let header = formatHeader(for: event)
        lines.append("  \(palette.dim(header))")

        let committed = sanitizeInline(
            DiffusionCanvasText.stripThinkingMarkers(event.committedText, canvasIndex: event.canvasIndex)
        )
        let draft = sanitizeInline(
            DiffusionCanvasText.stripThinkingMarkers(event.draftText, canvasIndex: event.canvasIndex)
        )
        let splitAt = min(lastCommittedLength, committed.count)
        lastCommittedLength = committed.count

        let stablePrefix = String(committed.prefix(splitAt))
        let freshLock = String(committed.dropFirst(splitAt))

        let tailDraft: String
        if !committed.isEmpty && draft.hasPrefix(committed) {
            tailDraft = String(draft.dropFirst(committed.count))
        } else if draft == committed {
            tailDraft = ""
        } else {
            tailDraft = draft
        }

        let bodyWidth = max(32, maxWidth - 6)
        let combined = stablePrefix + freshLock + tailDraft
        if !combined.isEmpty {
            let styledLines = renderWrappedCanvas(
                stableCount: stablePrefix.count,
                freshCount: freshLock.count,
                fullText: combined,
                width: bodyWidth,
                maxLines: maxPreviewLines
            )
            let gutter = palette.paint(.hairline, "│")
            for line in styledLines {
                lines.append("  \(gutter) \(line)")
            }
        }
        return lines
    }

    func update(_ event: LLMDiffusionEvent) {
        if event.isFinalStep {
            clear()
            return
        }
        let lines = formatBlock(for: event)
        var out = ""
        if renderedLines > 0 {
            out += "\u{1B}[\(renderedLines)A\r\u{1B}[J"
        }
        out += lines.joined(separator: "\n") + "\n"
        renderedLines = lines.count
        Terminal.writeError(out)
    }

    func clear() {
        guard renderedLines > 0 else { return }
        Terminal.writeError("\u{1B}[\(renderedLines)A\r\u{1B}[J")
        renderedLines = 0
    }

    private func sanitizeInline(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: " ⏎ ")
            .replacingOccurrences(of: "\t", with: "  ")
    }

    private func renderWrappedCanvas(
        stableCount: Int,
        freshCount: Int,
        fullText: String,
        width: Int,
        maxLines: Int
    ) -> [String] {
        let chars = Array(fullText)
        var slices: [(start: Int, end: Int)] = []
        var idx = 0
        while idx < chars.count {
            let end = min(chars.count, idx + width)
            slices.append((idx, end))
            idx = end
        }
        let visible = slices.count > maxLines ? Array(slices.suffix(maxLines)) : slices
        let freshEnd = stableCount + freshCount

        return visible.map { slice in
            var line = ""
            var cursor = slice.start
            while cursor < slice.end {
                let zoneEnd: Int
                let style: (String) -> String
                if cursor < stableCount {
                    zoneEnd = min(slice.end, stableCount)
                    style = { self.palette.ink($0) }
                } else if cursor < freshEnd {
                    zoneEnd = min(slice.end, freshEnd)
                    style = { self.palette.model($0) }
                } else {
                    zoneEnd = slice.end
                    style = { self.palette.faint($0) }
                }
                let segment = String(chars[cursor..<zoneEnd])
                line += style(segment)
                cursor = zoneEnd
            }
            return line
        }
    }
}
