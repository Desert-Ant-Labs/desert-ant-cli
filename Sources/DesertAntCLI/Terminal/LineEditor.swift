import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Interactive terminal line editor with arrow-key cursor editing, persistent history,
/// bracketed paste (so pasted multi-line code stays in one message), and `\` / `"""` multi-line input.
final class LineEditor {
    struct MentionChoice: Sendable {
        let insert: String
        let detail: String
    }

    struct ComposerChrome: Sendable {
        let topRule: String
        let bottomRule: String
        let statusLine: String
        let placeholder: String
        let slashCommands: [(name: String, hint: String)]
        let mentionProvider: (@Sendable (String) -> [MentionChoice])?
        let submittedPrefix: String
        let maxWidth: Int

        init(
            topRule: String,
            bottomRule: String,
            statusLine: String,
            placeholder: String,
            slashCommands: [(name: String, hint: String)],
            mentionProvider: (@Sendable (String) -> [MentionChoice])? = nil,
            submittedPrefix: String,
            maxWidth: Int
        ) {
            self.topRule = topRule
            self.bottomRule = bottomRule
            self.statusLine = statusLine
            self.placeholder = placeholder
            self.slashCommands = slashCommands
            self.mentionProvider = mentionProvider
            self.submittedPrefix = submittedPrefix
            self.maxWidth = maxWidth
        }
    }

    enum Result: Equatable {
        case line(String)
        case cycleMode(draft: String) // Shift+Tab cycles Plan / Ask / Auto-edit while keeping draft text
        case backgroundCheckReady(draft: String, lastKeypressAt: Double?) // Background check finished or pending correction is now safe to prompt
        case cancelBackgroundCheck(draft: String) // Bare Esc pressed while a background check or pending correction is active
        case startedMessage(draft: String) // The next message is being typed while a background check runs
        case interrupted(wasEmpty: Bool) // Ctrl-C on current prompt line
        case eof         // Ctrl-D on empty line or closed stdin
    }

    /// Long enough to be a message, and not a command such as `/check`.
    static func isMessageStart(_ chars: [Character]) -> Bool {
        chars.count >= 6 && chars.first != "/"
    }

    /// Discards unread bytes buffered on stdin right before an Ask-mode approval prompt so
    /// keystrokes typed while a background check finished can never approve a diff unseen.
    static func flushPendingInput() {
        #if !os(Windows)
        if Terminal.isTTY(STDIN_FILENO) {
            _ = tcflush(STDIN_FILENO, TCIFLUSH)
        }
        #endif
    }

    /// Tracks consecutive Ctrl-C presses on an empty prompt so double Ctrl-C exits chat cleanly
    /// while Ctrl-C on non-empty input only clears the current line.
    struct InterruptExitTracker {
        let windowSeconds: Double
        private var lastEmptyInterruptAt: Double?

        init(windowSeconds: Double = 2.0) {
            self.windowSeconds = windowSeconds
        }

        mutating func reset() {
            lastEmptyInterruptAt = nil
        }

        mutating func recordInterrupt(wasEmpty: Bool, now: Double = Date().timeIntervalSinceReferenceDate) -> Bool {
            guard wasEmpty else {
                lastEmptyInterruptAt = nil
                return false
            }
            if let prev = lastEmptyInterruptAt, (now - prev) <= windowSeconds {
                lastEmptyInterruptAt = nil
                return true
            }
            lastEmptyInterruptAt = now
            return false
        }
    }

    private var history: [String] = []
    private let historyPath: String?
    private let maxHistory: Int

    init(historyPath: String? = LineEditor.defaultHistoryPath(), maxHistory: Int = 200) {
        self.historyPath = historyPath
        self.maxHistory = maxHistory
        loadHistory()
    }

    static func defaultHistoryPath() -> String {
        let dir = (userHomeDirectory() as NSString).appendingPathComponent(".cache/desert-ant-cli")
        return (dir as NSString).appendingPathComponent("chat_history")
    }

    func appendHistory(_ entry: String) {
        let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if history.last == trimmed { return }
        history.append(trimmed)
        if history.count > maxHistory {
            history.removeFirst(history.count - maxHistory)
        }
        saveHistory()
    }

    func readInput(
        prompt: String,
        continuationPrompt: String = "  ",
        chrome: ComposerChrome? = nil,
        initialText: String = "",
        initialLastKeypressAt: Double? = nil,
        backgroundStatusLine: String? = nil,
        pollBackgroundReady: (() -> Bool)? = nil,
        hasActiveBackgroundCheck: Bool = false,
        hasPendingCorrection: Bool = false
    ) -> Result {
        #if os(Windows)
        return readFallback(prompt: prompt, continuationPrompt: continuationPrompt)
        #else
        guard Terminal.isTTY(STDIN_FILENO), Terminal.isTTY(STDOUT_FILENO) else {
            return readFallback(prompt: prompt, continuationPrompt: continuationPrompt)
        }
        return readInteractiveMultiline(
            prompt: prompt,
            continuationPrompt: continuationPrompt,
            chrome: chrome,
            initialText: initialText,
            initialLastKeypressAt: initialLastKeypressAt,
            backgroundStatusLine: backgroundStatusLine,
            pollBackgroundReady: pollBackgroundReady,
            hasActiveBackgroundCheck: hasActiveBackgroundCheck,
            hasPendingCorrection: hasPendingCorrection
        )
        #endif
    }

    private func readFallback(prompt: String, continuationPrompt: String) -> Result {
        // Piped input needs no prompt, and a prompt on stdout would mix into the replies
        // a script reads, so it goes to stderr and only for a person at a terminal.
        let showPrompt = Terminal.isTTY(STDIN_FILENO)
        func writeRaw(_ text: String) {
            if showPrompt { Terminal.writeError(text) }
        }
        writeRaw(prompt)
        guard var first = readLine() else { return .eof }
        if first.trimmingCharacters(in: .whitespaces) == "\"\"\"" {
            var lines: [String] = []
            while true {
                writeRaw(continuationPrompt)
                guard let next = readLine() else { break }
                if next.trimmingCharacters(in: .whitespaces) == "\"\"\"" { break }
                lines.append(next)
            }
            return .line(lines.joined(separator: "\n"))
        }
        while first.hasSuffix("\\") {
            first.removeLast()
            writeRaw(continuationPrompt)
            guard let next = readLine() else { break }
            first += "\n" + next
        }
        return .line(first)
    }

    #if !os(Windows)
    private func readInteractiveMultiline(
        prompt: String,
        continuationPrompt: String,
        chrome: ComposerChrome?,
        initialText: String = "",
        initialLastKeypressAt: Double? = nil,
        backgroundStatusLine: String? = nil,
        pollBackgroundReady: (() -> Bool)? = nil,
        hasActiveBackgroundCheck: Bool = false,
        hasPendingCorrection: Bool = false
    ) -> Result {
        switch readSingleRawLine(
            prompt: prompt,
            chrome: chrome,
            initialText: initialText,
            initialLastKeypressAt: initialLastKeypressAt,
            backgroundStatusLine: backgroundStatusLine,
            pollBackgroundReady: pollBackgroundReady,
            hasActiveBackgroundCheck: hasActiveBackgroundCheck,
            hasPendingCorrection: hasPendingCorrection
        ) {
        case .eof:
            return .eof
        case .cycleMode(let draft):
            return .cycleMode(draft: draft)
        case .backgroundCheckReady(let draft, let lastKeypressAt):
            return .backgroundCheckReady(draft: draft, lastKeypressAt: lastKeypressAt)
        case .cancelBackgroundCheck(let draft):
            return .cancelBackgroundCheck(draft: draft)
        case .startedMessage(let draft):
            return .startedMessage(draft: draft)
        case .interrupted(let wasEmpty):
            return .interrupted(wasEmpty: wasEmpty)
        case .line(var text):
            if text.trimmingCharacters(in: .whitespaces) == "\"\"\"" {
                var blocks: [String] = []
                var contDraft = ""
                while true {
                    switch readSingleRawLine(prompt: continuationPrompt, chrome: nil, initialText: contDraft) {
                    case .eof:
                        return .line(blocks.joined(separator: "\n"))
                    case .cycleMode(let draft):
                        contDraft = draft
                        continue
                    case .backgroundCheckReady(let draft, _), .cancelBackgroundCheck(let draft), .startedMessage(let draft):
                        contDraft = draft
                        continue
                    case .interrupted:
                        return .interrupted(wasEmpty: false)
                    case .line(let next):
                        contDraft = ""
                        if next.trimmingCharacters(in: .whitespaces) == "\"\"\"" {
                            return .line(blocks.joined(separator: "\n"))
                        }
                        blocks.append(next)
                    }
                }
            }
            while text.hasSuffix("\\") {
                text.removeLast()
                var contDraft = ""
                contLoop: while true {
                    switch readSingleRawLine(prompt: continuationPrompt, chrome: nil, initialText: contDraft) {
                    case .eof:
                        return .line(text)
                    case .cycleMode(let draft):
                        contDraft = draft
                        continue contLoop
                    case .backgroundCheckReady(let draft, _), .cancelBackgroundCheck(let draft), .startedMessage(let draft):
                        contDraft = draft
                        continue contLoop
                    case .interrupted:
                        return .interrupted(wasEmpty: false)
                    case .line(let next):
                        text += "\n" + next
                        break contLoop
                    }
                }
            }
            return .line(text)
        }
    }

    private func readSingleRawLine(
        prompt: String,
        chrome: ComposerChrome?,
        initialText: String = "",
        initialLastKeypressAt: Double? = nil,
        backgroundStatusLine: String? = nil,
        pollBackgroundReady: (() -> Bool)? = nil,
        hasActiveBackgroundCheck: Bool = false,
        hasPendingCorrection: Bool = false
    ) -> Result {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else {
            return readFallback(prompt: prompt, continuationPrompt: "  ")
        }

        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutableBytes(of: &raw.c_cc) { bytes in
            bytes[Int(VMIN)] = 1
            bytes[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            return readFallback(prompt: prompt, continuationPrompt: "  ")
        }

        // Enable bracketed paste so pasted multi-line blocks do not submit line-by-line.
        writeRaw("\u{1B}[?2004h")
        defer {
            writeRaw("\u{1B}[?2004l")
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
        }

        var chars: [Character] = Array(initialText)
        var cursor = chars.count
        var lastKeypressAt: Double? = initialLastKeypressAt
        var historyIndex = history.count
        var savedDraft: [Character] = []
        var inPaste = false
        var pasteLastByteWasCR = false
        var pushbackByte: UInt8? = nil
        var previousBelowCount = 0
        var lastMentionQuery: String? = nil
        var lastMentionItems: [MentionChoice] = []

        func popByte(pollBackgroundReady: (() -> Bool)?) -> ReadBytePollOutcome {
            if let b = pushbackByte {
                pushbackByte = nil
                return .byte(b)
            }
            return readNextByte(pollBackgroundReady: pollBackgroundReady)
        }

        func popRawByte() -> UInt8? {
            if let b = pushbackByte {
                pushbackByte = nil
                return b
            }
            return readByte()
        }

        func peekByte(timeoutMs: Int32) -> UInt8? {
            if let b = pushbackByte { return b }
            guard let b = readByteWithTimeout(ms: timeoutMs) else { return nil }
            pushbackByte = b
            return b
        }

        func readUTF8FromInput(firstByte: UInt8) -> Character? {
            let expectedLen: Int
            if firstByte & 0x80 == 0 {
                expectedLen = 1
            } else if firstByte & 0xE0 == 0xC0 {
                expectedLen = 2
            } else if firstByte & 0xF0 == 0xE0 {
                expectedLen = 3
            } else if firstByte & 0xF8 == 0xF0 {
                expectedLen = 4
            } else {
                return nil
            }
            var buf: [UInt8] = [firstByte]
            for _ in 1..<expectedLen {
                guard let next = popRawByte() else { return nil }
                buf.append(next)
            }
            return String(bytes: buf, encoding: .utf8)?.first
        }

        func readEscapeFromInput() -> String? {
            guard let b2 = peekByte(timeoutMs: 25) else { return nil }
            pushbackByte = nil
            var bytes: [UInt8] = [b2]
            if b2 == 0x5B { // CSI '['
                while bytes.count < 16 {
                    guard let next = peekByte(timeoutMs: 25) else { break }
                    pushbackByte = nil
                    bytes.append(next)
                    if next >= 0x40 && next <= 0x7E { break }
                }
            } else if b2 == 0x4F { // SS3 'O'
                if let next = peekByte(timeoutMs: 25) {
                    pushbackByte = nil
                    bytes.append(next)
                }
            }
            return String(bytes: bytes, encoding: .utf8)
        }

        let promptVisibleCols = ChatChrome.visibleLength(prompt)
        if let chrome {
            writeRaw(chrome.topRule + "\n")
        }

        func displayText() -> String {
            // Render embedded pasted newlines visibly on the single prompt line as ` ↵ `
            // while keeping real `\n` in `chars` for submission.
            String(chars).replacingOccurrences(of: "\n", with: " ↵ ")
        }

        func displayOffset(for charIndex: Int) -> Int {
            var col = 0
            for i in 0..<min(charIndex, chars.count) {
                col += chars[i] == "\n" ? 3 : 1
            }
            return col
        }

        func matchingSlashCommands() -> [(name: String, hint: String)] {
            guard let chrome, !chars.isEmpty, chars[0] == "/" else { return [] }
            let text = String(chars)
            guard !text.contains(" "), !text.contains("\n") else { return [] }
            let lower = text.lowercased()
            return Array(chrome.slashCommands.filter { $0.name.hasPrefix(lower) }.prefix(5))
        }

        /// Returns `(atIndex, query)` when the cursor is actively editing an `@file`, `@file#Heading`,
        /// or quoted `@"path with spaces#Heading"` mention.
        func activeMentionQuery() -> (atIndex: Int, query: String)? {
            guard chrome?.mentionProvider != nil, cursor > 0, cursor <= chars.count else { return nil }
            // Check for an open quoted mention `@"..."` before cursor.
            var qScan = cursor - 1
            while qScan >= 1 {
                let c = chars[qScan]
                if c == "\n" { break }
                if c == "\"" && chars[qScan - 1] == "@" {
                    let atIdx = qScan - 1
                    let prevOK = atIdx == 0 || chars[atIdx - 1].isWhitespace || chars[atIdx - 1] == "(" || chars[atIdx - 1] == "["
                    if prevOK {
                        let inner = String(chars[(qScan + 1)..<cursor])
                        if !inner.contains("\"") {
                            return (atIdx, inner)
                        }
                    }
                    break
                }
                if c == "\"" { break }
                qScan -= 1
            }

            var i = cursor - 1
            while i >= 0 {
                let c = chars[i]
                if c == "@" {
                    if i == 0 || chars[i - 1].isWhitespace || chars[i - 1] == "(" || chars[i - 1] == "[" {
                        let q = String(chars[(i + 1)..<cursor])
                        if !q.contains("\n") {
                            return (i, q)
                        }
                    }
                    return nil
                }
                if c.isWhitespace { return nil }
                if i == 0 { break }
                i -= 1
            }
            return nil
        }

        func matchingMentions() -> (atIndex: Int, items: [MentionChoice])? {
            guard let provider = chrome?.mentionProvider, let active = activeMentionQuery() else {
                lastMentionQuery = nil
                lastMentionItems = []
                return nil
            }
            let hits: [MentionChoice]
            if lastMentionQuery == active.query {
                hits = lastMentionItems
            } else {
                hits = Array(provider(active.query).prefix(5))
                lastMentionQuery = active.query
                lastMentionItems = hits
            }
            if hits.isEmpty { return nil }
            return (atIndex: active.atIndex, items: hits)
        }

        func clearChrome(submittedText: String?) {
            guard let chrome else {
                writeRaw("\n")
                return
            }
            if previousBelowCount > 0 {
                for _ in 0..<previousBelowCount {
                    writeRaw("\n\r\u{1B}[2K")
                }
                writeRaw("\u{1B}[\(previousBelowCount)A")
                previousBelowCount = 0
            }
            writeRaw("\r\u{1B}[2K")
            writeRaw("\u{1B}[1A\r\u{1B}[2K")
            if let submitted = submittedText, !submitted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let preview = submitted.replacingOccurrences(of: "\n", with: " ↵ ")
                writeRaw("\(chrome.submittedPrefix)\(preview)\n\n")
            }
        }

        func redraw() {
            let rendered = displayText()
            let renderedChars = Array(rendered)
            let cursorDisplay = displayOffset(for: cursor)

            guard let chrome else {
                let totalDisplay = renderedChars.count
                writeRaw("\r\u{1B}[2K\(prompt)\(rendered)")
                let back = totalDisplay - cursorDisplay
                if back > 0 {
                    writeRaw("\u{1B}[\(back)D")
                }
                return
            }

            // Keep single-line display within terminal width so typing never wraps onto the bottom rule.
            let availCols = max(16, Terminal.columns - promptVisibleCols - 1)
            let visibleText: String
            let cursorColInSlice: Int
            if renderedChars.isEmpty {
                visibleText = chrome.placeholder
                cursorColInSlice = 0
            } else if renderedChars.count <= availCols {
                visibleText = rendered
                cursorColInSlice = cursorDisplay
            } else {
                let start = max(0, min(cursorDisplay - availCols + 1, renderedChars.count - availCols))
                let end = min(renderedChars.count, start + availCols)
                visibleText = String(renderedChars[start..<end])
                cursorColInSlice = cursorDisplay - start
            }

            var belowLines: [String] = [chrome.bottomRule]
            let slashMatches = matchingSlashCommands()
            if !slashMatches.isEmpty {
                let rowCap = max(24, Terminal.columns - 2)
                for item in slashMatches {
                    let safeName = TerminalApprovalPrompt.sanitize(item.name, allowNewlines: false)
                    let safeHint = TerminalApprovalPrompt.sanitize(item.hint, allowNewlines: false)
                    let padCount = max(2, 14 - safeName.count)
                    let left = safeName + String(repeating: " ", count: padCount)
                    let hintCap = max(0, rowCap - left.count - 2)
                    let clippedHint = hintCap > 3 && safeHint.count > hintCap
                        ? String(safeHint.prefix(hintCap - 3)) + "..."
                        : String(safeHint.prefix(hintCap))
                    belowLines.append("  \u{1B}[36m\(left)\u{1B}[0m\u{1B}[2m\(clippedHint)\u{1B}[0m")
                }
            } else if let mentionMatches = matchingMentions() {
                let rowCap = max(20, Terminal.columns - 2)
                for item in mentionMatches.items {
                    let safeInsert = TerminalApprovalPrompt.sanitize(item.insert, allowNewlines: false)
                    let safeDetail = TerminalApprovalPrompt.sanitize(item.detail, allowNewlines: false)
                    let label = "@\(safeInsert)"
                    let maxLabel = max(12, min(38, rowCap - 14))
                    let clipped = label.count > maxLabel ? String(label.prefix(maxLabel - 3)) + "..." : label
                    let detailBudget = max(0, rowCap - clipped.count - 4)
                    let clippedDetail = detailBudget > 3 && safeDetail.count > detailBudget
                        ? String(safeDetail.prefix(detailBudget - 3)) + "..."
                        : String(safeDetail.prefix(detailBudget))
                    if clippedDetail.isEmpty {
                        belowLines.append("  \u{1B}[36m\(clipped)\u{1B}[0m")
                    } else {
                        let padded = clipped.padding(toLength: min(maxLabel + 2, rowCap - clippedDetail.count - 2), withPad: " ", startingAt: 0)
                        belowLines.append("  \u{1B}[36m\(padded)\u{1B}[0m\u{1B}[2m\(clippedDetail)\u{1B}[0m")
                    }
                }
            } else {
                belowLines.append(chrome.statusLine)
                if let bg = backgroundStatusLine, !bg.isEmpty {
                    belowLines.append(bg)
                }
            }

            writeRaw("\r\u{1B}[2K\(prompt)\(visibleText)")
            for line in belowLines {
                writeRaw("\n\r\u{1B}[2K\(line)")
            }
            let extra = previousBelowCount - belowLines.count
            if extra > 0 {
                for _ in 0..<extra {
                    writeRaw("\n\r\u{1B}[2K")
                }
            }
            let totalDown = max(previousBelowCount, belowLines.count)
            previousBelowCount = belowLines.count
            if totalDown > 0 {
                writeRaw("\u{1B}[\(totalDown)A")
            }
            let targetCol = promptVisibleCols + cursorColInSlice
            writeRaw("\r")
            if targetCol > 0 {
                writeRaw("\u{1B}[\(targetCol)C")
            }
        }

        redraw()

        while true {
            let pollCheck: (() -> Bool)? = {
                if let pollBackgroundReady {
                    return pollBackgroundReady
                }
                if hasPendingCorrection {
                    return {
                        AskModeDeliveryGate.canPromptNow(
                            draft: String(chars),
                            lastKeypressAt: lastKeypressAt
                        )
                    }
                }
                return nil
            }()
            // A paste has to arrive whole, or its next lines are sent as messages of their own.
            let pollOutcome = popByte(pollBackgroundReady: inPaste ? nil : pollCheck)
            let byte: UInt8
            switch pollOutcome {
            case .backgroundReady:
                let draft = String(chars)
                clearChrome(submittedText: nil)
                return .backgroundCheckReady(draft: draft, lastKeypressAt: lastKeypressAt)
            case .eof:
                clearChrome(submittedText: chars.isEmpty ? nil : String(chars))
                return chars.isEmpty ? .eof : .line(String(chars))
            case .byte(let b):
                lastKeypressAt = Date().timeIntervalSinceReferenceDate
                byte = b
            }

            if inPaste {
                if byte == 0x1B {
                    if let seq = readEscapeFromInput(), seq == "[201~" {
                        inPaste = false
                        pasteLastByteWasCR = false
                        if hasActiveBackgroundCheck, Self.isMessageStart(chars), peekByte(timeoutMs: 0) == nil {
                            clearChrome(submittedText: nil)
                            return .startedMessage(draft: String(chars))
                        }
                        if peekByte(timeoutMs: 0) == nil {
                            redraw()
                        }
                    }
                    continue
                }
                if byte == 0x0D || byte == 0x0A {
                    // Convert CR, LF, or CRLF inside paste into one `\n`. Only an LF that directly
                    // follows a CR is skipped, so blank lines in LF-only pastes survive.
                    let isLFAfterCR = byte == 0x0A && pasteLastByteWasCR
                    pasteLastByteWasCR = byte == 0x0D
                    if !isLFAfterCR {
                        chars.insert("\n", at: cursor)
                        cursor += 1
                    }
                    continue
                }
                pasteLastByteWasCR = false
                if byte < 0x20 && byte != 0x09 {
                    continue
                }
                if let ch = readUTF8FromInput(firstByte: byte) {
                    chars.insert(ch, at: cursor)
                    cursor += 1
                }
                continue
            }

            switch byte {
            case 0x09: // Tab completes top matching slash command or @mention
                if let match = matchingSlashCommands().first {
                    let completed = match.name == "/help" || match.name == "/clear" || match.name == "/exit"
                        || match.name == "/diff" || match.name == "/locks" || match.name == "/retry" || match.name == "/undo"
                        ? match.name
                        : match.name + " "
                    chars = Array(completed)
                    cursor = chars.count
                    redraw()
                } else if let mention = matchingMentions(), let top = mention.items.first {
                    let inserted = Array("@\(top.insert) ")
                    chars.replaceSubrange(mention.atIndex..<cursor, with: inserted)
                    cursor = mention.atIndex + inserted.count
                    redraw()
                }

            case 0x0D, 0x0A: // Enter (or embedded newline inside an unbracketed multi-line paste)
                if byte == 0x0D, peekByte(timeoutMs: 5) == 0x0A {
                    pushbackByte = nil
                }
                // If more bytes arrive immediately (within 35ms), treat this newline as part of a
                // multi-line paste/burst instead of splitting the pasted block into separate turns.
                if peekByte(timeoutMs: 35) != nil {
                    chars.insert("\n", at: cursor)
                    cursor += 1
                    continue
                }
                let text = String(chars)
                clearChrome(submittedText: text)
                return .line(text)

            case 0x03: // Ctrl-C
                if hasActiveBackgroundCheck || hasPendingCorrection {
                    let draft = String(chars)
                    clearChrome(submittedText: nil)
                    return .cancelBackgroundCheck(draft: draft)
                }
                let wasEmpty = chars.isEmpty
                clearChrome(submittedText: nil)
                return .interrupted(wasEmpty: wasEmpty)

            case 0x04: // Ctrl-D
                if chars.isEmpty {
                    clearChrome(submittedText: nil)
                    return .eof
                }
                if cursor < chars.count {
                    chars.remove(at: cursor)
                    redraw()
                }

            case 0x7F, 0x08: // Backspace
                if cursor > 0 {
                    chars.remove(at: cursor - 1)
                    cursor -= 1
                    redraw()
                }

            case 0x01: // Ctrl-A (start of line)
                cursor = 0
                redraw()

            case 0x05: // Ctrl-E (end of line)
                cursor = chars.count
                redraw()

            case 0x02: // Ctrl-B (left)
                if cursor > 0 {
                    cursor -= 1
                    redraw()
                }

            case 0x06: // Ctrl-F (right)
                if cursor < chars.count {
                    cursor += 1
                    redraw()
                }

            case 0x15: // Ctrl-U (kill to start)
                if cursor > 0 {
                    chars.removeSubrange(0..<cursor)
                    cursor = 0
                    redraw()
                }

            case 0x0B: // Ctrl-K (kill to end)
                if cursor < chars.count {
                    chars.removeSubrange(cursor..<chars.count)
                    redraw()
                }

            case 0x17: // Ctrl-W (delete previous word)
                if cursor > 0 {
                    var start = cursor
                    while start > 0 && chars[start - 1].isWhitespace { start -= 1 }
                    while start > 0 && !chars[start - 1].isWhitespace { start -= 1 }
                    chars.removeSubrange(start..<cursor)
                    cursor = start
                    redraw()
                }

            case 0x0C: // Ctrl-L (redraw line)
                redraw()

            case 0x1B: // Escape sequence
                guard let seq = readEscapeFromInput() else {
                    if hasActiveBackgroundCheck || hasPendingCorrection {
                        let draft = String(chars)
                        clearChrome(submittedText: nil)
                        return .cancelBackgroundCheck(draft: draft)
                    }
                    continue
                }
                switch seq {
                case "[Z": // Shift+Tab cycles interaction mode (Plan / Ask / Auto-edit)
                    let draft = String(chars)
                    clearChrome(submittedText: nil)
                    return .cycleMode(draft: draft)
                case "[200~":
                    inPaste = true
                    pasteLastByteWasCR = false
                case "[A", "OA": // Up (older history)
                    if !history.isEmpty && historyIndex > 0 {
                        if historyIndex == history.count {
                            savedDraft = chars
                        }
                        historyIndex -= 1
                        chars = Array(history[historyIndex])
                        cursor = chars.count
                        redraw()
                    }
                case "[B", "OB": // Down (newer history)
                    if historyIndex < history.count {
                        historyIndex += 1
                        chars = historyIndex == history.count ? savedDraft : Array(history[historyIndex])
                        cursor = chars.count
                        redraw()
                    }
                case "[C", "OC": // Right
                    if cursor < chars.count {
                        cursor += 1
                        redraw()
                    }
                case "[D", "OD": // Left
                    if cursor > 0 {
                        cursor -= 1
                        redraw()
                    }
                case "[H", "OH", "[1~", "[7~": // Home
                    cursor = 0
                    redraw()
                case "[F", "OF", "[4~", "[8~": // End
                    cursor = chars.count
                    redraw()
                case "[3~": // Delete
                    if cursor < chars.count {
                        chars.remove(at: cursor)
                        redraw()
                    }
                default:
                    break
                }

            default:
                guard byte >= 0x20 else { continue }
                if let ch = readUTF8FromInput(firstByte: byte) {
                    chars.insert(ch, at: cursor)
                    cursor += 1
                    let burstActive = peekByte(timeoutMs: 0) != nil
                    if !burstActive, hasActiveBackgroundCheck, cursor == chars.count, Self.isMessageStart(chars) {
                        clearChrome(submittedText: nil)
                        return .startedMessage(draft: String(chars))
                    }
                    if !burstActive {
                        redraw()
                    }
                }
            }
        }
    }

    private enum ReadBytePollOutcome {
        case byte(UInt8)
        case eof
        case backgroundReady
    }

    private func readNextByte(pollBackgroundReady: (() -> Bool)?) -> ReadBytePollOutcome {
        guard let pollBackgroundReady else {
            return readByte().map(ReadBytePollOutcome.byte) ?? .eof
        }
        while true {
            if pollBackgroundReady() { return .backgroundReady }
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            let rc = poll(&pfd, 1, 50)
            if rc > 0 {
                return readByte().map(ReadBytePollOutcome.byte) ?? .eof
            }
            if rc < 0 && errno != EINTR {
                return .eof
            }
        }
    }

    private func readByte() -> UInt8? {
        var b: UInt8 = 0
        let n = read(STDIN_FILENO, &b, 1)
        return n == 1 ? b : nil
    }

    private func readByteWithTimeout(ms: Int32) -> UInt8? {
        var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, ms) > 0 else { return nil }
        return readByte()
    }

    private func readEscapeSequence() -> String? {
        guard let b2 = readByteWithTimeout(ms: 25) else { return nil }
        var bytes: [UInt8] = [b2]
        if b2 == 0x5B { // CSI '['
            while bytes.count < 16 {
                guard let next = readByteWithTimeout(ms: 25) else { break }
                bytes.append(next)
                if next >= 0x40 && next <= 0x7E { break }
            }
        } else if b2 == 0x4F { // SS3 'O'
            if let next = readByteWithTimeout(ms: 25) { bytes.append(next) }
        }
        return String(bytes: bytes, encoding: .utf8)
    }

    private func readUTF8Character(firstByte: UInt8) -> Character? {
        let expectedLen: Int
        if firstByte & 0x80 == 0 {
            expectedLen = 1
        } else if firstByte & 0xE0 == 0xC0 {
            expectedLen = 2
        } else if firstByte & 0xF0 == 0xE0 {
            expectedLen = 3
        } else if firstByte & 0xF8 == 0xF0 {
            expectedLen = 4
        } else {
            return nil
        }
        var buf: [UInt8] = [firstByte]
        for _ in 1..<expectedLen {
            guard let next = readByte() else { return nil }
            buf.append(next)
        }
        return String(bytes: buf, encoding: .utf8)?.first
    }
    #endif

    // MARK: - Persistence (JSON-lines so multi-line prompts round-trip cleanly)

    private func loadHistory() {
        guard let path = historyPath,
              let data = FileManager.default.contents(atPath: path),
              let content = String(data: data, encoding: .utf8) else {
            return
        }
        let dec = JSONDecoder()
        var loaded: [String] = []
        for line in content.split(separator: "\n") {
            if let item = try? dec.decode(String.self, from: Data(line.utf8)) {
                loaded.append(item)
            }
        }
        if loaded.count > maxHistory {
            loaded.removeFirst(loaded.count - maxHistory)
        }
        history = loaded
    }

    private func saveHistory() {
        guard let path = historyPath else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        let lines = history.compactMap { entry -> String? in
            guard let d = try? enc.encode(entry) else { return nil }
            return String(data: d, encoding: .utf8)
        }
        let body = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }

    private func writeRaw(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        FileHandle.standardOutput.write(data)
    }
}
