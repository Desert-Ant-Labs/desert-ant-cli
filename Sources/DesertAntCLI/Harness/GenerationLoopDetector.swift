import Foundation

/// Streaming repetition and loop detector for local language model generation.
///
/// Tracks reasoning (`<think>`) and visible output on separate rolling UTF-8 windows so
/// legitimate echo between reasoning and the final answer never triggers a false positive,
/// while runaway loops inside hidden thinking blocks or visible replies are stopped in
/// seconds instead of exhausting the context window.
final class GenerationLoopDetector: @unchecked Sendable {
    enum Channel: String, Codable, Equatable, Sendable {
        case thinking
        case answer
    }

    struct Detection: Equatable, Sendable {
        let channel: Channel
        let snippet: String
        let repeatCount: Int
        let periodBytes: Int
    }

    private struct ChannelBuffer {
        var bytes: [UInt8] = []
        var bytesSinceCheck: Int = 0
        var insideCodeFence: Bool = false
        var linePrefix: String = ""
        var atLineStart: Bool = true
    }

    static let defaultWindowBytes = 4096
    static let maxPeriodBytes = 800
    static let checkStrideBytes = 24

    private let lock = NSLock()
    private let windowBytes: Int
    private var thinking = ChannelBuffer()
    private var answer = ChannelBuffer()
    private var triggered: Detection?

    init(windowBytes: Int = defaultWindowBytes) {
        self.windowBytes = max(1024, windowBytes)
    }

    var isTriggered: Bool {
        lock.withLock { triggered != nil }
    }

    var detection: Detection? {
        lock.withLock { triggered }
    }

    func reset() {
        lock.withLock {
            thinking = ChannelBuffer()
            answer = ChannelBuffer()
            triggered = nil
        }
    }

    /// Appends a streamed text fragment for `channel` and returns a `Detection` once a
    /// repetition loop crosses threshold. Once triggered, subsequent calls return the
    /// same `Detection` immediately.
    @discardableResult
    func push(channel: Channel, text: String) -> Detection? {
        guard !text.isEmpty else { return detection }
        return lock.withLock {
            if let existing = triggered { return existing }
            let incoming = Array(text.utf8)
            switch channel {
            case .thinking:
                append(incoming, to: &thinking)
                if thinking.bytesSinceCheck >= Self.checkStrideBytes {
                    thinking.bytesSinceCheck = 0
                    if let hit = Self.detect(in: thinking.bytes, channel: .thinking) {
                        triggered = hit
                        return hit
                    }
                }
            case .answer:
                append(incoming, to: &answer, trackFences: true)
                if answer.bytesSinceCheck >= Self.checkStrideBytes {
                    answer.bytesSinceCheck = 0
                    if let hit = Self.detect(in: answer.bytes, channel: .answer, insideCodeFence: answer.insideCodeFence) {
                        triggered = hit
                        return hit
                    }
                }
            }
            return nil
        }
    }

    /// Forces an immediate check on any buffered bytes (useful in tests or on stream flush).
    @discardableResult
    func checkNow(channel: Channel) -> Detection? {
        lock.withLock {
            if let existing = triggered { return existing }
            let buf = channel == .thinking ? thinking : answer
            if let hit = Self.detect(in: buf.bytes, channel: channel, insideCodeFence: channel == .answer && buf.insideCodeFence) {
                triggered = hit
                return hit
            }
            return nil
        }
    }

    private func append(_ incoming: [UInt8], to buf: inout ChannelBuffer, trackFences: Bool = false) {
        if trackFences {
            for b in incoming {
                if b == 10 { // '\n'
                    buf.atLineStart = true
                    buf.linePrefix = ""
                } else if buf.atLineStart {
                    if b == 32 || b == 9 {
                        if buf.linePrefix.count < 8 { buf.linePrefix.append(" ") }
                    } else if b == 96 || b == 126 { // '`' or '~'
                        buf.linePrefix.append(Character(UnicodeScalar(b)))
                        let trimmed = buf.linePrefix.trimmingCharacters(in: .whitespaces)
                        if trimmed == "```" || trimmed == "~~~" {
                            buf.insideCodeFence.toggle()
                            buf.atLineStart = false
                            buf.linePrefix = ""
                        }
                    } else {
                        buf.atLineStart = false
                        buf.linePrefix = ""
                    }
                }
            }
        }
        buf.bytes.append(contentsOf: incoming)
        buf.bytesSinceCheck += incoming.count
        if buf.bytes.count > windowBytes {
            let overflow = buf.bytes.count - windowBytes
            buf.bytes.removeFirst(overflow)
        }
    }

    // MARK: - Core Detection Algorithms

    private static func detect(in bytes: [UInt8], channel: Channel, insideCodeFence: Bool = false) -> Detection? {
        if let suffixHit = detectExactSuffixLoop(in: bytes, channel: channel, insideCodeFence: insideCodeFence) {
            return suffixHit
        }
        if channel == .thinking, let clauseHit = detectThinkingClauseLoop(in: bytes) {
            return clauseHit
        }
        return nil
    }

    /// Detects consecutive exact repetitions ending at the tail of `bytes`.
    ///
    /// Thresholds scale by period length so short code/JSON syntax (`}\n}\n}\n}\n`),
    /// Markdown horizontal rules, and short list prefixes never false-trigger, while
    /// both single-token collapse and multi-sentence cycles stop promptly:
    /// - Period 1..15 bytes: >= 16 consecutive repeats and >= 240 bytes total.
    /// - Period 16..63 bytes: >= 6 consecutive repeats, >= 180 bytes total, >= 3 word bytes.
    /// - Period 64..255 bytes: >= 4 consecutive repeats (>= 256 bytes total), >= 8 word bytes.
    /// - Period 256..800 bytes: >= 3 consecutive repeats (>= 768 bytes total), >= 16 word bytes.
    /// Inside a Markdown fenced code block in `.answer`, multi-byte thresholds double so
    /// legitimate repetitive code or data tables never false-trigger while runaway loops still stop.
    private static func detectExactSuffixLoop(in bytes: [UInt8], channel: Channel, insideCodeFence: Bool) -> Detection? {
        let n = bytes.count
        guard n >= 180 else { return nil }
        let maxP = min(maxPeriodBytes, n / 3)
        guard maxP >= 1 else { return nil }

        let lastByte = bytes[n - 1]
        let prevByte = bytes[n - 2]

        for p in 1...maxP {
            // Fast 2-byte guard skips >99% of candidate periods before scanning.
            if bytes[n - 1 - p] != lastByte { continue }
            if p >= 2 && bytes[n - 2 - p] != prevByte { continue }

            var minRepeats: Int
            var minSpan: Int
            let minWordBytes: Int
            if p <= 15 {
                minRepeats = 16
                minSpan = 240
                minWordBytes = 0
            } else if p <= 63 {
                minRepeats = 6
                minSpan = 180
                minWordBytes = 3
            } else if p <= 255 {
                minRepeats = 4
                minSpan = 256
                minWordBytes = 8
            } else {
                minRepeats = 3
                minSpan = 768
                minWordBytes = 16
            }
            if insideCodeFence && p >= 16 {
                minRepeats *= 2
                minSpan *= 2
            }

            let neededRepeats = max(minRepeats, (minSpan + p - 1) / p)
            if neededRepeats * p > n { continue }

            var repeats = 1
            var offset = n - 2 * p
            while offset >= 0 {
                var equal = true
                for j in 0..<p {
                    if bytes[offset + j] != bytes[n - p + j] {
                        equal = false
                        break
                    }
                }
                if !equal { break }
                repeats += 1
                offset -= p
            }

            guard repeats >= neededRepeats else { continue }

            let periodSlice = bytes[(n - p)..<n]
            if minWordBytes > 0 && countWordBytes(periodSlice) < minWordBytes {
                continue
            }
            if p <= 15 && isBenignWhitespaceOrRule(periodSlice, totalSpan: repeats * p) {
                continue
            }

            let snippet = cleanSnippet(from: periodSlice)
            return Detection(
                channel: channel,
                snippet: snippet,
                repeatCount: repeats,
                periodBytes: p
            )
        }
        return nil
    }

    /// Catches oscillating or drifting loops inside `<think>` where the model returns to the
    /// exact same ruminating sentence 6+ times inside the rolling 4KB window even with slight
    /// variation between occurrences. Restricted to `.thinking` so structured JSON/code in
    /// visible output is never affected.
    private static func detectThinkingClauseLoop(in bytes: [UInt8]) -> Detection? {
        guard bytes.count >= 512 else { return nil }
        let text = decodeValidUTF8(bytes)
        guard text.count >= 384 else { return nil }

        // Split on newlines and sentence boundaries (`. `, `? `, `! `).
        var clauses: [String] = []
        var current = ""
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == "\n" || c == "\r" {
                if !current.isEmpty {
                    clauses.append(current)
                    current = ""
                }
                i += 1
                continue
            }
            current.append(c)
            if (c == "." || c == "?" || c == "!"), i + 1 < chars.count, chars[i + 1] == " " {
                clauses.append(current)
                current = ""
                i += 2
                continue
            }
            i += 1
        }
        if !current.isEmpty {
            clauses.append(current)
        }

        var counts: [String: (count: Int, sample: String)] = [:]
        for raw in clauses {
            let norm = normalizeClause(raw)
            let utf8Count = norm.utf8.count
            guard utf8Count >= 48, countWordBytes(Array(norm.utf8)) >= 12 else { continue }
            var entry = counts[norm] ?? (0, raw)
            entry.count += 1
            counts[norm] = entry
            if entry.count >= 6 {
                return Detection(
                    channel: .thinking,
                    snippet: clipSnippet(entry.sample),
                    repeatCount: entry.count,
                    periodBytes: utf8Count
                )
            }
        }
        return nil
    }

    private static func normalizeClause(_ text: String) -> String {
        let collapsed = text
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .lowercased()
        return collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Counts ASCII letters/digits and non-ASCII UTF-8 leading bytes as word content so
    /// punctuation-only separators never trip multi-byte phrase thresholds.
    private static func countWordBytes(_ slice: ArraySlice<UInt8>) -> Int {
        var count = 0
        for b in slice {
            let isAlnum = (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            let isUTF8Lead = b >= 0xC0
            if isAlnum || isUTF8Lead {
                count += 1
            }
        }
        return count
    }

    private static func countWordBytes(_ bytes: [UInt8]) -> Int {
        countWordBytes(bytes[...])
    }

    private static func isBenignWhitespaceOrRule(_ slice: ArraySlice<UInt8>, totalSpan: Int) -> Bool {
        // Horizontal rules or indentation up to 256 bytes are allowed; beyond 320 bytes even
        // repeated spaces or dashes are runaway generation.
        guard totalSpan < 320 else { return false }
        for b in slice {
            switch b {
            case 32, 9, 45, 61, 95, 42, 124: // space, tab, '-', '=', '_', '*', '|'
                continue
            default:
                return false
            }
        }
        return true
    }

    private static func decodeValidUTF8(_ bytes: [UInt8]) -> String {
        var slice = bytes[...]
        // Drop any leading UTF-8 continuation bytes left over from rolling-window truncation.
        while let first = slice.first, (first & 0xC0) == 0x80 {
            slice = slice.dropFirst()
        }
        return String(decoding: slice, as: UTF8.self)
    }

    private static func cleanSnippet(from slice: ArraySlice<UInt8>) -> String {
        clipSnippet(decodeValidUTF8(Array(slice)))
    }

    private static func clipSnippet(_ raw: String, maxChars: Int = 72) -> String {
        let singleLine = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !singleLine.isEmpty else { return "" }
        if singleLine.count <= maxChars { return singleLine }
        return String(singleLine.prefix(maxChars - 3)) + "..."
    }

    // MARK: - User Feedback & SSE Comment Helpers

    /// Returns a plain two-part user notice (headline and recovery hint) following Desert Ant Labs voice.
    static func formatUserFeedback(
        _ detection: Detection,
        modelDisplayName: String,
        compactionRolledBack: Bool = false
    ) -> (headline: String, hint: String) {
        let model = modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "The model"
            : modelDisplayName
        let quoted = detection.snippet.isEmpty ? "" : " (\"\(detection.snippet)\")"
        let wherePhrase = detection.channel == .thinking ? " while thinking" : ""
        let headline = "Stopped: \(model) got stuck repeating itself\(wherePhrase)\(quoted)."

        var hintParts: [String] = []
        if compactionRolledBack {
            hintParts.append("Discarded incomplete context compaction from this turn.")
        }
        if detection.channel == .thinking {
            hintParts.append("Try rephrasing your prompt, or run /think off or /retry.")
        } else {
            hintParts.append("Try /retry, rephrasing your prompt, or adjusting /temp.")
        }
        return (headline, hintParts.joined(separator: " "))
    }

    /// Plain error message for non-interactive `da run`.
    static func formatRunError(_ detection: Detection, modelDisplayName: String) -> String {
        let model = modelDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "The model"
            : modelDisplayName
        let quoted = detection.snippet.isEmpty ? "" : " (\"\(detection.snippet)\")"
        if detection.channel == .thinking {
            return "\(model) got stuck repeating itself while thinking\(quoted). Try rephrasing the prompt, passing --no-think, or adjusting --temp."
        }
        return "\(model) got stuck repeating itself\(quoted). Try rephrasing the prompt or adjusting --temp."
    }

    /// Compact transcript/status summary for `turn_end.error` and `status/<pid>.json`.
    static func formatStatusSummary(_ detection: Detection) -> String {
        let wherePhrase = detection.channel == .thinking ? "while thinking" : "in output"
        return "Generation stopped: repetition loop detected \(wherePhrase)."
    }

    private struct SSEPayload: Codable {
        let channel: String
        let snippet: String
        let repeatCount: Int
        let periodBytes: Int
    }

    static let sseCommentPrefix = ": da-loop-detected:"

    /// Encodes a single-line SSE comment ignored by standard OpenAI clients and read by
    /// Web Chat and `da chat --server`.
    static func encodeSSEComment(_ detection: Detection) -> String {
        let payload = SSEPayload(
            channel: detection.channel.rawValue,
            snippet: detection.snippet,
            repeatCount: detection.repeatCount,
            periodBytes: detection.periodBytes
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = (try? enc.encode(payload)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return "\(sseCommentPrefix) \(json)\n\n"
    }

    static func parseSSEComment(_ rawPayload: String) -> Detection? {
        let trimmed = rawPayload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let parsed = try? JSONDecoder().decode(SSEPayload.self, from: data),
              let channel = Channel(rawValue: parsed.channel) else {
            return nil
        }
        return Detection(
            channel: channel,
            snippet: parsed.snippet,
            repeatCount: parsed.repeatCount,
            periodBytes: parsed.periodBytes
        )
    }
}
