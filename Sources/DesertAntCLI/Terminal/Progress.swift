import Foundation

final class Progress: @unchecked Sendable {
    private let palette: Palette
    private let live: Bool
    private let lock = NSLock()
    private var label = ""
    private var fraction: Double?
    private var ticker: Task<Void, Never>?
    private var finished = false
    private let started = Date()
    private let onUpdate: (@Sendable (Double?, String) -> Void)?

    init(
        palette: Palette,
        quiet: Bool,
        onUpdate: (@Sendable (Double?, String) -> Void)? = nil
    ) {
        self.palette = palette
        self.live = !quiet && Terminal.isTTY(STDERR_FILENO)
        self.onUpdate = onUpdate
    }

    func update(_ fraction: Double?, label: String) {
        lock.lock()
        self.label = label
        self.fraction = fraction
        self.finished = false
        if live && ticker == nil {
            ticker = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    self.draw()
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        }
        lock.unlock()
        onUpdate?(fraction, label)
    }

    func finish() {
        lock.lock()
        finished = true
        let task = ticker
        ticker = nil
        if live {
            Terminal.writeError("\r\u{1B}[2K")
        }
        lock.unlock()
        task?.cancel()
    }

    private func draw() {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        let loader = Loader().frame(at: Date().timeIntervalSince(started), palette: palette)
        let pct = (fraction != nil && !label.contains(" of "))
            ? "  \(Int((max(0, min(1, fraction!)) * 100).rounded()))%"
            : ""
        // The trailing space keeps a block cursor off the last letter.
        Terminal.writeError("\r\u{1B}[2K\(loader)  \(palette.dim(label + pct)) ")
    }
}
