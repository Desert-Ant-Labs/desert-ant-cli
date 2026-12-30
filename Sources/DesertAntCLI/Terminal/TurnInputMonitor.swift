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
        case recallQueue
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

    mutating func setDraft(_ text: String) {
        draft = text
        utf8Pending.removeAll()
        expectedUTF8Count = 0
    }

    mutating func handleBareEscape() -> Event {
        utf8Pending.removeAll()
        expectedUTF8Count = 0
        return .cancelled
    }

    /// Appends a newline inside a multi-line paste burst without submitting the draft yet.
    mutating func appendPastedNewline() -> Event {
        utf8Pending.removeAll()
        expectedUTF8Count = 0
        draft.append("\n")
        return .draftChanged(draft)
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

    @discardableResult
    mutating func handleEscapeSequence(_ sequence: [UInt8]) -> Event? {
        // Bracketed paste start: ESC [ 2 0 0 ~
        if sequence == [0x5B, 0x32, 0x30, 0x30, 0x7E] {
            inBracketedPaste = true
            return nil
        }
        // Bracketed paste end: ESC [ 2 0 1 ~
        if sequence == [0x5B, 0x32, 0x30, 0x31, 0x7E] {
            inBracketedPaste = false
            return nil
        }
        // Up arrow (CSI A or SS3 A) with an empty draft recalls queued messages into the draft.
        if (sequence == [0x5B, 0x41] || sequence == [0x4F, 0x41]) && draft.isEmpty {
            return .recallQueue
        }
        return nil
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
    private var initialQueue: [String]
    private var recalledInitialQueue = false
    private var queue: [String] = []
    private var clearedCount = 0
    private var running = false
    private var paused = false
    private var onQueuedCallback: ((String, Int) -> Void)?
    private var onQueueRecalledCallback: (([String]) -> Void)?
    private var onDraftChangedCallback: ((String) -> Void)?
    private var onCancelCallback: (() -> Void)?

    #if !os(Windows)
    private var originalTermios: termios?
    private var rawModeActive = false
    private var readerThread: Thread?
    private var threadStoppedSemaphore = DispatchSemaphore(value: 1)
    private var sigintSource: DispatchSourceSignal?
    #endif

    init(
        initialQueued: [String] = [],
        initialDraft: String = "",
        onQueued: ((String, Int) -> Void)? = nil,
        onQueueRecalled: (([String]) -> Void)? = nil,
        onDraftChanged: ((String) -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        self.initialQueue = initialQueued
        if !initialDraft.isEmpty {
            self.state.setDraft(initialDraft)
        }
        self.onQueuedCallback = onQueued
        self.onQueueRecalledCallback = onQueueRecalled
        self.onDraftChangedCallback = onDraftChanged
        self.onCancelCallback = onCancel
    }

    var currentDraft: String {
        lock.withLock { state.draft }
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
        lock.withLock { initialQueue.count + queue.count }
    }

    var didRecallInitialQueue: Bool {
        lock.withLock { recalledInitialQueue }
    }

    var totalClearedCount: Int {
        lock.withLock { clearedCount }
    }

    func snapshotQueued() -> [String] {
        lock.withLock { queue }
    }

    func snapshotAllQueued() -> [String] {
        lock.withLock { initialQueue + queue }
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
            clearedCount += n
            return n
        }
    }

    func clearAllQueued() -> Int {
        lock.withLock {
            let n = initialQueue.count + queue.count
            if !initialQueue.isEmpty {
                initialQueue.removeAll()
                recalledInitialQueue = true
            }
            queue.removeAll()
            clearedCount += n
            return n
        }
    }

    /// Feeds a non-escape byte directly through the input state machine (also used by tests).
    func processByte(_ byte: UInt8) {
        let event = lock.withLock { state.handleByte(byte) }
        if let event {
            dispatchEvent(event)
        }
    }

    /// Feeds an ANSI escape sequence payload (bytes after ESC) through the state machine.
    func processEscapeSequence(_ sequence: [UInt8]) {
        let event = lock.withLock { state.handleEscapeSequence(sequence) }
        if let event {
            dispatchEvent(event)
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
        var pushbackByte: UInt8? = nil

        func readOneNonBlocking() -> Int {
            var b: UInt8 = 0
            let n = read(STDIN_FILENO, &b, 1)
            if n == 1 {
                pushbackByte = b
                return 1
            }
            return n
        }

        while shouldContinueReading() {
            let byte: UInt8
            if let b = pushbackByte {
                pushbackByte = nil
                byte = b
            } else {
                var b: UInt8 = 0
                let n = read(STDIN_FILENO, &b, 1)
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
                byte = b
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
                    // CSI (ESC [ ...) and SS3 (ESC O ...) terminate on 0x40..0x7E
                    if seq.count >= 2 && (seq[0] == 0x5B || seq[0] == 0x4F) && b >= 0x40 && b <= 0x7E {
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
                    processEscapeSequence(seq)
                }
                continue
            }

            if byte == 0x0D || byte == 0x0A {
                // Collapse CRLF and coalesce unbracketed multi-line paste bursts so pasting a
                // multi-line message while a turn is running queues one message instead of many.
                if byte == 0x0D {
                    usleep(5_000)
                    if readOneNonBlocking() == 1, pushbackByte == 0x0A {
                        pushbackByte = nil
                    }
                }
                var hasMore = (pushbackByte != nil)
                if !hasMore {
                    usleep(25_000)
                    hasMore = (readOneNonBlocking() == 1)
                }
                if hasMore {
                    let event = lock.withLock { state.appendPastedNewline() }
                    dispatchEvent(event)
                    continue
                }
            }

            processByte(byte)
        }
    }
    #endif

    private func dispatchEvent(_ event: TurnInputState.Event) {
        switch event {
        case .cancelled:
            triggerCancel()
        case .queued(let text):
            let count = lock.withLock { () -> Int in
                queue.append(text)
                return initialQueue.count + queue.count
            }
            onDraftChangedCallback?("")
            onQueuedCallback?(text, count)
        case .recallQueue:
            let recalled: ([String], String)? = lock.withLock {
                guard state.draft.isEmpty, (!initialQueue.isEmpty || !queue.isEmpty) else {
                    return nil
                }
                let all = initialQueue + queue
                if !initialQueue.isEmpty {
                    initialQueue.removeAll()
                    recalledInitialQueue = true
                }
                queue.removeAll()
                let joined = all.joined(separator: "\n")
                state.setDraft(joined)
                return (all, joined)
            }
            if let (all, joined) = recalled {
                onQueueRecalledCallback?(all)
                onDraftChangedCallback?(joined)
            }
        case .draftChanged(let text):
            onDraftChangedCallback?(text)
        }
    }
}
