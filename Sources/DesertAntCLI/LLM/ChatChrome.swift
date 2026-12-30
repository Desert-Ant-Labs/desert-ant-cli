import Foundation
import LLM

/// Rotating Desert Ant working copy shown during prompt prefill, tool synthesis, and thinking.
/// Operational phases (loading model, waiting for server, approvals, active tools) stay literal.
enum AntStatusCopy {
    enum Phase: Sendable, Equatable {
        case readingPrompt
        case readingResults
        case thinking
    }

    static let rotationInterval: TimeInterval = 4.5

    static let readingPrompt: [String] = [
        "Scouting",
        "Foraging",
        "Sighting",
        "Pacing",
        "Sifting",
        "Darting",
        "Tracking",
        "Surveying",
        "Gathering",
    ]

    static let readingResults: [String] = [
        "Hauling",
        "Homing",
        "Sorting",
        "Stashing",
        "Carrying",
        "Stacking",
        "Weighing",
    ]

    static let thinking: [String] = [
        "Vectoring",
        "Tunnelling",
        "Mapping",
        "Pacing",
        "Plotting",
        "Homing",
        "Burrowing",
        "Sifting",
    ]

    static func phrases(for phase: Phase) -> [String] {
        switch phase {
        case .readingPrompt: readingPrompt
        case .readingResults: readingResults
        case .thinking: thinking
        }
    }

    static func initialPhrase(for phase: Phase, seed: Int = Int.random(in: 0..<1024)) -> (phrase: String, index: Int) {
        let list = phrases(for: phase)
        let idx = abs(seed) % list.count
        return (list[idx], idx)
    }

    static func nextPhrase(for phase: Phase, after index: Int) -> (phrase: String, index: Int) {
        let list = phrases(for: phase)
        let idx = (index + 1) % list.count
        return (list[idx], idx)
    }
}

/// Live TTY working line with elapsed seconds. Shows `── ⠋ Working ... ──` while a turn
/// or tool runs, and clears its line completely before approvals, output, or turn end.
final class ChatSpinner: @unchecked Sendable {
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.desertant.cli.chatspinner", qos: .userInteractive)
    private let palette: Palette
    private let enabled: Bool
    private var label: String
    private var rotatingPhase: AntStatusCopy.Phase?
    private var rotatingIndex: Int = 0
    private var lastRotateAt: TimeInterval = 0
    private var onLabelRotate: (@Sendable (String) -> Void)?
    private var tokenCount: Int = 0
    private var queuedCount: Int = 0
    private var draftPreview: String = ""
    private var timer: DispatchSourceTimer?
    private var frameIndex = 0
    private var clockStartedAt: TimeInterval
    private var stepStartedAt: TimeInterval
    private var stopped = false
    private var painted = false

    init(
        label: String,
        palette: Palette,
        quiet: Bool = false,
        startedAt: TimeInterval = Date().timeIntervalSinceReferenceDate,
        initialTokens: Int = 0
    ) {
        self.label = label
        self.palette = palette
        self.enabled = !quiet && Terminal.isTTY(STDERR_FILENO)
        self.clockStartedAt = startedAt
        self.stepStartedAt = Date().timeIntervalSinceReferenceDate
        self.tokenCount = max(0, initialTokens)
    }

    func start() {
        guard enabled else { return }
        lock.lock()
        guard !stopped, timer == nil else { lock.unlock(); return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(90))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
        lock.unlock()
        t.resume()
    }

    func update(label newLabel: String) {
        lock.lock()
        label = newLabel
        rotatingPhase = nil
        onLabelRotate = nil
        lock.unlock()
    }

    /// Switches the spinner into an ant-themed rotating phase and returns the initial phrase
    /// immediately so callers can mirror it into `ChatStatusFile`.
    @discardableResult
    func setRotatingPhase(
        _ phase: AntStatusCopy.Phase,
        initial: (phrase: String, index: Int)? = nil,
        onRotate: (@Sendable (String) -> Void)? = nil
    ) -> String {
        let pick = initial ?? AntStatusCopy.initialPhrase(for: phase)
        lock.lock()
        label = pick.phrase
        rotatingPhase = phase
        rotatingIndex = pick.index
        lastRotateAt = Date().timeIntervalSinceReferenceDate
        onLabelRotate = onRotate
        lock.unlock()
        return pick.phrase
    }

    func setTokenCount(_ count: Int) {
        lock.lock()
        tokenCount = max(0, count)
        lock.unlock()
    }

    func addTokens(_ delta: Int) {
        guard delta > 0 else { return }
        lock.lock()
        tokenCount += delta
        lock.unlock()
    }

    func setQueuedCount(_ count: Int) {
        lock.lock()
        queuedCount = max(0, count)
        let shouldRepaint = !stopped && timer != nil
        lock.unlock()
        if shouldRepaint {
            queue.async { [weak self] in self?.repaintCurrentFrame() }
        }
    }

    func setDraft(_ text: String) {
        lock.lock()
        let changed = draftPreview != text
        draftPreview = text
        let shouldRepaint = changed && !stopped && timer != nil
        lock.unlock()
        if shouldRepaint {
            queue.async { [weak self] in self?.repaintCurrentFrame() }
        }
    }

    /// Temporarily clears the working line so a notice (such as a queued message) can be printed
    /// cleanly above it without losing the running spinner.
    func writeAbove(_ text: String) {
        lock.lock()
        let wasPainted = painted
        if wasPainted {
            Terminal.writeError("\r\u{1B}[2K")
            painted = false
        }
        Terminal.writeError(text)
        lock.unlock()
    }

    /// Stops the spinner and erases its line before the next write.
    /// Returns the elapsed seconds since `start()`.
    @discardableResult
    func stop() -> Double {
        lock.lock()
        let elapsed = max(0, Date().timeIntervalSinceReferenceDate - stepStartedAt)
        if stopped {
            lock.unlock()
            return elapsed
        }
        stopped = true
        rotatingPhase = nil
        onLabelRotate = nil
        let t = timer
        timer = nil
        let didPaint = painted
        painted = false
        if didPaint {
            Terminal.writeError("\r\u{1B}[2K")
        }
        lock.unlock()

        t?.cancel()
        return elapsed
    }

    private func tick() {
        var rotatedCallback: ((@Sendable (String) -> Void), String)? = nil
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        if let phase = rotatingPhase, now - lastRotateAt >= AntStatusCopy.rotationInterval {
            let next = AntStatusCopy.nextPhrase(for: phase, after: rotatingIndex)
            rotatingIndex = next.index
            label = next.phrase
            lastRotateAt = now
            if let cb = onLabelRotate {
                rotatedCallback = (cb, next.phrase)
            }
        }
        let frame = Self.frames[frameIndex % Self.frames.count]
        frameIndex += 1
        let elapsed = now - clockStartedAt
        let currentLabel = label
        let tokens = tokenCount
        let queued = queuedCount
        let draft = draftPreview
        painted = true

        let rendered = ChatChrome.formatWorkingLine(
            frame: frame,
            detail: currentLabel,
            elapsedSeconds: elapsed,
            tokenCount: tokens,
            queuedCount: queued,
            draftPreview: draft,
            maxWidth: max(24, Terminal.columns - 1),
            palette: palette
        )
        Terminal.writeError("\r\u{1B}[2K\(rendered)")
        lock.unlock()

        if let (cb, newLabel) = rotatedCallback {
            cb(newLabel)
        }
    }

    private func repaintCurrentFrame() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        let now = Date().timeIntervalSinceReferenceDate
        let frame = Self.frames[max(0, frameIndex - 1) % Self.frames.count]
        let elapsed = now - clockStartedAt
        let currentLabel = label
        let tokens = tokenCount
        let queued = queuedCount
        let draft = draftPreview
        painted = true

        let rendered = ChatChrome.formatWorkingLine(
            frame: frame,
            detail: currentLabel,
            elapsedSeconds: elapsed,
            tokenCount: tokens,
            queuedCount: queued,
            draftPreview: draft,
            maxWidth: max(24, Terminal.columns - 1),
            palette: palette
        )
        Terminal.writeError("\r\u{1B}[2K\(rendered)")
        lock.unlock()
    }
}

enum ChatChrome {
    /// Formats a token count for the working line matching `([\d.,]+k?)\s*tokens`,
    /// e.g. `412 tokens` or `1.4k tokens`.
    static func formatTokenCount(_ count: Int) -> String {
        let n = max(0, count)
        if n >= 1000 {
            let k = Double(n) / 1000.0
            return k >= 100 ? String(format: "%.0fk tokens", k) : String(format: "%.1fk tokens", k)
        }
        return "\(n) tokens"
    }

    /// Conservative terminal column width for a Unicode scalar (wide CJK/emoji = 2,
    /// combining marks = 0, normal printable = 1) so the working-line draft echo never wraps.
    private static func terminalDisplayWidth(_ text: String) -> Int {
        var width = 0
        for ch in text {
            width += terminalCharWidth(ch)
        }
        return width
    }

    private static func terminalCharWidth(_ ch: Character) -> Int {
        guard let first = ch.unicodeScalars.first else { return 0 }
        let v = first.value
        if v < 0x20 || (v >= 0x7F && v <= 0x9F) { return 0 }
        if ch.unicodeScalars.contains(where: { $0.value == 0xFE0F }) ||
           (v >= 0x1F1E6 && v <= 0x1F1FF) ||
           first.properties.isEmojiPresentation ||
           (v >= 0x1100 && v <= 0x115F) ||
           (v >= 0x2E80 && v <= 0xA4CF) ||
           (v >= 0xAC00 && v <= 0xD7A3) ||
           (v >= 0xF900 && v <= 0xFAFF) ||
           (v >= 0xFE10 && v <= 0xFE6F) ||
           (v >= 0xFF00 && v <= 0xFF60) ||
           (v >= 0xFFE0 && v <= 0xFFE6) ||
           (v >= 0x1F300 && v <= 0x1FAFF) ||
           (v >= 0x20000 && v <= 0x3FFFD) {
            return 2
        }
        return 1
    }

    /// Strips C0/DEL/C1 control scalars and replaces whitespace control chars with spaces.
    private static func sanitizeDraftForWorkingLine(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x0A || v == 0x0D || v == 0x09 {
                out.append(" ")
            } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                continue
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Formats a single-line fixed working indicator (`── ⠋ Working · 12s · 412 tokens ──`)
    /// that never wraps even on narrow 50-column screens.
    static func formatWorkingLine(
        frame: String,
        detail: String?,
        elapsedSeconds: Double,
        tokenCount: Int = 0,
        queuedCount: Int = 0,
        draftPreview: String = "",
        maxWidth: Int = 80,
        palette p: Palette
    ) -> String {
        let secs = formatElapsed(elapsedSeconds, final: false)
        let cleanDraft = sanitizeDraftForWorkingLine(draftPreview)
        if !cleanDraft.isEmpty {
            let queuedTag = queuedCount > 0 ? " · \(queuedCount)q" : ""
            let meta = "\(secs)\(queuedTag)"
            // Fixed overhead: "── " (3) + frame + " " (1) + meta + " · › " (5) + "▏" (1) + " ──" (3)
            let prefixWidth = 13 + terminalDisplayWidth(frame) + terminalDisplayWidth(meta)
            let draftBudget = maxWidth - prefixWidth
            if draftBudget >= 6 {
                let totalCols = terminalDisplayWidth(cleanDraft)
                let shownDraft: String
                if totalCols > draftBudget {
                    let targetCols = max(1, draftBudget - 3)
                    var kept: [Character] = []
                    var cols = 0
                    for ch in cleanDraft.reversed() {
                        let cw = terminalCharWidth(ch)
                        if cols + cw > targetCols { break }
                        kept.append(ch)
                        cols += cw
                    }
                    shownDraft = "..." + String(kept.reversed())
                } else {
                    shownDraft = cleanDraft
                }
                let plain = "── \(frame) \(meta) · › \(shownDraft)▏ ──"
                guard p.enabled else { return plain }
                let rail = p.paint(.hairline, "──")
                return "\(rail) \(p.accent(frame)) \(p.dim(meta)) \(p.faint("·")) \(p.accent("›")) \(shownDraft)\(p.faint("▏")) \(rail)"
            }
        }

        let cleanDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let isGenericThinking = cleanDetail.isEmpty || cleanDetail == "Working" || cleanDetail == "Thinking..."
        let tokensPart = tokenCount > 0 ? formatTokenCount(tokenCount) : nil
        let queuedPart = queuedCount > 0 ? "\(queuedCount) queued" : nil

        // Build plain text candidates from richest to most compact until one fits `maxWidth`.
        var candidates: [String] = []
        if !isGenericThinking {
            var parts = ["Working", cleanDetail, secs]
            if let t = tokensPart { parts.append(t) }
            if let q = queuedPart { parts.append(q) }
            candidates.append("── \(frame) \(parts.joined(separator: " · ")) ──")

            let overhead = 24 + (tokensPart != nil ? 14 : 0) + (queuedPart != nil ? 12 : 0)
            let budget = max(10, maxWidth - overhead)
            if cleanDetail.count > budget {
                let clipped = String(cleanDetail.prefix(max(6, budget - 3))) + "..."
                var shortParts = ["Working", clipped, secs]
                if let t = tokensPart { shortParts.append(t) }
                if let q = queuedPart { shortParts.append(q) }
                candidates.append("── \(frame) \(shortParts.joined(separator: " · ")) ──")
            }
        }
        if let t = tokensPart, let q = queuedPart {
            candidates.append("── \(frame) Working · \(secs) · \(t) · \(q) ──")
        }
        if let t = tokensPart {
            candidates.append("── \(frame) Working · \(secs) · \(t) ──")
            candidates.append("── \(frame) Working · \(t) ──")
        }
        if let q = queuedPart {
            candidates.append("── \(frame) Working · \(secs) · \(q) ──")
            candidates.append("── \(frame) Working · \(q) ──")
        }
        candidates.append("── \(frame) Working · \(secs) ──")
        candidates.append("── \(frame) Working ──")

        let chosen = candidates.first(where: { $0.count <= maxWidth }) ?? "── \(frame) Working ──"
        guard p.enabled else { return chosen }

        // Style the chosen line while preserving the exact visible characters.
        let inner = chosen
            .replacingOccurrences(of: "── \(frame) ", with: "")
            .replacingOccurrences(of: " ──", with: "")
        let rail = p.paint(.hairline, "──")
        return "\(rail) \(p.accent(frame)) \(p.dim(inner)) \(rail)"
    }

    /// Formats elapsed seconds: `14s` while counting, `14.2s` when done, `1m 05s` from 60s.
    static func formatElapsed(_ seconds: Double, final: Bool) -> String {
        let clamped = max(0, seconds)
        if clamped >= 60 {
            let total = Int(clamped.rounded(.down))
            return String(format: "%dm %02ds", total / 60, total % 60)
        }
        if final {
            return String(format: "%.1fs", clamped)
        }
        return "\(Int(clamped.rounded(.down)))s"
    }

    /// Extracts a concise completed status phrase from a live reasoning stream,
    /// ignoring trailing half-written fragments so status updates never jump mid-word.
    static func extractThinkingMilestone(from rawThinking: String, maxChars: Int = 78) -> String? {
        let raw = rawThinking
            .replacingOccurrences(of: "<think>", with: "")
            .replacingOccurrences(of: "</think>", with: "")
            .replacingOccurrences(of: "<|channel>thought", with: "")
            .replacingOccurrences(of: "<channel|>", with: "")
            .replacingOccurrences(of: "<|message_model|><|content_thinking|>", with: "")
            .replacingOccurrences(of: "<|content_thinking|>", with: "")
            .replacingOccurrences(of: "<|end_message|>", with: "")
            .replacingOccurrences(of: "<|start|>assistant to=self<|message|>", with: "")
            .replacingOccurrences(of: " to=self<|message|>", with: "")
            .replacingOccurrences(of: "<|eom|>", with: "")
        guard raw.count >= 16 else { return nil }

        let boundarySet = CharacterSet(charactersIn: ".?!\n")
        guard let lastBoundary = raw.rangeOfCharacter(from: boundarySet, options: .backwards) else {
            return nil
        }
        let settled = String(raw[..<lastBoundary.upperBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard settled.count >= 12 else { return nil }

        let lines = settled
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }
        guard let latestLine = lines.last else { return nil }

        let sentences = latestLine
            .components(separatedBy: CharacterSet(charactersIn: ".?!;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= 12 }
        var phrase = sentences.last ?? latestLine

        let stripPatterns = [
            #"^#{1,6}\s+"#,
            #"^[-*•\d.)\s]+"#,
            #"^(?i)(?:the user (?:asks|wants|provided|is asking)|need (?:to )?(?:maybe )?(?:mention|consider|include|check|verify|explain|clarify|flag|answer|be careful)|let'?s|let me|i (?:should|need to|will|'ll|can)|we (?:can|should|have|need to)|maybe (?:we can|mention|include)|actually,?|also,?|first,?|next,?|now,?|okay,?|so,?)\s*:?\s*"#,
        ]
        for pat in stripPatterns {
            phrase = phrase.replacingOccurrences(of: pat, with: "", options: .regularExpression)
        }
        phrase = phrase
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "\"", with: "'")
            .replacingOccurrences(
                of: #"(?i)\s+\b(?:a|an|the|to|for|with|and|or|of|in|on|at|by|from|that|which|as|is|are|be)$"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard phrase.count >= 10 else { return nil }

        let first = String(phrase.prefix(1)).uppercased()
        phrase = first + String(phrase.dropFirst())
        if phrase.count > maxChars {
            let prefix = String(phrase.prefix(maxChars - 3))
            if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) >= 18 {
                let wordCut = String(prefix[..<lastSpace]).replacingOccurrences(
                    of: #"(?i)\s+\b(?:a|an|the|to|for|with|and|or|of|in|on|at|by|from|that|which|as|is|are|be)$"#,
                    with: "",
                    options: .regularExpression
                )
                phrase = wordCut + "..."
            } else {
                phrase = prefix.trimmingCharacters(in: .whitespaces) + "..."
            }
        }
        return phrase
    }

    static func cardWidth(columns: Int = Terminal.columns) -> Int {
        min(max(24, columns - 4), 84)
    }

    /// Full terminal width (minus 2-column margins on each side) for composer rules,
    /// status bar, and header card so wide terminals never leave half-width rails.
    static func composerWidth(columns: Int = Terminal.columns) -> Int {
        max(24, columns - 4)
    }

    /// Visible character width of a string with ANSI CSI escape sequences removed.
    static func visibleLength(_ s: String) -> Int {
        var count = 0
        var state = 0 // 0 = normal, 1 = saw ESC, 2 = inside CSI
        for scalar in s.unicodeScalars {
            switch state {
            case 0:
                if scalar.value == 0x1B {
                    state = 1
                } else {
                    count += 1
                }
            case 1:
                state = scalar.value == 0x5B ? 2 : 0
            default:
                if scalar.value >= 0x40 && scalar.value <= 0x7E {
                    state = 0
                }
            }
        }
        return count
    }

    /// Formats a boxed header row `  │  <content><pad>  │` aligned to `innerWidth`.
    private static func boxRow(_ content: String, innerWidth: Int, palette p: Palette) -> String {
        let vis = visibleLength(content)
        let pad = max(0, innerWidth - vis)
        let bar = p.paint(.hairline, "│")
        return "  \(bar)  \(content)\(String(repeating: " ", count: pad))  \(bar)\n"
    }

    static func formatContextTokens(_ count: Int) -> String {
        if count >= 1_048_576 && count % 1_048_576 == 0 {
            return "\(count / 1_048_576)M"
        }
        if count >= 1024 {
            return "\(count / 1024)K"
        }
        return "\(count)"
    }

    static func formatContextWindow(_ contextLength: Int, maxContextLength: Int? = nil) -> String {
        let active = formatContextTokens(contextLength)
        if let maxLen = maxContextLength, maxLen > contextLength {
            return "\(active)/\(formatContextTokens(maxLen)) ctx"
        }
        return "\(active) ctx"
    }

    /// Formats a raw SDK `defaultContextNote` as one plain reason sentence that stands cleanly
    /// after a summary such as "Capped at 136K of the model's 1M." or "136K of 1M tokens".
    static func formatContextNote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("Context is "), let colon = text.range(of: ": ") {
            text = String(text[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard !text.isEmpty else { return nil }
        // Translate low-level SDK memory jargon from older core releases into plain language.
        text = text.replacingOccurrences(of: "KV caches", with: "context cache")
        if let regex = try? NSRegularExpression(pattern: #"this GPU's ([0-9.]+[A-Za-z]+) Metal working set"#) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                if match.numberOfRanges >= 2, let swiftRange = Range(match.range, in: text) {
                    let size = ns.substring(with: match.range(at: 1))
                    text.replaceSubrange(swiftRange, with: "the \(size) of available GPU memory")
                }
            }
        }
        text = text.replacingOccurrences(of: "Metal working set", with: "available GPU memory")
        // Shorten raw token counts such as "at 1048576 tokens" -> "at 1M tokens".
        if let regex = try? NSRegularExpression(pattern: #"\bat ([0-9]{4,}) tokens\b"#) {
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                if match.numberOfRanges >= 2,
                   let count = Int(ns.substring(with: match.range(at: 1))),
                   count >= 1024, count % 1024 == 0,
                   let swiftRange = Range(match.range, in: text) {
                    text.replaceSubrange(swiftRange, with: "at \(formatContextTokens(count)) tokens")
                }
            }
        }
        if let first = text.first {
            text = first.uppercased() + text.dropFirst()
        }
        if let last = text.last, !".!?".contains(last) {
            text.append(".")
        }
        return text
    }

    static func printSessionHeader(
        loaded: LoadedLLM,
        session: LLMSession,
        toolsEnabled: Bool,
        toolCount: Int,
        workspace: WorkspaceScope? = nil,
        webEnabled: Bool = false,
        autoEdit: Bool = false,
        webAlwaysAllow: Bool = false,
        diffusionOptions: LLMDiffusionOptions?,
        resumedTurnCount: Int,
        sessionName: String? = nil,
        palette p: Palette
    ) {
        printSessionHeader(
            displayName: loaded.displayName,
            edition: loaded.edition,
            backend: session.backend == .cpu ? "CPU" : nil,
            contextLength: session.contextLength,
            maxContextLength: loaded.llm.info.maxPositions > 0 ? loaded.llm.info.maxPositions : nil,
            contextNote: formatContextNote(loaded.llm.defaultContextNote),
            toolsEnabled: toolsEnabled,
            toolCount: toolCount,
            workspace: workspace,
            webEnabled: webEnabled,
            autoEdit: autoEdit,
            webAlwaysAllow: webAlwaysAllow,
            diffusionOptions: diffusionOptions,
            resumedTurnCount: resumedTurnCount,
            sessionName: sessionName,
            serverURL: nil,
            palette: p
        )
    }

    static func printSessionHeader(
        displayName: String,
        edition: LLMEdition,
        backend: String?,
        contextLength: Int,
        maxContextLength: Int? = nil,
        contextNote: String? = nil,
        toolsEnabled: Bool,
        toolCount: Int,
        workspace: WorkspaceScope? = nil,
        webEnabled: Bool = false,
        autoEdit: Bool = false,
        webAlwaysAllow: Bool = false,
        diffusionOptions: LLMDiffusionOptions?,
        resumedTurnCount: Int,
        sessionName: String? = nil,
        serverURL: String? = nil,
        palette p: Palette
    ) {
        let width = composerWidth()
        let edBadge = edition == .desertAntSilver
            ? p.silverBadge()
            : p.editionLabel(edition.shortLabel)
        let backendSuffix = backend.map { " · \($0)" } ?? ""
        let machine = LLMMemory.hardwareSummary()
            .replacingOccurrences(of: "  ·  ", with: " · ") + backendSuffix
        let ctxK = formatContextWindow(contextLength, maxContextLength: maxContextLength)

        var metaParts: [String] = []
        if let serverURL, !serverURL.isEmpty {
            let shortURL = serverURL
                .replacingOccurrences(of: "https://", with: "")
                .replacingOccurrences(of: "http://", with: "")
            metaParts.append("server \(shortURL)")
        } else {
            metaParts.append(machine)
        }
        metaParts.append(ctxK)
        if let diff = diffusionOptions {
            metaParts.append("diffusion \(diff.canvasLength)")
        }
        if let ws = workspace {
            var wsTag = "\(ws.displayName) (\(ws.modeLabel))"
            if let git = WorkspaceGit.repoSummary(in: ws) {
                let dirty = git.dirtyCount > 0 ? "*\(git.dirtyCount)" : ""
                wsTag += " · \(git.branch)\(dirty)"
            }
            metaParts.append(wsTag)
        }
        if toolsEnabled {
            metaParts.append("\(toolCount) tools")
        }
        if autoEdit {
            metaParts.append("auto-edit")
        }
        if webEnabled {
            metaParts.append(webAlwaysAllow ? "web auto" : "web on")
        }
        let metaLine = metaParts.joined(separator: " · ")

        if !p.enabled || width < 40 {
            Terminal.writeError("\n  \(displayName) (\(edition.shortLabel)) · \(metaLine)\n")
            if let note = contextNote, !note.isEmpty {
                Terminal.writeError("  \(note)\n")
            }
            if let name = sessionName, !name.isEmpty {
                Terminal.writeError("  Session: \(name)\n")
            }
            if resumedTurnCount > 0 {
                Terminal.writeError("  Resumed \(resumedTurnCount) \(resumedTurnCount == 1 ? "turn" : "turns").\n")
            }
            Terminal.writeError("\n")
            return
        }

        // Inner content area between `  │  ` and `  │`
        let innerWidth = max(32, width - 6)
        let hRule = String(repeating: "─", count: innerWidth + 4)
        let topBorder = "  " + p.paint(.hairline, "╭\(hRule)╮") + "\n"
        let botBorder = "  " + p.paint(.hairline, "╰\(hRule)╯") + "\n"

        let brandLeft = "\(p.mark(Brand.mark)) \(p.wordmark(Brand.name))"
        let modelRight = "\(p.model(displayName))  \(edBadge)"
        let row1: String
        if visibleLength(brandLeft) + visibleLength(modelRight) + 2 <= innerWidth {
            let titleGap = max(2, innerWidth - visibleLength(brandLeft) - visibleLength(modelRight))
            row1 = brandLeft + String(repeating: " ", count: titleGap) + modelRight
        } else {
            row1 = modelRight
        }

        let clippedMeta = metaLine.count > innerWidth - 2
            ? String(metaLine.prefix(max(12, innerWidth - 5))) + "..."
            : metaLine
        let row2 = "  " + p.dim(clippedMeta)

        Terminal.writeError("\n")
        Terminal.writeError(topBorder)
        Terminal.writeError(boxRow(row1, innerWidth: innerWidth, palette: p))
        Terminal.writeError(boxRow(row2, innerWidth: innerWidth, palette: p))
        Terminal.writeError(botBorder)

        if let note = contextNote, !note.isEmpty {
            let wrapWidth = max(32, width - 4)
            for line in wrapPlainText(note, width: wrapWidth) {
                Terminal.writeError("  \(p.faint(line))\n")
            }
            if (sessionName != nil && !sessionName!.isEmpty) || resumedTurnCount > 0 {
                Terminal.writeError("\n")
            }
        }
        if let name = sessionName, !name.isEmpty {
            Terminal.writeError("  \(p.faint("Session:")) \(p.dim(name))\n")
        }
        if resumedTurnCount > 0 {
            Terminal.writeError("  \(p.ok("↺")) \(p.dim("Resumed \(resumedTurnCount) \(resumedTurnCount == 1 ? "turn" : "turns") from previous session."))\n")
        }
        Terminal.writeError("\n")
    }

    static func userPrompt(palette p: Palette) -> String {
        p.enabled ? "  \(p.model("❯")) " : "> "
    }

    static func continuationPrompt(palette p: Palette) -> String {
        p.enabled ? "  \(p.faint("·")) " : "  "
    }

    /// Formats the single-line composer status bar so it never wraps even at narrow ~50-column widths.
    /// Drops right-hand shortcuts first, then `web`, then the folder name before dropping model or context.
    static func formatStatusLine(
        displayName: String,
        editionLabel: String,
        workspaceLabel: String?,
        webEnabled: Bool,
        autoEdit: Bool = false,
        mode: HarnessMode = .ask,
        webAlwaysAllow: Bool = false,
        position: Int,
        contextLength: Int,
        width: Int,
        palette p: Palette
    ) -> String {
        let posK = formatCompactCount(position)
        let ctxK = formatCompactCount(contextLength)
        let ctxPart = "\(posK)/\(ctxK) ctx"
        let highContext = contextLength > 0 && Double(position) / Double(contextLength) >= 0.75
        let modelWithEdition = "\(displayName) (\(editionLabel))"
        let rightRaw = "Shift+Tab mode · /help"
        let webTag = webAlwaysAllow ? "web auto" : "web"

        func styleParts(_ parts: [String]) -> String {
            guard p.enabled else { return parts.joined(separator: " · ") }
            let sep = p.faint(" · ")
            return parts.map { part -> String in
                if part == "auto-edit" { return p.warn(part) }
                if part == "plan" { return p.accent(part) }
                if part == ctxPart && highContext { return p.warn(part) }
                return p.faint(part)
            }.joined(separator: sep)
        }

        var fullParts = [modelWithEdition]
        if let ws = workspaceLabel, !ws.isEmpty { fullParts.append(ws) }
        if mode == .plan {
            fullParts.append("plan")
        } else if autoEdit || mode == .autoEdit {
            fullParts.append("auto-edit")
        }
        if webEnabled { fullParts.append(webTag) }
        fullParts.append(ctxPart)
        let fullLeft = fullParts.joined(separator: " · ")

        // 1. Full left + right shortcuts
        let gap = width - fullLeft.count - rightRaw.count
        if gap >= 2 {
            return "  \(styleParts(fullParts))\(String(repeating: " ", count: gap))\(p.faint(rightRaw))"
        }

        // 2. Full left without right shortcuts
        if fullLeft.count <= width {
            return "  \(styleParts(fullParts))"
        }

        // 3. Drop `web` / `auto-edit` / `plan` tags if present
        if webEnabled || autoEdit || mode == .plan || mode == .autoEdit {
            var withoutTags = [modelWithEdition]
            if let ws = workspaceLabel, !ws.isEmpty { withoutTags.append(ws) }
            withoutTags.append(ctxPart)
            let s = withoutTags.joined(separator: " · ")
            if s.count <= width {
                return "  \(styleParts(withoutTags))"
            }
        }

        // 4. Drop folder before model and context (fits ~50-column phones cleanly)
        let modelAndCtx = "\(modelWithEdition) · \(ctxPart)"
        if modelAndCtx.count <= width {
            return "  \(styleParts([modelWithEdition, ctxPart]))"
        }

        // 5. Drop edition badge while preserving model + context
        let bareModelAndCtx = "\(displayName) · \(ctxPart)"
        if bareModelAndCtx.count <= width {
            return "  \(p.faint(bareModelAndCtx))"
        }

        // 6. Extreme narrow width: clip model name while preserving context
        let suffix = " · \(ctxPart)"
        if width > suffix.count + 4 {
            let maxModel = width - suffix.count - 3
            let clipped = String(displayName.prefix(max(1, maxModel))) + "..." + suffix
            return "  \(p.faint(clipped))"
        }
        return "  \(p.faint(String(bareModelAndCtx.prefix(max(8, width)))))"
    }

    static func composerChrome(
        loaded: LoadedLLM,
        session: LLMSession,
        workspace: WorkspaceScope?,
        webEnabled: Bool,
        palette p: Palette
    ) -> LineEditor.ComposerChrome? {
        composerChrome(
            displayName: loaded.displayName,
            editionLabel: loaded.edition.shortLabel,
            position: session.position,
            contextLength: session.contextLength,
            workspace: workspace,
            webEnabled: webEnabled,
            palette: p
        )
    }

    static func composerChrome(
        displayName: String,
        editionLabel: String,
        position: Int,
        contextLength: Int,
        workspace: WorkspaceScope?,
        webEnabled: Bool,
        autoEdit: Bool = false,
        mode: HarnessMode = .ask,
        webAlwaysAllow: Bool = false,
        skills: [SkillRegistry.Skill] = SkillRegistry.builtIn,
        palette p: Palette
    ) -> LineEditor.ComposerChrome? {
        guard p.enabled else { return nil }
        let width = composerWidth()
        let rule = "  " + p.rule(width)
        let wsLabel: String? = workspace.map { ws in
            var s = "\(ws.displayName) (\(ws.modeLabel))"
            if let git = WorkspaceGit.repoSummary(in: ws) {
                let dirty = git.dirtyCount > 0 ? "*\(git.dirtyCount)" : ""
                s += " · \(git.branch)\(dirty)"
            }
            return s
        }
        let statusLine = formatStatusLine(
            displayName: displayName,
            editionLabel: editionLabel,
            workspaceLabel: wsLabel,
            webEnabled: webEnabled,
            autoEdit: autoEdit,
            mode: mode,
            webAlwaysAllow: webAlwaysAllow,
            position: position,
            contextLength: contextLength,
            width: width,
            palette: p
        )
        let rawPlaceholder = workspace != nil
            ? "Message \(displayName), @ for files, or / for commands..."
            : "Message \(displayName), or / for commands..."
        let maxPlaceholder = max(12, width - 6)
        let placeholderText = rawPlaceholder.count > maxPlaceholder
            ? String(rawPlaceholder.prefix(maxPlaceholder - 3)) + "..."
            : rawPlaceholder
        let mentionClosure: (@Sendable (String) -> [LineEditor.MentionChoice])?
        if let ws = workspace {
            // Snapshot workspace file list once per composer prompt so typing `@` filters
            // purely in memory without spawning git subprocesses on every keystroke.
            let cachedFiles = (try? ws.listFilesDetailed(limit: 400))?.entries ?? []
            mentionClosure = { query in
                MentionResolver.suggest(query: query, in: ws, cachedFiles: cachedFiles, limit: 5).map {
                    LineEditor.MentionChoice(insert: $0.insertText, detail: $0.detail)
                }
            }
        } else {
            mentionClosure = nil
        }

        return LineEditor.ComposerChrome(
            topRule: rule,
            bottomRule: rule,
            statusLine: statusLine,
            placeholder: p.faint(placeholderText),
            slashCommands: ChatSlashCommands.composerItems(skills: skills),
            mentionProvider: mentionClosure,
            submittedPrefix: "  \(p.dim("❯")) ",
            maxWidth: width
        )
    }

    /// Formats latency cleanly: `420ms` under 1s, `2.7s` from 1s upward.
    static func formatLatency(_ ms: Double) -> String {
        if ms >= 1000.0 {
            return String(format: "%.1fs", ms / 1000.0)
        }
        return String(format: "%.0fms", ms)
    }

    /// Prints a quiet single-line summary when hidden reasoning took noticeable time.
    static func printThoughtSummary(seconds: Double, palette p: Palette) {
        guard seconds >= 0.25 else { return }
        let label = "Thought for \(formatElapsed(seconds, final: true))"
        Terminal.writeError("  \(p.faint("◇ \(label)"))\n")
    }

    /// Formats a concise one-line argument summary for a tool call header.
    static func formatToolArgs(_ args: ToolJSONValue, maxChars: Int = 52) -> String {
        switch args {
        case .object(let dict):
            let pairs = dict.sorted { $0.key < $1.key }.prefix(2).map { key, val -> String in
                let raw: String
                switch val {
                case .string(let s):
                    let oneLine = s.replacingOccurrences(of: "\n", with: " ")
                    let clipped = oneLine.count > 36 ? String(oneLine.prefix(36)) + "..." : oneLine
                    raw = "\"\(clipped)\""
                default:
                    raw = val.toCompactJSONString()
                }
                return "\(key)=\(raw)"
            }
            let joined = pairs.joined(separator: ", ")
            return joined.count > maxChars ? String(joined.prefix(maxChars)) + "..." : joined
        default:
            let s = args.toCompactJSONString()
            return s.count > maxChars ? String(s.prefix(maxChars)) + "..." : s
        }
    }

    static func printToolCall(call: ParsedToolCall? = nil, result: ToolExecutionResult, palette p: Palette) {
        let icon = result.isError ? p.err("✗") : p.ok("●")
        let name = p.model(result.specialistID)
        let argPreview = call.map { formatToolArgs($0.arguments) } ?? ""
        let callSig = argPreview.isEmpty ? name : "\(name)\(p.faint("(\(argPreview))"))"
        let ms = result.elapsedMs >= 1000
            ? String(format: "%.1fs", result.elapsedMs / 1000.0)
            : String(format: "%.0fms", result.elapsedMs)
        let detail = result.isError ? p.err(result.summary) : p.dim(result.summary)
        Terminal.writeError("  \(icon) \(callSig)  \(p.faint(ms))\n")
        Terminal.writeError("    \(p.faint("└")) \(detail)\n")
    }

    static func printToolCall(_ result: ToolExecutionResult, palette p: Palette) {
        printToolCall(call: nil, result: result, palette: p)
    }

    static func printTurnStats(
        metrics: LLMGenerationMetrics,
        session: LLMSession? = nil,
        palette p: Palette
    ) {
        let speed = String(format: "%.1f tok/s", metrics.decodeTokPerSec)
        let ttft = formatLatency(metrics.ttftMs)

        var parts = [
            p.dim(speed),
            p.faint("\(metrics.generatedTokens) tok"),
            p.faint("\(ttft) ttft"),
        ]
        if metrics.dirtyMemoryBytes > 0 {
            parts.append(p.faint(LLMMemory.formatBytes(metrics.dirtyMemoryBytes)))
        }
        if let tpf = metrics.tokensPerForward, let steps = metrics.denoisingSteps {
            parts.insert(p.dim(String(format: "%.1f tok/fwd · %d steps", tpf, steps)), at: 1)
        }
        Terminal.writeError("\n  \(parts.joined(separator: p.faint(" · ")))\n\n")
    }

    static func wrapPlainText(_ text: String, width: Int) -> [String] {
        let limit = max(16, width)
        var lines: [String] = []
        for paragraph in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let words = paragraph.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else {
                lines.append("")
                continue
            }
            var current = words[0]
            for word in words.dropFirst() {
                if current.count + 1 + word.count <= limit {
                    current += " " + word
                } else {
                    lines.append(current)
                    current = word
                }
            }
            lines.append(current)
        }
        return lines
    }

    static func formatCompactCount(_ n: Int) -> String {
        if n >= 1_048_576 {
            let m = Double(n) / 1_048_576.0
            return m == floor(m) ? String(format: "%.0fM", m) : String(format: "%.1fM", m)
        }
        if n >= 1024 {
            let k = Double(n) / 1024.0
            return k >= 10 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        }
        return "\(n)"
    }
}
