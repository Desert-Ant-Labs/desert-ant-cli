import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Displays PNG images inline in supporting modern terminals (Ghostty, Kitty, WezTerm, iTerm2).
/// Falls back silently to a no-op in unsupported terminals, tmux, or non-TTY stdout.
enum InlineImage {
    enum ProtocolKind: Equatable {
        case kitty
        case iterm2
        case none
    }

    static func detectProtocol(env: [String: String] = ProcessInfo.processInfo.environment) -> ProtocolKind {
        // Avoid raw graphics escape sequences inside multiplexers that drop or mangle them.
        if env["TMUX"] != nil || env["STY"] != nil {
            return .none
        }
        let termProgram = (env["TERM_PROGRAM"] ?? "").lowercased()
        let term = (env["TERM"] ?? "").lowercased()

        if termProgram == "ghostty" || term.contains("ghostty") || term.contains("kitty") || env["KITTY_WINDOW_ID"] != nil {
            return .kitty
        }
        if termProgram.contains("iterm") || termProgram == "wezterm" {
            return .iterm2
        }
        return .none
    }

    /// Writes an inline PNG preview to stderr (or returns false if unsupported / unreadable).
    @discardableResult
    static func displayPNG(at path: String, maxColumns: Int = 72) -> Bool {
        guard Terminal.isTTY(STDERR_FILENO) else { return false }
        let kind = detectProtocol()
        guard kind != .none else { return false }
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else {
            return false
        }
        // Guard against huge payloads.
        guard data.count <= 4 * 1024 * 1024 else { return false }

        let encoded = data.base64EncodedString()
        switch kind {
        case .kitty:
            let payload = formatKittyPayload(base64PNG: encoded, columns: maxColumns)
            Terminal.writeError("\n" + payload + "\n")
            return true
        case .iterm2:
            let payload = formatITerm2Payload(base64PNG: encoded, byteCount: data.count, columns: maxColumns)
            Terminal.writeError("\n" + payload + "\n")
            return true
        case .none:
            return false
        }
    }

    static func formatKittyPayload(base64PNG: String, columns: Int = 72) -> String {
        let chunkSize = 4096
        var out = ""
        var idx = base64PNG.startIndex
        var first = true
        while idx < base64PNG.endIndex {
            let next = base64PNG.index(idx, offsetBy: chunkSize, limitedBy: base64PNG.endIndex) ?? base64PNG.endIndex
            let more = next < base64PNG.endIndex ? 1 : 0
            let chunk = base64PNG[idx..<next]
            if first {
                out += "\u{1B}_Ga=T,f=100,c=\(columns),m=\(more);\(chunk)\u{1B}\\"
                first = false
            } else {
                out += "\u{1B}_Gm=\(more);\(chunk)\u{1B}\\"
            }
            idx = next
        }
        return out
    }

    static func formatITerm2Payload(base64PNG: String, byteCount: Int, columns: Int = 72) -> String {
        "\u{1B}]1337;File=inline=1;size=\(byteCount);width=\(columns);preserveAspectRatio=1:\(base64PNG)\u{07}"
    }
}
