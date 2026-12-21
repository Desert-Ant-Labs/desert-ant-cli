import Foundation

/// One styled line inside an approval preview (for example a unified diff line).
/// Raw `text` is sanitized before any ANSI palette color is applied.
struct ToolPreviewLine: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case meta
        case context
        case added
        case removed
        case plain
    }

    let kind: Kind
    let lineNumber: Int?
    let text: String
}

/// What a tool call would send off this machine or change on it. A read-only call has no
/// action and runs without asking; every other call needs the person's yes first.
struct ToolAction: Sendable, Equatable {
    enum Kind: String, Sendable, CaseIterable {
        /// Sends a request from this machine to the internet.
        case network
        /// Creates or changes a file.
        case write
    }

    let kind: Kind
    let tool: String
    /// The question the person answers, such as "Fetch https://example.com/a".
    let summary: String
    /// What a yes for the rest of the session covers, such as a host or a file path.
    let scope: String
    /// Optional plain-text preview shown under the question.
    let preview: String?
    /// Optional structured, diff-aware preview lines rendered with line numbers and palette colors.
    let previewLines: [ToolPreviewLine]
    /// Full untruncated diff lines when `previewLines` was truncated, enabling interactive `d` expansion.
    let fullPreviewLines: [ToolPreviewLine]
    /// When true (for example, an edit touches locked lines), session grants are bypassed and
    /// an explicit one-time confirmation is always required.
    let forcePrompt: Bool
    /// Optional high-visibility warning lines rendered above the diff (e.g. locked ranges touched).
    let warningLines: [String]
    /// Optional tailored message returned to the model when the user declines this action.
    let customDeclineMessage: String?

    init(
        kind: Kind,
        tool: String,
        summary: String,
        scope: String,
        preview: String? = nil,
        previewLines: [ToolPreviewLine] = [],
        fullPreviewLines: [ToolPreviewLine] = [],
        forcePrompt: Bool = false,
        warningLines: [String] = [],
        customDeclineMessage: String? = nil
    ) {
        self.kind = kind
        self.tool = tool
        self.summary = summary
        self.scope = scope
        self.preview = preview
        self.previewLines = previewLines
        self.fullPreviewLines = fullPreviewLines
        self.forcePrompt = forcePrompt
        self.warningLines = warningLines
        self.customDeclineMessage = customDeclineMessage
    }
}

/// A standing yes: every action of this kind within this scope runs without asking.
struct ToolGrant: Hashable, Sendable {
    let kind: ToolAction.Kind
    let scope: String
}

/// The person's answer to one approval question.
enum ToolApproval: Sendable, Equatable {
    case once
    case session
    case deny
}

enum ToolPermissionDecision: Sendable, Equatable {
    case allowed
    /// The person said no, by answer, Enter, or Ctrl-C.
    case declined(ToolAction)
    /// Nobody could be asked, such as when input is piped.
    case unanswered(ToolAction)

    /// The line shown under the tool call in the terminal.
    var summary: String? {
        switch self {
        case .allowed: return nil
        case .declined: return "Declined"
        case .unanswered: return "Did not run: there is no terminal to ask for approval on"
        }
    }

    /// The tool result the model reads, written so it tells the person plainly and does not guess.
    var modelMessage: String? {
        switch self {
        case .allowed:
            return nil
        case .declined(let action):
            if let custom = action.customDeclineMessage, !custom.isEmpty {
                return custom
            }
            return "Not run: the person you are talking with said no to \"\(action.summary)\". Tell them it did not run, and do not guess what it would have returned. Do not try it again unless they ask."
        case .unanswered(let action):
            return "Not run: \"\(action.summary)\" needs the approval of the person you are talking with, and there is no terminal to ask them on. Tell them it did not run, and do not guess what it would have returned."
        }
    }
}

/// Decides whether a tool call that reaches the network or changes a file may run. One
/// instance lives as long as the chat, so a yes for the session holds across turns until
/// `/clear`. With nobody to ask, the answer is no.
final class ToolPermissions: @unchecked Sendable {
    /// Returns nil when nobody can answer, such as when stdin is not a terminal.
    typealias Asker = (ToolAction) -> ToolApproval?

    private let lock = NSLock()
    private var grants: Set<ToolGrant>
    private let ask: Asker

    init(grants: Set<ToolGrant> = [], ask: @escaping Asker) {
        self.grants = grants
        self.ask = ask
    }

    /// Refuses every action. For callers with no person behind them.
    static let denyAll = ToolPermissions { _ in nil }

    /// Asks on the terminal when both stdin and stderr are one, and refuses otherwise.
    static func terminal(palette: Palette) -> ToolPermissions {
        ToolPermissions { action in
            guard Terminal.isTTY(STDIN_FILENO), Terminal.isTTY(STDERR_FILENO) else { return nil }
            return TerminalApprovalPrompt.ask(action, palette: palette)
        }
    }

    func authorize(_ action: ToolAction) -> ToolPermissionDecision {
        let grant = ToolGrant(kind: action.kind, scope: action.scope)
        if !action.forcePrompt && hasGrant(grant) { return .allowed }

        switch ask(action) {
        case .once:
            return .allowed
        case .session:
            if !action.forcePrompt {
                lock.withLock { _ = grants.insert(grant) }
            }
            return .allowed
        case .deny:
            return .declined(action)
        case nil:
            return .unanswered(action)
        }
    }

    func hasGrant(_ grant: ToolGrant) -> Bool {
        lock.withLock { grants.contains(grant) }
    }

    /// Drops standing grants for the session (all kinds when `kind` is nil).
    func reset(kind: ToolAction.Kind? = nil) {
        lock.withLock {
            if let kind {
                grants = grants.filter { $0.kind != kind }
            } else {
                grants.removeAll()
            }
        }
    }
}

/// The approval question on the terminal. Enter, Ctrl-C, or anything but yes is a no.
enum TerminalApprovalPrompt {
    static let maxPreviewLineChars = 110

    static func ask(_ action: ToolAction, palette p: Palette) -> ToolApproval {
        let safeSummary = sanitize(action.summary, allowNewlines: false)
        let safeScope = sanitize(action.scope, allowNewlines: false)
        Terminal.writeError("  \(p.warn("?")) \(p.heading(safeSummary))\n")
        for warnLine in action.warningLines {
            let safeWarn = sanitize(warnLine, allowNewlines: false)
            Terminal.writeError("    \(p.warn("!")) \(p.warn(safeWarn))\n")
        }
        if !action.previewLines.isEmpty {
            for formatted in formatPreviewLines(action.previewLines, palette: p) {
                Terminal.writeError("    \(formatted)\n")
            }
        } else if let preview = action.preview, !preview.isEmpty {
            let safePreview = sanitize(preview, allowNewlines: true)
            for line in safePreview.split(separator: "\n", omittingEmptySubsequences: false) {
                Terminal.writeError("    \(line)\n")
            }
        }

        var canExpand = action.fullPreviewLines.count > action.previewLines.count
        while true {
            let choices: String
            if action.forcePrompt {
                choices = canExpand
                    ? "y override lock once  ·  d full diff  ·  n no (keep locked)"
                    : "y override lock once  ·  n no (keep locked)"
            } else {
                choices = canExpand
                    ? "y yes  ·  a yes to \(safeScope) for this session  ·  d full diff  ·  n no"
                    : "y yes  ·  a yes to \(safeScope) for this session  ·  n no"
            }
            Terminal.writeError("    \(p.faint(choices))  \(p.model("›")) ")
            let answer = TerminalPrompt.readLineInterruptible()
            if TerminalPrompt.didCancelWithInterrupt || answer == nil {
                Terminal.writeError("\n")
                return .deny
            }
            let norm = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if canExpand && (norm == "d" || norm == "diff") {
                canExpand = false
                Terminal.writeError("\n")
                for formatted in formatPreviewLines(action.fullPreviewLines, palette: p) {
                    Terminal.writeError("    \(formatted)\n")
                }
                continue
            }
            let parsed = parse(answer)
            if action.forcePrompt && parsed == .session {
                return .once
            }
            return parsed
        }
    }

    /// Formats structured preview lines with right-aligned line numbers, sanitized content,
    /// word-wrapping for long prose lines, and 16-color palette styling.
    static func formatPreviewLines(
        _ lines: [ToolPreviewLine],
        palette p: Palette,
        maxChars: Int = maxPreviewLineChars
    ) -> [String] {
        let maxNum = lines.compactMap(\.lineNumber).max() ?? 0
        let gutterWidth = maxNum > 0 ? max(2, String(maxNum).count) : 0
        let wrapWidth = max(20, maxChars)
        let maxWrappedRows = 4

        func wrap(_ raw: String) -> [String] {
            let clean = sanitize(raw, allowNewlines: false)
            if clean.count <= wrapWidth { return [clean] }
            var out: [String] = []
            var remaining = Substring(clean)
            while !remaining.isEmpty {
                if remaining.count <= wrapWidth {
                    out.append(String(remaining))
                    break
                }
                if out.count == maxWrappedRows - 1 {
                    let prefix = String(remaining.prefix(max(1, wrapWidth - 3)))
                    out.append(prefix + "...")
                    break
                }
                let cutIdx = remaining.index(remaining.startIndex, offsetBy: wrapWidth)
                let slice = remaining[..<cutIdx]
                if let space = slice.lastIndex(of: " "), space > remaining.startIndex {
                    out.append(String(remaining[..<space]))
                    remaining = remaining[remaining.index(after: space)...]
                } else {
                    out.append(String(slice))
                    remaining = remaining[cutIdx...]
                }
            }
            return out.isEmpty ? [""] : out
        }

        func gutter(_ num: Int?) -> String {
            guard gutterWidth > 0 else { return "" }
            let raw = num.map(String.init) ?? ""
            let padded = String(repeating: " ", count: max(0, gutterWidth - raw.count)) + raw
            return p.faint(padded) + " "
        }

        var result: [String] = []
        for line in lines {
            let chunks = wrap(line.text)
            for (idx, chunk) in chunks.enumerated() {
                let first = idx == 0
                switch line.kind {
                case .meta:
                    result.append(gutter(nil) + p.faint(chunk))
                case .context:
                    result.append(gutter(first ? line.lineNumber : nil) + "  " + p.dim(chunk))
                case .added:
                    result.append(gutter(first ? line.lineNumber : nil) + p.ok((first ? "+ " : "  ") + chunk))
                case .removed:
                    result.append(gutter(first ? line.lineNumber : nil) + p.err((first ? "- " : "  ") + chunk))
                case .plain:
                    result.append(gutter(first ? line.lineNumber : nil) + chunk)
                }
            }
        }
        return result
    }

    /// Strips ANSI escape sequences and control characters so untrusted URLs, paths, or previews
    /// cannot spoof or overwrite the terminal approval prompt.
    static func sanitize(_ text: String, allowNewlines: Bool = false) -> String {
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count)
        var i = 0
        while i < scalars.count {
            let v = scalars[i].value
            if v == 0x1B {
                // Skip ESC sequences (CSI `ESC [`, OSC `ESC ]`, or single-char escapes).
                i += 1
                if i < scalars.count {
                    let next = scalars[i].value
                    if next == 0x5B { // '[' CSI
                        i += 1
                        while i < scalars.count {
                            let c = scalars[i].value
                            i += 1
                            if c >= 0x40 && c <= 0x7E { break }
                        }
                    } else if next == 0x5D { // ']' OSC
                        i += 1
                        while i < scalars.count {
                            let c = scalars[i].value
                            if c == 0x07 { i += 1; break }
                            if c == 0x1B, i + 1 < scalars.count, scalars[i + 1].value == 0x5C { // '\' ST
                                i += 2
                                break
                            }
                            i += 1
                        }
                    } else {
                        i += 1
                    }
                }
                continue
            }
            if v == 0x0A && allowNewlines {
                out.append(scalars[i])
            } else if v == 0x09 {
                out.append(UnicodeScalar(0x20)!)
            } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F) {
                // Drop control characters (including \r and C1 controls).
            } else {
                out.append(scalars[i])
            }
            i += 1
        }
        return String(out)
    }

    static func parse(_ answer: String?) -> ToolApproval {
        switch answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "y", "yes": return .once
        case "a", "always": return .session
        default: return .deny
        }
    }
}
