import Foundation

/// An SGR style from the terminal's own 16-color set. The terminal's theme decides the
/// exact shade, so text stays readable on dark and light backgrounds alike, and the CLI
/// never has to guess which one it is drawing on. Primary text uses no color at all.
struct Color: Sendable, Equatable {
    /// SGR parameters, for example "36" or "30;46".
    let sgr: String

    /// Faint text, drawn from the terminal's own foreground. Bright black (90) vanishes
    /// on themes such as Solarized Dark, where it equals the background; dim never does.
    static let muted = Color(sgr: "2")
    static let faint = muted
    static let hairline = muted
    static let barTrack = muted

    static let model = Color(sgr: "36")
    static let ok = Color(sgr: "32")
    static let warn = Color(sgr: "33")
    static let err = Color(sgr: "31")
    static let bar = ok

    /// Black on cyan: the cyan background is light in every common theme.
    static let silver = Color(sgr: "30;46")
}

struct Palette: Sendable {
    let enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    static func resolve(noColor: Bool, json: Bool) -> Palette {
        if noColor || json { return Palette(enabled: false) }
        if ProcessInfo.processInfo.environment["NO_COLOR"] != nil { return Palette(enabled: false) }
        return Palette(enabled: Terminal.isTTY(STDOUT_FILENO))
    }

    func bold(_ s: String) -> String {
        guard enabled else { return s }
        return "\u{1B}[1m\(s)\u{1B}[0m"
    }

    func heading(_ s: String) -> String { bold(s) }
    func ink(_ s: String) -> String { s }
    func accent(_ s: String) -> String { paint(.ok, s) }
    func model(_ s: String) -> String { bold(paint(.model, s)) }
    func ok(_ s: String) -> String { paint(.ok, s) }
    func warn(_ s: String) -> String { paint(.warn, s) }
    func err(_ s: String) -> String { paint(.err, s) }

    func time(_ s: String) -> String { paint(.model, s) }
    func dim(_ s: String) -> String { paint(.muted, s) }
    func faint(_ s: String) -> String { paint(.faint, s) }

    func paint(_ c: Color, _ s: String) -> String {
        guard enabled else { return s }
        return "\u{1B}[\(c.sgr)m\(s)\u{1B}[0m"
    }

    func badge(_ text: String, _ style: Color) -> String {
        guard enabled else { return text }
        return paint(style, " \(text) ")
    }

    func silverBadge() -> String {
        badge("Silver", .silver)
    }

    /// An edition label shown where the Silver badge would be, padded to the same shape.
    func editionLabel(_ text: String) -> String {
        guard enabled else { return text }
        return dim(" \(text) ")
    }

    func rule(_ width: Int) -> String {
        paint(.hairline, String(repeating: "─", count: max(1, width)))
    }

    func bar(_ ratio: Double, width: Int, color: Color? = nil) -> String {
        let clamped = max(0, min(1, ratio))
        let total = max(1, width)
        let filled = min(total, max(clamped > 0 ? 1 : 0, Int((clamped * Double(total)).rounded())))
        let empty = total - filled
        let filledPart = String(repeating: "█", count: filled)
        let emptyPart = String(repeating: "░", count: empty)
        return paint(color ?? .bar, filledPart) + paint(.barTrack, emptyPart)
    }

    func mark(_ s: String) -> String { bold(s) }

    func wordmark(_ s: String) -> String { bold(s) }
}
