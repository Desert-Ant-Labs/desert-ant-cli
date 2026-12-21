import Foundation
import LLM

/// Live TTY spinner with elapsed seconds. Prints nothing when quiet or not on a TTY.
final class ChatSpinner: @unchecked Sendable {
    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.desertant.cli.chatspinner", qos: .userInteractive)
    private let palette: Palette
    private let enabled: Bool
    private var label: String
    private var timer: DispatchSourceTimer?
    private var frameIndex = 0
    private var startedAt = Date().timeIntervalSinceReferenceDate
    private var stopped = false
    private var painted = false

    init(label: String, palette: Palette, quiet: Bool = false) {
        self.label = label
        self.palette = palette
        self.enabled = !quiet && palette.enabled && Terminal.isTTY(STDERR_FILENO)
    }

    func start() {
        guard enabled else { return }
        lock.lock()
        guard !stopped, timer == nil else { lock.unlock(); return }
        startedAt = Date().timeIntervalSinceReferenceDate
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + .milliseconds(80), repeating: .milliseconds(90))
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
        lock.unlock()
    }

    /// Stops the spinner and erases its line before the next write.
    /// Returns the elapsed seconds since `start()`.
    @discardableResult
    func stop() -> Double {
        lock.lock()
        let elapsed = max(0, Date().timeIntervalSinceReferenceDate - startedAt)
        if stopped {
            lock.unlock()
            return elapsed
        }
        stopped = true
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
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        let frame = Self.frames[frameIndex % Self.frames.count]
        frameIndex += 1
        let elapsed = Date().timeIntervalSinceReferenceDate - startedAt
        let currentLabel = label
        painted = true

        let secs = ChatChrome.formatElapsed(elapsed, final: false)
        let line: String
        if let dotRange = currentLabel.range(of: " · ") {
            let head = String(currentLabel[..<dotRange.lowerBound])
            let detail = String(currentLabel[dotRange.upperBound...])
            line = "\r\u{1B}[2K  \(palette.accent(frame)) \(palette.dim(head)) \(palette.faint(secs)) \(palette.faint("· " + detail))"
        } else {
            line = "\r\u{1B}[2K  \(palette.accent(frame)) \(palette.dim(currentLabel)) \(palette.faint(secs))"
        }
        Terminal.writeError(line)
    }
}

enum ChatChrome {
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
    static func cardWidth() -> Int {
        min(max(62, Terminal.columns - 4), 84)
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

    static func printSessionHeader(
        loaded: LoadedLLM,
        session: LLMSession,
        toolsEnabled: Bool,
        toolCount: Int,
        workspace: WorkspaceScope? = nil,
        webEnabled: Bool = false,
        diffusionOptions: LLMDiffusionOptions?,
        resumedTurnCount: Int,
        palette p: Palette
    ) {
        let width = cardWidth()
        let edBadge = loaded.edition == .desertAntSilver
            ? p.silverBadge()
            : p.editionLabel(loaded.edition.shortLabel)
        let cpuSuffix = session.backend == .cpu ? " · CPU" : ""
        let machine = LLMMemory.hardwareSummary()
            .replacingOccurrences(of: "  ·  ", with: " · ") + cpuSuffix
        let ctxK = session.contextLength >= 1024 ? "\(session.contextLength / 1024)K ctx" : "\(session.contextLength) ctx"

        var metaParts: [String] = [machine, ctxK]
        if let diff = diffusionOptions {
            metaParts.append("diffusion \(diff.canvasLength)")
        }
        if let ws = workspace {
            metaParts.append("\(ws.displayName) (\(ws.modeLabel))")
        }
        if toolsEnabled {
            metaParts.append("\(toolCount) tools")
        }
        if webEnabled {
            metaParts.append("web on")
        }
        let metaLine = metaParts.joined(separator: " · ")

        if !p.enabled {
            Terminal.writeError("\n  \(loaded.displayName) (\(loaded.edition.shortLabel)) · \(metaLine)\n")
            if resumedTurnCount > 0 {
                Terminal.writeError("  Resumed \(resumedTurnCount) \(resumedTurnCount == 1 ? "turn" : "turns").\n")
            }
            Terminal.writeError("\n")
            return
        }

        // Inner content area between `  │  ` and `  │`
        let innerWidth = max(48, width - 6)
        let hRule = String(repeating: "─", count: innerWidth + 4)
        let topBorder = "  " + p.paint(.hairline, "╭\(hRule)╮") + "\n"
        let botBorder = "  " + p.paint(.hairline, "╰\(hRule)╯") + "\n"

        let brandLeft = "\(p.mark(Brand.mark)) \(p.wordmark(Brand.name))"
        let modelRight = "\(p.model(loaded.displayName))  \(edBadge)"
        let titleGap = max(2, innerWidth - visibleLength(brandLeft) - visibleLength(modelRight))
        let row1 = brandLeft + String(repeating: " ", count: titleGap) + modelRight

        let clippedMeta = metaLine.count > innerWidth - 2
            ? String(metaLine.prefix(max(12, innerWidth - 5))) + "..."
            : metaLine
        let row2 = "  " + p.dim(clippedMeta)

        Terminal.writeError("\n")
        Terminal.writeError(topBorder)
        Terminal.writeError(boxRow(row1, innerWidth: innerWidth, palette: p))
        Terminal.writeError(boxRow(row2, innerWidth: innerWidth, palette: p))
        Terminal.writeError(botBorder)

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

    static func composerChrome(
        loaded: LoadedLLM,
        session: LLMSession,
        workspace: WorkspaceScope?,
        webEnabled: Bool,
        palette p: Palette
    ) -> LineEditor.ComposerChrome? {
        guard p.enabled else { return nil }
        let width = cardWidth()
        let rule = "  " + p.rule(width)

        let posK = formatCompactCount(session.position)
        let ctxK = formatCompactCount(session.contextLength)
        var leftParts = ["\(loaded.displayName) (\(loaded.edition.shortLabel))"]
        if let ws = workspace {
            leftParts.append("\(ws.displayName) (\(ws.modeLabel))")
        }
        if webEnabled {
            leftParts.append("web")
        }
        leftParts.append("\(posK)/\(ctxK) ctx")
        let leftRaw = leftParts.joined(separator: " · ")
        let rightRaw = "/help · /model · /edition"
        let gap = width - leftRaw.count - rightRaw.count
        let statusLine: String
        if gap >= 2 {
            statusLine = "  \(p.faint(leftRaw))\(String(repeating: " ", count: gap))\(p.faint(rightRaw))"
        } else {
            let trimmed = leftRaw.count > width ? String(leftRaw.prefix(max(12, width - 3))) + "..." : leftRaw
            statusLine = "  \(p.faint(trimmed))"
        }

        return LineEditor.ComposerChrome(
            topRule: rule,
            bottomRule: rule,
            statusLine: statusLine,
            placeholder: p.faint("Message \(loaded.displayName), or / for commands..."),
            slashCommands: [
                ("/model", "switch model (:silver or :standard)"),
                ("/edition", "switch Silver (faster) or Standard (4-bit)"),
                ("/tools", "toggle local specialist tools"),
                ("/web", "toggle per-URL web browsing"),
                ("/dir", "set or detach working folder"),
                ("/lock", "lock lines or a heading in a file"),
                ("/locks", "list locked lines"),
                ("/diff", "show edits made in this workspace"),
                ("/history", "list saved on-disk file backups"),
                ("/revert", "undo the last file edit"),
                ("/agents", "view or create workspace AGENTS.md"),
                ("/think", "toggle reasoning display (on|off)"),
                ("/max-tokens", "set reply token limit or auto"),
                ("/retry", "regenerate the last reply"),
                ("/undo", "drop the last turn"),
                ("/copy", "copy last reply or code block"),
                ("/clear", "reset conversation and context"),
                ("/help", "show all slash commands"),
                ("/exit", "leave chat"),
            ],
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
        session: LLMSession,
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

    static func formatCompactCount(_ n: Int) -> String {
        if n >= 1024 {
            let k = Double(n) / 1024.0
            return k >= 10 ? String(format: "%.0fK", k) : String(format: "%.1fK", k)
        }
        return "\(n)"
    }
}
