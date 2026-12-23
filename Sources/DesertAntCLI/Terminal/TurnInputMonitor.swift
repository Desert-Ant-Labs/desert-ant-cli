import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Pure byte-level state machine for typing while a turn is running.
/// Handles bare Esc and Ctrl-C cancellation, ignores ANSI escape sequences (arrows, etc.),
/// supports bracketed paste, and queues submitted lines on Enter.
struct TurnInputState: Sendable {
    enum Event: Equatable, Sendable {
        case cancelled
        case queued(String)
        case draftChanged(String)
    }

    private(set) var draft: String = ""
    private var utf8Pending: [UInt8] = []
    private var expectedUTF8Count: Int = 0
    private var inBracketedPaste = false

    mutating func resetDraft() {
        draft = ""
        utf8Pending.removeAll()
        expectedUTF8Count = 0
    }

    mutating func handleBareEscape() -> Event {
        utf8Pending.removeAll()
        expectedUTF8Count = 0
        return .cancelled
    }

    /// Processes a single non-escape byte (or a pasted byte).
    mutating func handleByte(_ byte: UInt8) -> Event? {
        if byte == 0x03 { // Ctrl-C
            utf8Pending.removeAll()
            expectedUTF8Count = 0
            return .cancelled
        }

        if byte == 0x0D || byte == 0x0A { // Enter
            utf8Pending.removeAll()
            expectedUTF8Count = 0
            if inBracketedPaste {
                draft.append("\n")
                return .draftChanged(draft)
            }
            let submitted = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            draft = ""
            if !submitted.isEmpty {
                return .queued(submitted)
            }
            return .draftChanged("")
        }

        if byte == 0x7F || byte == 0x08 { // Backspace
            utf8Pending.removeAll()
            expectedUTF8Count = 0
            if !draft.isEmpty {
                draft.removeLast()
                return .draftChanged(draft)
            }
            return nil
        }

        if byte == 0x15 { // Ctrl-U: clear draft
            utf8Pending.removeAll()
            expectedUTF8Count = 0
            if !draft.isEmpty {
                draft = ""
                return .draftChanged("")
            }
            return nil
        }

        if byte == 0x09 { // Tab -> space
            draft.append(" ")
            return .draftChanged(draft)
        }

        // Ignore other control bytes
        if byte < 0x20 {
            return nil
        }

        // ASCII printable
        if byte < 0x80 {
            utf8Pending.removeAll()
            expectedUTF8Count = 0
            draft.append(Character(UnicodeScalar(byte)))
            return .draftChanged(draft)
        }

        // Multi-byte UTF-8
        if (byte & 0xE0) == 0xC0 {
            utf8Pending = [byte]
            expectedUTF8Count = 2
            return nil
        } else if (byte & 0xF0) == 0xE0 {
            utf8Pending = [byte]
            expectedUTF8Count = 3
            return nil
        } else if (byte & 0xF8) == 0xF0 {
            utf8Pending = [byte]
            expectedUTF8Count = 4
            return nil
        } else if (byte & 0xC0) == 0x80 && expectedUTF8Count > 0 {
            utf8Pending.append(byte)
            if utf8Pending.count >= expectedUTF8Count {
                let bytes = utf8Pending
                utf8Pending.removeAll()
                expectedUTF8Count = 0
                if let str = String(bytes: bytes, encoding: .utf8) {
                    draft.append(str)
                    return .draftChanged(draft)
                }
            }
            return nil
        }

        utf8Pending.removeAll()
        expectedUTF8Count = 0
        return nil
    }

    mutating func handleEscapeSequence(_ sequence: [UInt8]) {
        // Bracketed paste start: ESC [ 2 0 0 ~
        if sequence == [0x5B, 0x32, 0x30, 0x30, 0x7E] {
            inBracketedPaste = true
            return
        }
        // Bracketed paste end: ESC [ 2 0 1 ~
        if sequence == [0x5B, 0x32, 0x30, 0x31, 0x7E] {
            inBracketedPaste = false
            return
        }
    }
}

#if !os(Windows)
/// Signal-safe flag set by SIGINT when stdin is not a raw TTY (or external SIGINT arrives).
nonisolated(unsafe) private let turnSignalInterruptFlag: UnsafeMutablePointer<sig_atomic_t> = {
    let flag = UnsafeMutablePointer<sig_atomic_t>.allocate(capacity: 1)
    flag.initialize(to: 0)
    return flag
}()
#endif

/// Monitors keyboard input during an active LLM turn on a TTY so:
/// - Bare `Esc` or `Ctrl-C` cancels the running turn immediately (keeping partial output).
/// - Messages typed + Enter while the model works are queued and delivered automatically
///   when the current turn finishes.
/// - `pause()` / `resume()` yield stdin cleanly for single-key approval prompts.
final class TurnInputMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var state = TurnInputState()
    private var queue: [String] = []
    private var running = false
    private var paused = false
    private var onQueuedCallback: ((String, Int) -> Void)?
    private var onCancelCallback: (() -> Void)?

    #if !os(Windows)
    private var originalTermios: termios?
    private var rawModeActive = false
    private var readerThread: Thread?
    private var threadStoppedSemaphore = DispatchSemaphore(value: 1)
    private var sigintSource: DispatchSourceSignal?
    #endif

    init(
        onQueued: ((String, Int) -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.onQueuedCallback = onQueued
        self.onCancelCallback = onCancel
    }

    var isCancelled: Bool {
        #if !os(Windows)
        if turnSignalInterruptFlag.pointee != 0 {
            return true
        }
        #endif
        return lock.withLock { cancelled }
    }

    var queuedCount: Int {
        lock.withLock { queue.count }
    }

    func snapshotQueued() -> [String] {
        lock.withLock { queue }
    }

    func dequeueNext() -> String? {
        lock.withLock {
            guard !queue.isEmpty else { return nil }
            return queue.removeFirst()
        }
    }

    func clearQueue() -> Int {
        lock.withLock {
            let n = queue.count
            queue.removeAll()
            return n
        }
    }

    /// Returns and clears any unsubmitted draft characters typed before the turn ended
    /// so `LineEditor` can pre-fill the composer without losing keystrokes across the boundary.
    func takePendingDraft() -> String {
        lock.withLock {
            let text = state.draft
            state.resetDraft()
            return text
        }
    }

    func triggerCancel() {
        var shouldFire = false
        lock.withLock {
            if !cancelled {
                cancelled = true
                shouldFire = true
            }
        }
        if shouldFire {
            onCancelCallback?()
        }
    }

    func start() {
        #if !os(Windows)
        turnSignalInterruptFlag.pointee = 0
        // Use a DispatchSourceSignal so external SIGINT (or non-TTY Ctrl-C) fires triggerCancel()
        // immediately during prompt prefill rather than waiting for the first token callback.
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global(qos: .userInteractive))
        source.setEventHandler { [weak self] in
            turnSignalInterruptFlag.pointee = 1
            self?.triggerCancel()
        }
        lock.withLock {
            sigintSource?.cancel()
            sigintSource = source
        }
        source.resume()

        guard Terminal.isTTY(STDIN_FILENO) else { return }
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        paused = false
        cancelled = false
        lock.unlock()

        enableRawMode()
        startReaderThread()
        #endif
    }

    /// Temporarily restores cooked TTY mode and stops reading stdin so an approval prompt can read keys.
    func pause() {
        #if !os(Windows)
        lock.lock()
        guard running, !paused else { lock.unlock(); return }
        paused = true
        lock.unlock()

        waitForReaderStop()
        restoreTermios()
        #endif
    }

    /// Resumes raw-TTY monitoring after an approval prompt finishes.
    func resume() {
        #if !os(Windows)
        guard Terminal.isTTY(STDIN_FILENO) else { return }
        lock.lock()
        guard running, paused else { lock.unlock(); return }
        paused = false
        lock.unlock()

        enableRawMode()
        startReaderThread()
        #endif
    }

    /// Permanently stops monitoring for this turn and restores terminal settings + SIGINT.
    func finish() {
        #if !os(Windows)
        lock.lock()
        let wasRunning = running
        running = false
        paused = false
        lock.unlock()

        if wasRunning {
            waitForReaderStop()
            restoreTermios()
        }
        let src: DispatchSourceSignal? = lock.withLock {
            let s = sigintSource
            sigintSource = nil
            return s
        }
        src?.cancel()
        signal(SIGINT, SIG_DFL)
        #endif
    }

    #if !os(Windows)
    private func enableRawMode() {
        var orig = termios()
        guard tcgetattr(STDIN_FILENO, &orig) == 0 else { return }
        var raw = orig
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutableBytes(of: &raw.c_cc) { bytes in
            bytes[Int(VMIN)] = 0
            bytes[Int(VTIME)] = 0
        }
        if tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 {
            lock.withLock {
                if originalTermios == nil {
                    originalTermios = orig
                }
                rawModeActive = true
            }
            // Keep bracketed paste enabled while a turn runs so multi-line pastes queue as one message.
            Terminal.writeError("\u{1B}[?2004h")
        }
    }

    private func restoreTermios() {
        let orig: termios? = lock.withLock {
            guard rawModeActive, let saved = originalTermios else { return nil }
            rawModeActive = false
            return saved
        }
        if var saved = orig {
            Terminal.writeError("\u{1B}[?2004l")
            _ = tcsetattr(STDIN_FILENO, TCSANOW, &saved)
        }
    }

    private func startReaderThread() {
        threadStoppedSemaphore.wait()
        let thread = Thread { [weak self] in
            defer { self?.threadStoppedSemaphore.signal() }
            self?.readerLoop()
        }
        thread.name = "com.desertant.cli.turn-input"
        thread.qualityOfService = .userInteractive
        lock.withLock { readerThread = thread }
        thread.start()
    }

    private func waitForReaderStop() {
        threadStoppedSemaphore.wait()
        threadStoppedSemaphore.signal()
        lock.withLock { readerThread = nil }
    }

    private func shouldContinueReading() -> Bool {
        lock.withLock { running && !paused }
    }

    private func readerLoop() {
        while shouldContinueReading() {
            var byte: UInt8 = 0
            let n = read(STDIN_FILENO, &byte, 1)
            if n < 0 {
                if errno == EINTR || errno == EAGAIN {
                    usleep(15_000)
                    continue
                }
                break
            }
            if n == 0 {
                usleep(15_000)
                continue
            }
            guard shouldContinueReading() else { break }

            if byte == 0x1B {
                // Distinguish bare Esc from an escape sequence (arrows, bracketed paste, etc.).
                // Wait 25ms for trailing sequence bytes without relying on poll() on macOS PTYs.
                usleep(25_000)
                var seq: [UInt8] = []
                while seq.count < 16 {
                    var b: UInt8 = 0
                    let r = read(STDIN_FILENO, &b, 1)
                    guard r == 1 else { break }
                    seq.append(b)
                    // CSI terminates on 0x40..0x7E (after '[')
                    if seq.count >= 2 && seq[0] == 0x5B && b >= 0x40 && b <= 0x7E {
                        break
                    }
                    if seq.count == 1 && b != 0x5B && b != 0x4F {
                        break
                    }
                }
                if seq.isEmpty {
                    let event = lock.withLock { state.handleBareEscape() }
                    dispatchEvent(event)
                } else {
                    lock.withLock {
                        state.handleEscapeSequence(seq)
                    }
                }
                continue
            }

            let event = lock.withLock { state.handleByte(byte) }
            if let event {
                dispatchEvent(event)
            }
        }
    }

    private func dispatchEvent(_ event: TurnInputState.Event) {
        switch event {
        case .cancelled:
            triggerCancel()
        case .queued(let text):
            let count = lock.withLock { () -> Int in
                queue.append(text)
                return queue.count
            }
            onQueuedCallback?(text, count)
        case .draftChanged:
            break
        }
    }
    #endif
}
