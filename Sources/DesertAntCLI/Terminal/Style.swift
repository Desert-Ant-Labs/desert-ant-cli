import Foundation

struct Color: Sendable {
    let r, g, b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) { self.r = r; self.g = g; self.b = b }

    init(hex: String) {
        let n = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0
        r = UInt8((n >> 16) & 0xFF)
        g = UInt8((n >> 8) & 0xFF)
        b = UInt8(n & 0xFF)
    }

    // Desert Ant Brand v2 core and container tokens
    static let cream = Color(hex: "#FBFAF4")
    static let ink = Color(hex: "#0E1113")
    static let sage = Color(hex: "#ADB49C")
    static let teal = Color(hex: "#C3D3CE")
    static let darkTeal = Color(hex: "#1C525D")
    static let forest = Color(hex: "#181E1D")
    static let terracotta = Color(hex: "#DB704C")
    static let sand = Color(hex: "#D6D0C3")
    static let warmGrey = Color(hex: "#B7B6B4")
    static let clayRed = Color(hex: "#D53712")

    // High-contrast light-paper companion shades for crisp readability on cream terminals
    static let deepSage = Color(hex: "#2D6A4F")
    static let deepTerracotta = Color(hex: "#B84E27")

    static func blend(_ a: Color, _ b: Color, _ t: Double) -> Color {
        let t = max(0, min(1, t))
        func mix(_ x: UInt8, _ y: UInt8) -> UInt8 { UInt8((Double(x) + (Double(y) - Double(x)) * t).rounded()) }
        return Color(r: mix(a.r, b.r), g: mix(a.g, b.g), b: mix(a.b, b.b))
    }
}

enum Theme: Sendable {
    case dark, light

    static func detect(
        env: [String: String] = ProcessInfo.processInfo.environment,
        macInterfaceStyle: String? = Self.systemMacInterfaceStyle()
    ) -> Theme {
        switch env["DESERTANT_THEME"]?.lowercased() {
        case "light": return .light
        case "dark": return .dark
        default: break
        }
        if let bg = env["COLORFGBG"]?.split(separator: ";").last, let n = Int(bg) {
            return n == 7 || n == 15 ? .light : .dark
        }
        #if os(macOS)
        return macInterfaceStyle?.lowercased() == "dark" ? .dark : .light
        #else
        return .dark
        #endif
    }

    private static func systemMacInterfaceStyle() -> String? {
        #if os(macOS)
        return UserDefaults.standard.string(forKey: "AppleInterfaceStyle")
        #else
        return nil
        #endif
    }

    var primary: Color { self == .dark ? .cream : .ink }
    var muted: Color { self == .dark ? Color(hex: "#9AA5A1") : Color(hex: "#5A6260") }
    var faint: Color { self == .dark ? Color(hex: "#6E7975") : Color(hex: "#7A807D") }
    var hairline: Color { self == .dark ? Color(hex: "#3A4340") : Color(hex: "#C8C4B8") }
    var plate: Color { self == .dark ? Color(hex: "#262E2C") : Color(hex: "#E9E8E0") }

    var modelColor: Color { self == .dark ? .teal : .darkTeal }
    var okColor: Color { self == .dark ? .sage : .deepSage }
    var warnColor: Color { self == .dark ? .terracotta : .deepTerracotta }
    var errColor: Color { .clayRed }
    var barColor: Color { self == .dark ? .sage : .darkTeal }
    var barTrack: Color { self == .dark ? Color(hex: "#3A4340") : .sand }
}

struct Palette: Sendable {
    let enabled: Bool
    let theme: Theme

    init(enabled: Bool, theme: Theme = .dark) {
        self.enabled = enabled
        self.theme = theme
    }

    static func resolve(noColor: Bool, json: Bool) -> Palette {
        if noColor || json { return Palette(enabled: false) }
        if ProcessInfo.processInfo.environment["NO_COLOR"] != nil { return Palette(enabled: false) }
        return Palette(enabled: Terminal.isTTY(STDOUT_FILENO), theme: Theme.detect())
    }

    func bold(_ s: String) -> String {
        guard enabled else { return s }
        return "\u{1B}[1m\(s)\u{1B}[0m"
    }

    func heading(_ s: String) -> String { bold(paint(theme.primary, s)) }
    func ink(_ s: String) -> String { paint(theme.primary, s) }
    func accent(_ s: String) -> String { paint(theme.okColor, s) }
    func model(_ s: String) -> String { bold(paint(theme.modelColor, s)) }
    func terracotta(_ s: String) -> String { paint(theme.warnColor, s) }
    func ok(_ s: String) -> String { paint(theme.okColor, s) }
    func warn(_ s: String) -> String { paint(theme.warnColor, s) }
    func err(_ s: String) -> String { paint(theme.errColor, s) }

    func time(_ s: String) -> String { paint(theme.modelColor, s) }
    func dim(_ s: String) -> String { paint(theme.muted, s) }
    func faint(_ s: String) -> String { paint(theme.faint, s) }

    func paint(_ c: Color, _ s: String) -> String {
        guard enabled else { return s }
        return "\u{1B}[38;2;\(c.r);\(c.g);\(c.b)m\(s)\u{1B}[0m"
    }

    func badge(_ text: String, fg: Color, bg: Color) -> String {
        guard enabled else { return text }
        return "\u{1B}[38;2;\(fg.r);\(fg.g);\(fg.b);48;2;\(bg.r);\(bg.g);\(bg.b)m \(text) \u{1B}[0m"
    }

    func silverBadge() -> String {
        guard enabled else { return "Silver" }
        return badge("Silver", fg: .cream, bg: .darkTeal)
    }

    func speedupBadge(_ text: String) -> String {
        guard enabled else { return text }
        if theme == .dark {
            return badge(text, fg: .ink, bg: .sage)
        }
        return badge(text, fg: .cream, bg: .deepSage)
    }

    func rule(_ width: Int) -> String {
        paint(theme.hairline, String(repeating: "─", count: max(1, width)))
    }

    func bar(_ ratio: Double, width: Int, color: Color? = nil) -> String {
        let clamped = max(0, min(1, ratio))
        let total = max(1, width)
        let filled = min(total, max(clamped > 0 ? 1 : 0, Int((clamped * Double(total)).rounded())))
        let empty = total - filled
        let filledPart = String(repeating: "█", count: filled)
        let emptyPart = String(repeating: "░", count: empty)
        return paint(color ?? theme.barColor, filledPart) + paint(theme.barTrack, emptyPart)
    }

    func mark(_ s: String) -> String { bold(paint(theme.primary, s)) }

    func wordmark(_ s: String) -> String { bold(paint(theme.primary, s)) }
}
