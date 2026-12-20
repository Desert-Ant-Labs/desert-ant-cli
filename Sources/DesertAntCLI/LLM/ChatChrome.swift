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
        min(max(62, Terminal.columns - 4), 92)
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
        let machine = LLMMemory.hardwareSummary() + cpuSuffix
        let ctxK = session.contextLength >= 1024 ? "\(session.contextLength / 1024)K ctx" : "\(session.contextLength) ctx"

        var pills: [String] = [p.dim(machine), p.dim(ctxK)]
        if let diff = diffusionOptions {
            pills.append(p.accent("diffusion · \(diff.canvasLength) canvas · H=\(String(format: "%.2f", diff.entropyBound))"))
        }
        if let ws = workspace {
            pills.append(p.accent("folder: \(ws.displayName) (\(ws.modeLabel))"))
        }
        if toolsEnabled {
            pills.append(p.accent("tools: \(toolCount) local"))
        }
        if webEnabled {
            pills.append(p.accent("web: asks first"))
        }

        Terminal.writeError("\n")
        if p.enabled {
            Terminal.writeError("  \(p.mark(Brand.mark)) \(p.wordmark(Brand.name))  \(p.faint(Brand.line))\n\n")
        }
        Terminal.writeError("  \(p.model(loaded.displayName))  \(edBadge)\n")
        Terminal.writeError("  \(pills.joined(separator: p.faint("  ·  ")))\n")
        Terminal.writeError("  \(p.rule(width - 2))\n")

        var tips = ["/model switch", "/tools local specialists", "/code SDK", "/file attach", "/help all"]
        if loaded.llm.info.isDiffusion {
            tips.insert("/preset fast|balanced|quality", at: 1)
        }
        Terminal.writeError("  \(p.faint(tips.joined(separator: "  ·  ")))\n")
        if resumedTurnCount > 0 {
            Terminal.writeError("  \(p.ok("↺")) \(p.dim("Resumed \(resumedTurnCount) \(resumedTurnCount == 1 ? "turn" : "turns") from previous session."))\n")
        }
        Terminal.writeError("\n")
    }

    static func userPrompt(palette p: Palette) -> String {
        p.enabled ? "  \(p.model("›")) " : "> "
    }

    static func continuationPrompt(palette p: Palette) -> String {
        p.enabled ? "  \(p.faint("·")) " : "  "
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
        let ttft = String(format: "%.0fms", metrics.ttftMs)
        let posK = formatCompactCount(session.position)
        let ctxK = formatCompactCount(session.contextLength)

        var parts = [
            p.accent(speed),
            p.dim("\(metrics.generatedTokens) tok"),
            p.dim("\(ttft) ttft"),
            p.faint("\(posK)/\(ctxK) ctx"),
        ]
        if metrics.dirtyMemoryBytes > 0 {
            parts.append(p.faint(LLMMemory.formatBytes(metrics.dirtyMemoryBytes)))
        }
        if let tpf = metrics.tokensPerForward, let steps = metrics.denoisingSteps {
            parts.insert(p.model(String(format: "%.1f tok/fwd · %d steps", tpf, steps)), at: 1)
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
