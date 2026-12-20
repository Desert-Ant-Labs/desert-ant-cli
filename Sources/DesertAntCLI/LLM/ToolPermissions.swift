import Foundation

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
    /// Shown under the question when there is more to see, such as a diff.
    let preview: String?

    init(kind: Kind, tool: String, summary: String, scope: String, preview: String? = nil) {
        self.kind = kind
        self.tool = tool
        self.summary = summary
        self.scope = scope
        self.preview = preview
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
        if hasGrant(grant) { return .allowed }

        switch ask(action) {
        case .once:
            return .allowed
        case .session:
            lock.withLock { _ = grants.insert(grant) }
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
    static func ask(_ action: ToolAction, palette p: Palette) -> ToolApproval {
        let safeSummary = sanitize(action.summary, allowNewlines: false)
        let safeScope = sanitize(action.scope, allowNewlines: false)
        Terminal.writeError("  \(p.warn("?")) \(p.heading(safeSummary))\n")
        if let preview = action.preview, !preview.isEmpty {
            let safePreview = sanitize(preview, allowNewlines: true)
            for line in safePreview.split(separator: "\n", omittingEmptySubsequences: false) {
                Terminal.writeError("    \(line)\n")
            }
        }
        let choices = "y yes  ·  a yes to \(safeScope) for this session  ·  n no"
        Terminal.writeError("    \(p.faint(choices))  \(p.model("›")) ")
        let answer = TerminalPrompt.readLineInterruptible()
        if TerminalPrompt.didCancelWithInterrupt || answer == nil {
            Terminal.writeError("\n")
        }
        return parse(answer)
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
