import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

struct PromptChoice<Value> {
    enum BadgeStyle {
        case accent
        case model
        case dim
        case warn
        case err
    }

    let value: Value
    let title: String
    let subtitle: String?
    let badge: String?
    let badgeStyle: BadgeStyle

    init(
        value: Value,
        title: String,
        subtitle: String? = nil,
        badge: String? = nil,
        badgeStyle: BadgeStyle = .dim
    ) {
        self.value = value
        self.title = title
        self.subtitle = subtitle
        self.badge = badge
        self.badgeStyle = badgeStyle
    }
}

enum PromptOutcome<Value> {
    case selected(Value)
    case back
    case cancelled
}

enum TerminalPrompt {
    private static let interruptLock = NSLock()
    nonisolated(unsafe) private static var _didCancelWithInterrupt = false

    static var isInteractive: Bool {
        Terminal.isTTY(STDIN_FILENO) && Terminal.isTTY(STDOUT_FILENO)
    }

    /// True when the most recent prompt (`choose`, `confirm`, or `readLineInterruptible`)
    /// was canceled with Ctrl+C (`0x03`).
    static var didCancelWithInterrupt: Bool {
        interruptLock.lock()
        defer { interruptLock.unlock() }
        return _didCancelWithInterrupt
    }

    static func resetInterruptState() {
        interruptLock.lock()
        _didCancelWithInterrupt = false
        interruptLock.unlock()
    }

    static func markInterrupted() {
        interruptLock.lock()
        _didCancelWithInterrupt = true
        interruptLock.unlock()
    }

    /// Throws `ExitCode(130)` when the user canceled the preceding prompt with Ctrl+C.
    static func throwIfInterrupted() throws {
        if didCancelWithInterrupt {
            throw ExitCode(130)
        }
    }

    /// Presents a keyboard-navigable single-choice menu on an interactive terminal.
    /// Returns `nil` if canceled or if `choices` is empty.
    static func choose<Value>(
        _ title: String,
        hint: String? = nil,
        choices: [PromptChoice<Value>],
        defaultIndex: Int = 0,
        palette: Palette
    ) -> Value? {
        switch chooseStep(
            title,
            hint: hint,
            choices: choices,
            defaultIndex: defaultIndex,
            allowBack: false,
            palette: palette
        ) {
        case .selected(let value):
            return value
        case .back, .cancelled:
            return nil
        }
    }

    /// Presents a keyboard-navigable menu step that can optionally navigate back
    /// to a previous step via Left arrow, Backspace, h, or Esc.
    static func chooseStep<Value>(
        _ title: String,
        hint: String? = nil,
        choices: [PromptChoice<Value>],
        defaultIndex: Int = 0,
        allowBack: Bool = false,
        palette: Palette
    ) -> PromptOutcome<Value> {
        resetInterruptState()
        guard !choices.isEmpty else { return .cancelled }
        let startIdx = max(0, min(choices.count - 1, defaultIndex))

        #if !os(Windows)
        // The outer optional is nil only when raw mode is unavailable; a cancel or back in the
        // arrow-key menu must not fall through to the numbered prompt.
        if isInteractive, let outcome = chooseRawTTY(
            title,
            hint: hint,
            choices: choices,
            defaultIndex: startIdx,
            allowBack: allowBack,
            palette: palette
        ) {
            return outcome
        }
        #endif

        return chooseNumbered(
            title,
            hint: hint,
            choices: choices,
            defaultIndex: startIdx,
            allowBack: allowBack,
            palette: palette
        )
    }

    /// Erases previous confirmed step summary lines (and any blank spacer lines)
    /// when stepping back to an earlier menu on an interactive terminal.
    static func erasePreviousSummary(lines: Int = 1) {
        guard isInteractive, lines > 0 else { return }
        writeOut("\u{1B}[\(lines)A")
        for _ in 0..<lines {
            writeOut("\r\u{1B}[2K\n")
        }
        writeOut("\u{1B}[\(lines)A")
    }

    static func confirm(_ question: String, defaultYes: Bool = true, palette: Palette) -> Bool {
        resetInterruptState()
        let suffix = defaultYes ? "[Y/n]" : "[y/N]"
        writeOut("  \(palette.heading(question)) \(palette.faint(suffix)) ")
        guard let raw = readLineInterruptible() else {
            return didCancelWithInterrupt ? false : defaultYes
        }
        let line = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if line.isEmpty { return defaultYes }
        if line == "y" || line == "yes" { return true }
        if line == "n" || line == "no" { return false }
        return defaultYes
    }

    /// Reads one line of text from stdin, catching Ctrl+C (`0x03`) on an interactive TTY
    /// so the terminal mode is restored and `didCancelWithInterrupt` is set to `true`.
    static func readLineInterruptible() -> String? {
        resetInterruptState()
        #if !os(Windows)
        if Terminal.isTTY(STDIN_FILENO), let outcome = readLineRawTTY() {
            return outcome
        }
        #endif
        guard let line = Swift.readLine(strippingNewline: true) else {
            return nil
        }
        if line.contains("\u{03}") {
            markInterrupted()
            return nil
        }
        return line
    }

    // MARK: - Raw TTY Arrow-Key Menu (macOS / Linux)

    enum KeyEvent: Equatable {
        case up, down, enter, back, cancel, interrupt
        case digit(Int)
        case other
    }

    static func decodeKeyEvent(bytes: [UInt8], allowBack: Bool) -> KeyEvent {
        guard let b = bytes.first else { return .cancel }
        switch b {
        case 0x03: // Ctrl+C
            return .interrupt
        case 0x04: // Ctrl+D
            return .cancel
        case 0x0A, 0x0D: // LF, CR
            return .enter
        case 0x71, 0x51: // q, Q
            return .cancel
        case 0x6B, 0x4B: // k, K
            return .up
        case 0x6A, 0x4A: // j, J
            return .down
        case 0x6C, 0x4C: // l, L
            return .enter
        case 0x68, 0x48, 0x7F, 0x08: // h, H, Backspace
            return allowBack ? .back : .other
        case 0x31...0x39: // 1..9
            return .digit(Int(b - 0x30))
        case 0x1B: // Bare ESC or CSI/SS3 arrow sequence
            guard bytes.count >= 2 else {
                return allowBack ? .back : .cancel
            }
            guard bytes.count >= 3, bytes[1] == 0x5B || bytes[1] == 0x4F else {
                return .other
            }
            switch bytes[2] {
            case 0x41: return .up
            case 0x42: return .down
            case 0x43: return .enter // Right arrow selects / advances
            case 0x44: return allowBack ? .back : .other // Left arrow goes back
            default: return .other
            }
        default:
            return .other
        }
    }

    #if !os(Windows)
    private static func chooseRawTTY<Value>(
        _ title: String,
        hint: String?,
        choices: [PromptChoice<Value>],
        defaultIndex: Int,
        allowBack: Bool,
        palette: Palette
    ) -> PromptOutcome<Value>? {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else {
            return nil
        }

        var raw = original
        // ISIG off so Ctrl-C arrives as a byte and cancels through the path that restores the
        // terminal; a SIGINT would kill the process with the cursor still hidden.
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        // c_cc is a fixed-size tuple; set VMIN=1, VTIME=0 for single-byte blocking reads.
        withUnsafeMutableBytes(of: &raw.c_cc) { bytes in
            bytes[Int(VMIN)] = 1
            bytes[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else {
            return nil
        }

        writeOut("\u{1B}[?25l")
        defer {
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
            writeOut("\u{1B}[?25h")
        }

        var selected = defaultIndex
        var drawnLines = 0

        func render(initial: Bool) {
            if !initial && drawnLines > 0 {
                writeOut("\u{1B}[\(drawnLines)A")
            }
            let lines = formatMenuLines(
                title: title,
                hint: hint,
                choices: choices,
                selected: selected,
                allowBack: allowBack,
                palette: palette
            )
            for line in lines {
                writeOut("\r\u{1B}[2K\(line)\n")
            }
            drawnLines = lines.count
        }

        func clearMenu() {
            guard drawnLines > 0 else { return }
            writeOut("\u{1B}[\(drawnLines)A")
            for _ in 0..<drawnLines {
                writeOut("\r\u{1B}[2K\n")
            }
            writeOut("\u{1B}[\(drawnLines)A")
            drawnLines = 0
        }

        render(initial: true)

        while true {
            switch readKey(allowBack: allowBack) {
            case .up:
                selected = (selected - 1 + choices.count) % choices.count
                render(initial: false)
            case .down:
                selected = (selected + 1) % choices.count
                render(initial: false)
            case .digit(let n):
                if n >= 1 && n <= choices.count {
                    selected = n - 1
                    clearMenu()
                    let pick = choices[selected]
                    writeOut("  \(palette.ok("✓")) \(palette.dim(title)) \(palette.model(pick.title))\n")
                    return .selected(pick.value)
                }
            case .enter:
                clearMenu()
                let pick = choices[selected]
                writeOut("  \(palette.ok("✓")) \(palette.dim(title)) \(palette.model(pick.title))\n")
                return .selected(pick.value)
            case .back:
                clearMenu()
                return .back
            case .interrupt:
                markInterrupted()
                clearMenu()
                return .cancelled
            case .cancel:
                clearMenu()
                return .cancelled
            case .other:
                break
            }
        }
    }

    private static func readKey(allowBack: Bool) -> KeyEvent {
        var b: UInt8 = 0
        guard read(STDIN_FILENO, &b, 1) == 1 else { return .cancel }
        if b == 0x1B {
            // Peek with a short poll so bare Escape acts immediately instead of blocking.
            var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&pfd, 1, 25) > 0 else {
                return decodeKeyEvent(bytes: [b], allowBack: allowBack)
            }
            var b2: UInt8 = 0
            guard read(STDIN_FILENO, &b2, 1) == 1 else {
                return decodeKeyEvent(bytes: [b], allowBack: allowBack)
            }
            guard b2 == 0x5B || b2 == 0x4F else {
                return decodeKeyEvent(bytes: [b, b2], allowBack: allowBack)
            }
            var b3: UInt8 = 0
            guard read(STDIN_FILENO, &b3, 1) == 1 else {
                return decodeKeyEvent(bytes: [b, b2], allowBack: allowBack)
            }
            return decodeKeyEvent(bytes: [b, b2, b3], allowBack: allowBack)
        }
        return decodeKeyEvent(bytes: [b], allowBack: allowBack)
    }

    /// Double optional: outer `nil` means raw mode could not be enabled (fall back to `Swift.readLine`);
    /// `.some(nil)` means EOF or Ctrl+C cancel.
    private static func readLineRawTTY() -> String?? {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else {
            return nil
        }

        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutableBytes(of: &raw.c_cc) { bytes in
            bytes[Int(VMIN)] = 1
            bytes[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSAFLUSH, &raw) == 0 else {
            return nil
        }
        defer {
            _ = tcsetattr(STDIN_FILENO, TCSAFLUSH, &original)
        }

        var chars: [Character] = []

        func eraseDisplayed(_ count: Int) {
            guard count > 0 else { return }
            let back = String(repeating: "\u{08}", count: count)
            let spaces = String(repeating: " ", count: count)
            writeOut(back + spaces + back)
        }

        while true {
            var b: UInt8 = 0
            let n = read(STDIN_FILENO, &b, 1)
            guard n == 1 else {
                writeOut("\n")
                return chars.isEmpty ? .some(nil) : .some(String(chars))
            }
            switch b {
            case 0x03: // Ctrl+C
                markInterrupted()
                writeOut("^C\n")
                return .some(nil)
            case 0x04: // Ctrl+D
                if chars.isEmpty {
                    writeOut("\n")
                    return .some(nil)
                }
            case 0x0A, 0x0D: // Enter
                writeOut("\n")
                return .some(String(chars))
            case 0x7F, 0x08: // Backspace
                if let removed = chars.popLast() {
                    eraseDisplayed(max(1, displayWidth(String(removed))))
                }
            case 0x15: // Ctrl+U
                if !chars.isEmpty {
                    let width = chars.reduce(0) { $0 + max(1, displayWidth(String($1))) }
                    chars.removeAll()
                    eraseDisplayed(width)
                }
            case 0x17: // Ctrl+W (delete previous word)
                var removedWidth = 0
                while let last = chars.last, last.isWhitespace {
                    chars.removeLast()
                    removedWidth += max(1, displayWidth(String(last)))
                }
                while let last = chars.last, !last.isWhitespace {
                    chars.removeLast()
                    removedWidth += max(1, displayWidth(String(last)))
                }
                eraseDisplayed(removedWidth)
            case 0x1B: // Drain escape / arrow sequence so raw CSI bytes do not enter the input
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 25) > 0 {
                    var b2: UInt8 = 0
                    if read(STDIN_FILENO, &b2, 1) == 1 {
                        if b2 == 0x5B {
                            var count = 0
                            while count < 16 {
                                count += 1
                                var next: UInt8 = 0
                                guard read(STDIN_FILENO, &next, 1) == 1 else { break }
                                if next >= 0x40 && next <= 0x7E { break }
                            }
                        } else if b2 == 0x4F {
                            var next: UInt8 = 0
                            _ = read(STDIN_FILENO, &next, 1)
                        }
                    }
                }
            default:
                guard b >= 0x20 else { continue }
                let expectedLen: Int
                if b & 0x80 == 0 {
                    expectedLen = 1
                } else if b & 0xE0 == 0xC0 {
                    expectedLen = 2
                } else if b & 0xF0 == 0xE0 {
                    expectedLen = 3
                } else if b & 0xF8 == 0xF0 {
                    expectedLen = 4
                } else {
                    continue
                }
                var utf8: [UInt8] = [b]
                var complete = true
                for _ in 1..<expectedLen {
                    var next: UInt8 = 0
                    guard read(STDIN_FILENO, &next, 1) == 1 else {
                        complete = false
                        break
                    }
                    utf8.append(next)
                }
                if complete, let ch = String(bytes: utf8, encoding: .utf8)?.first {
                    chars.append(ch)
                    writeOut(String(ch))
                }
            }
        }
    }
    #endif

    // MARK: - Formatting & Numbered Fallback

    static func formatMenuLines<Value>(
        title: String,
        hint: String?,
        choices: [PromptChoice<Value>],
        selected: Int,
        allowBack: Bool = false,
        maxWidth: Int? = nil,
        palette: Palette
    ) -> [String] {
        let width = maxWidth ?? (Terminal.isTTY(STDOUT_FILENO) ? max(48, Terminal.columns - 1) : 120)
        let maxTitle = choices.map(\.title.count).max() ?? 16
        let colWidth = min(max(maxTitle + 2, 18), 28)
        let badgeWidths = choices.compactMap { $0.badge }.filter { !$0.isEmpty }.map(\.count)
        let alignBadge = badgeWidths.count > 1 ? min(badgeWidths.max() ?? 0, 16) : 0
        var lines: [String] = []
        lines.append("  \(palette.heading(clipPlain(title, maxChars: max(20, width - 2))))")
        if let hint, !hint.isEmpty {
            lines.append("  \(palette.dim(clipPlain(hint, maxChars: max(20, width - 2))))")
        }
        lines.append("")

        let numColWidth = "\(choices.count).".count
        for (index, choice) in choices.enumerated() {
            let isSelected = index == selected
            let pointer = isSelected ? palette.model("›") : " "
            let numPlain = "\(index + 1).".padding(toLength: numColWidth, withPad: " ", startingAt: 0)
            let num = palette.faint(numPlain)
            let visibleTitle = clipPlain(choice.title, maxChars: max(8, colWidth - 1))
            let paddedTitle = visibleTitle.padding(toLength: colWidth, withPad: " ", startingAt: 0)
            let styledTitle = isSelected ? palette.model(paddedTitle) : palette.ink(paddedTitle)

            // Visible prefix width: "  " + pointer(1) + " " + num + " " + paddedTitle + " "
            var used = 2 + 1 + 1 + numPlain.count + 1 + colWidth + 1
            var tailParts: [String] = []
            let hasSub = (choice.subtitle?.isEmpty == false)
            if let badge = choice.badge, !badge.isEmpty {
                let renderedBadge = (alignBadge > 0 && hasSub && badge.count < alignBadge)
                    ? badge.padding(toLength: alignBadge, withPad: " ", startingAt: 0)
                    : badge
                tailParts.append(styleBadge(renderedBadge, style: choice.badgeStyle, palette: palette))
                used += renderedBadge.count + (hasSub ? 2 : 0)
            }
            if let sub = choice.subtitle, !sub.isEmpty {
                let remaining = width - used
                if remaining >= 8 {
                    let clippedSub = clipPlain(sub, maxChars: remaining)
                    tailParts.append(isSelected ? palette.ink(clippedSub) : palette.dim(clippedSub))
                }
            }
            let tail = tailParts.joined(separator: "  ")
            if tail.isEmpty {
                lines.append("  \(pointer) \(num) \(styledTitle)")
            } else {
                lines.append("  \(pointer) \(num) \(styledTitle) \(tail)")
            }
        }

        lines.append("")
        var navParts = ["↑/↓ move"]
        if allowBack {
            navParts.append("← back")
        }
        navParts.append("→/enter select")
        if choices.count <= 9 {
            navParts.append("1-\(choices.count) jump")
        }
        navParts.append("q cancel")
        let navHint = clipPlain(navParts.joined(separator: " · "), maxChars: max(20, width - 2))
        lines.append("  \(palette.faint(navHint))")
        return lines
    }

    private static func clipPlain(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0, text.count > maxChars else { return text }
        if maxChars <= 3 { return String(text.prefix(maxChars)) }
        return String(text.prefix(maxChars - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func styleBadge<Value>(
        _ text: String,
        style: PromptChoice<Value>.BadgeStyle,
        palette: Palette
    ) -> String {
        switch style {
        case .accent: return palette.ok(text)
        case .model: return palette.model(text)
        case .dim: return palette.faint(text)
        case .warn: return palette.warn(text)
        case .err: return palette.err(text)
        }
    }

    private static func chooseNumbered<Value>(
        _ title: String,
        hint: String?,
        choices: [PromptChoice<Value>],
        defaultIndex: Int,
        allowBack: Bool,
        palette: Palette
    ) -> PromptOutcome<Value> {
        writeOut("\n  \(palette.heading(title))\n")
        if let hint, !hint.isEmpty {
            writeOut("  \(palette.dim(hint))\n")
        }
        writeOut("\n")
        let maxTitle = choices.map(\.title.count).max() ?? 16
        let colWidth = min(max(maxTitle + 2, 18), 34)
        for (i, choice) in choices.enumerated() {
            let marker = i == defaultIndex ? palette.model("›") : " "
            let paddedTitle = choice.title.padding(toLength: colWidth, withPad: " ", startingAt: 0)
            var tailParts: [String] = []
            if let badge = choice.badge, !badge.isEmpty {
                tailParts.append(styleBadge(badge, style: choice.badgeStyle, palette: palette))
            }
            if let sub = choice.subtitle, !sub.isEmpty {
                tailParts.append(palette.dim(sub))
            }
            let tail = tailParts.joined(separator: "  ")
            writeOut("  \(marker) \(i + 1). \(paddedTitle)\(tail.isEmpty ? "" : " " + tail)\n")
        }
        let actionPrompt = allowBack
            ? "Choose 1-\(choices.count) [\(defaultIndex + 1)] (b back, q cancel): "
            : "Choose 1-\(choices.count) [\(defaultIndex + 1)] (q to cancel): "
        writeOut("\n  \(palette.dim(actionPrompt))")

        guard let raw = readLineInterruptible()?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return .cancelled
        }
        if raw.isEmpty { return .selected(choices[defaultIndex].value) }
        let lower = raw.lowercased()
        if allowBack && (lower == "b" || lower == "back") { return .back }
        if lower == "q" { return .cancelled }
        if let n = Int(raw), n >= 1, n <= choices.count {
            return .selected(choices[n - 1].value)
        }
        return .cancelled
    }

    private static func writeOut(_ text: String) {
        let bytes = Array(text.utf8)
        bytes.withUnsafeBytes { raw in
            #if os(Windows)
            _ = _write(1, raw.baseAddress, UInt32(raw.count))
            #else
            _ = write(1, raw.baseAddress, raw.count)
            #endif
        }
    }
}
