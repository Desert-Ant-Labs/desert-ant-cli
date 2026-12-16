import Foundation

/// Whether `da serve` opens the web chat in a browser. A pure function of the flags, the
/// environment, the terminal, and how the server listens, so the tests can cover every rule.
enum ServeBrowserOpen {
    enum Decision: Equatable {
        /// Leave the browser alone.
        case none
        /// `--open`, or a command that asked for the browser, such as `da bench --ui`.
        case forced
        /// Someone is at this machine, so `da serve` opens it on its own.
        case auto
    }

    enum Platform: Equatable {
        case macOS, windows, linux

        static var current: Platform {
            #if os(macOS)
            return .macOS
            #elseif os(Windows)
            return .windows
            #else
            return .linux
            #endif
        }
    }

    static let optOutVariable = "DESERTANT_NO_OPEN"

    static func decide(
        open: Bool,
        noOpen: Bool,
        uiEnabled: Bool,
        isExposed: Bool,
        stdinIsTTY: Bool,
        stderrIsTTY: Bool,
        environment: [String: String],
        platform: Platform = .current
    ) -> Decision {
        guard uiEnabled else { return .none }
        if open { return .forced }
        if noOpen || isOn(environment[optOutVariable]) { return .none }
        guard stdinIsTTY && stderrIsTTY else { return .none }
        let remote = ["SSH_CONNECTION", "SSH_TTY", "SSH_CLIENT", "CI"]
        if remote.contains(where: { isSet(environment[$0]) }) { return .none }
        guard !isExposed else { return .none }
        guard hasGUI(environment: environment, platform: platform) else { return .none }
        return .auto
    }

    static func hasGUI(environment: [String: String], platform: Platform) -> Bool {
        switch platform {
        case .macOS, .windows:
            return true
        case .linux:
            return isSet(environment["DISPLAY"]) || isSet(environment["WAYLAND_DISPLAY"])
        }
    }

    private static func isSet(_ value: String?) -> Bool {
        guard let value else { return false }
        return !value.isEmpty
    }

    private static func isOn(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else {
            return false
        }
        return !["0", "false", "no", "off"].contains(value)
    }
}
