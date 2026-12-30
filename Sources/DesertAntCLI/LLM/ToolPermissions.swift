import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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
    enum Kind: String, Codable, Sendable, CaseIterable {
        /// Sends a request from this machine to the internet.
        case network
        /// Creates or changes a file.
        case write
        /// Runs a local command inside the connected working folder.
        case command
    }

    let kind: Kind
    let tool: String
    /// The question the person answers, such as "Fetch https://example.com/a".
    let summary: String
    /// What a yes for the rest of the session covers, such as a host or a file path.
    let scope: String
    /// Optional full target string used for allowlist matching when `scope` is shortened
    /// (for example full command tokens for `workspace_run`).
    let matchTarget: String?
    /// Optional plain-text preview shown under the question.
    let preview: String?
    /// Optional structured, diff-aware preview lines rendered with line numbers and palette colors.
    let previewLines: [ToolPreviewLine]
    /// Full untruncated diff lines when `previewLines` was truncated, enabling interactive `d` expansion.
    let fullPreviewLines: [ToolPreviewLine]
    /// When true (for example, an edit touches locked lines), persistent allowlists and auto-edit
    /// are bypassed.
    let forcePrompt: Bool
    /// When true, the user may grant a session-only (in-memory) approval for `scope` even when
    /// `forcePrompt` blocks persistent project rules. Defaults to `!forcePrompt`.
    let allowSessionGrant: Bool
    /// Optional high-visibility warning lines rendered above the diff (e.g. locked ranges touched).
    let warningLines: [String]
    /// Optional tailored message returned to the model when the user declines this action.
    let customDeclineMessage: String?

    init(
        kind: Kind,
        tool: String,
        summary: String,
        scope: String,
        matchTarget: String? = nil,
        preview: String? = nil,
        previewLines: [ToolPreviewLine] = [],
        fullPreviewLines: [ToolPreviewLine] = [],
        forcePrompt: Bool = false,
        allowSessionGrant: Bool? = nil,
        warningLines: [String] = [],
        customDeclineMessage: String? = nil
    ) {
        self.kind = kind
        self.tool = tool
        self.summary = summary
        self.scope = scope
        self.matchTarget = matchTarget
        self.preview = preview
        self.previewLines = previewLines
        self.fullPreviewLines = fullPreviewLines
        self.forcePrompt = forcePrompt
        self.allowSessionGrant = allowSessionGrant ?? !forcePrompt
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
    case project
    case autoEditSession
    case alwaysWeb
    case deny
}

/// Structured result from prompting the user, including the single key pressed when known.
struct ToolApprovalOutcome: Sendable, Equatable {
    let approval: ToolApproval
    let key: String?

    var transcriptDecision: String {
        switch approval {
        case .once: return "once"
        case .session: return "always"
        case .project: return "project"
        case .autoEditSession: return "auto_edit"
        case .alwaysWeb: return "always_web"
        case .deny: return "no"
        }
    }
}

/// Hooks fired around interactive approval prompts so transcripts record every request and answer
/// and background terminal readers can yield stdin cleanly.
struct ToolApprovalObserver: @unchecked Sendable {
    let beforePrompt: () -> Void
    let afterPrompt: () -> Void
    let onRequest: (_ approvalId: String, _ callId: String?, _ action: ToolAction, _ promptText: String, _ choices: [ChatTranscript.ApprovalChoice]) -> Void
    let onResponse: (_ approvalId: String, _ callId: String?, _ action: ToolAction, _ decision: String, _ key: String?) -> Void

    init(
        beforePrompt: @escaping () -> Void = {},
        afterPrompt: @escaping () -> Void = {},
        onRequest: @escaping (_ approvalId: String, _ callId: String?, _ action: ToolAction, _ promptText: String, _ choices: [ChatTranscript.ApprovalChoice]) -> Void = { _, _, _, _, _ in },
        onResponse: @escaping (_ approvalId: String, _ callId: String?, _ action: ToolAction, _ decision: String, _ key: String?) -> Void = { _, _, _, _, _ in }
    ) {
        self.beforePrompt = beforePrompt
        self.afterPrompt = afterPrompt
        self.onRequest = onRequest
        self.onResponse = onResponse
    }
}

enum ToolPermissionDecision: Sendable, Equatable {
    case allowed
    /// The person said no, by answer, Enter, Esc, or Ctrl-C.
    case declined(ToolAction)
    /// Nobody could be asked, such as when input is piped.
    case unanswered(ToolAction)

    var isDeclined: Bool {
        switch self {
        case .allowed: return false
        case .declined, .unanswered: return true
        }
    }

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
    typealias DetailedAsker = (ToolAction) -> ToolApprovalOutcome?

    private let lock = NSLock()
    private var grants: Set<ToolGrant>
    private let allowAllEnabled: Bool
    private var autoEditEnabled: Bool
    private var alwaysAllowWebEnabled: Bool
    private var projectRules: [PermissionStore.Rule]
    private var sessionRules: [PermissionStore.Rule]
    private var projectSaveEnabled: Bool
    private var onSaveProjectRule: ((PermissionStore.Rule) -> Void)?
    private var onEnableAlwaysWeb: (() -> Void)?
    private var onEnableAutoEditSession: (() -> Void)?
    private let askDetailed: DetailedAsker
    private var observer: ToolApprovalObserver?

    init(
        grants: Set<ToolGrant> = [],
        allowAll: Bool = false,
        autoEdit: Bool = false,
        alwaysAllowWeb: Bool = false,
        projectRules: [PermissionStore.Rule] = [],
        sessionRules: [PermissionStore.Rule] = [],
        canSaveProjectRule: Bool = false,
        ask: @escaping Asker
    ) {
        self.grants = grants
        self.allowAllEnabled = allowAll
        self.autoEditEnabled = autoEdit
        self.alwaysAllowWebEnabled = alwaysAllowWeb
        self.projectRules = projectRules
        self.sessionRules = sessionRules
        self.projectSaveEnabled = canSaveProjectRule
        self.askDetailed = { action in
            ask(action).map { ToolApprovalOutcome(approval: $0, key: nil) }
        }
    }

    init(
        grants: Set<ToolGrant> = [],
        allowAll: Bool = false,
        autoEdit: Bool = false,
        alwaysAllowWeb: Bool = false,
        projectRules: [PermissionStore.Rule] = [],
        sessionRules: [PermissionStore.Rule] = [],
        canSaveProjectRule: Bool = false,
        observer: ToolApprovalObserver? = nil,
        onSaveProjectRule: ((PermissionStore.Rule) -> Void)? = nil,
        onEnableAlwaysWeb: (() -> Void)? = nil,
        askDetailed: @escaping DetailedAsker
    ) {
        self.grants = grants
        self.allowAllEnabled = allowAll
        self.autoEditEnabled = autoEdit
        self.alwaysAllowWebEnabled = alwaysAllowWeb
        self.projectRules = projectRules
        self.sessionRules = sessionRules
        self.projectSaveEnabled = canSaveProjectRule
        self.observer = observer
        self.onSaveProjectRule = onSaveProjectRule
        self.onEnableAlwaysWeb = onEnableAlwaysWeb
        self.askDetailed = askDetailed
    }

    func setObserver(_ observer: ToolApprovalObserver?) {
        lock.withLock { self.observer = observer }
    }

    var isAllowAllEnabled: Bool {
        allowAllEnabled
    }

    var isAutoEditEnabled: Bool {
        lock.withLock { autoEditEnabled }
    }

    func setAutoEdit(_ enabled: Bool) {
        lock.withLock { autoEditEnabled = enabled }
    }

    var isAlwaysAllowWebEnabled: Bool {
        lock.withLock { alwaysAllowWebEnabled }
    }

    func setAlwaysAllowWeb(_ enabled: Bool) {
        lock.withLock { alwaysAllowWebEnabled = enabled }
    }

    var currentProjectRules: [PermissionStore.Rule] {
        lock.withLock { projectRules }
    }

    var currentSessionRules: [PermissionStore.Rule] {
        lock.withLock { sessionRules }
    }

    var currentSessionGrants: [ToolGrant] {
        lock.withLock {
            grants.sorted {
                if $0.kind.rawValue != $1.kind.rawValue { return $0.kind.rawValue < $1.kind.rawValue }
                return $0.scope < $1.scope
            }
        }
    }

    func setProjectRules(_ rules: [PermissionStore.Rule], canSave: Bool) {
        lock.withLock {
            self.projectRules = rules
            self.projectSaveEnabled = canSave
        }
    }

    func addProjectRule(_ rule: PermissionStore.Rule) {
        lock.withLock {
            if !projectRules.contains(rule) {
                projectRules.append(rule)
            }
        }
    }

    func addSessionRule(_ rule: PermissionStore.Rule) {
        lock.withLock {
            if !sessionRules.contains(rule) {
                sessionRules.append(rule)
            }
        }
    }

    func setPersistenceHooks(
        onSaveProjectRule: ((PermissionStore.Rule) -> Void)?,
        onEnableAlwaysWeb: (() -> Void)?,
        onEnableAutoEditSession: (() -> Void)? = nil
    ) {
        lock.withLock {
            self.onSaveProjectRule = onSaveProjectRule
            self.onEnableAlwaysWeb = onEnableAlwaysWeb
            self.onEnableAutoEditSession = onEnableAutoEditSession
        }
    }

    /// Refuses every action. For callers with no person behind them.
    static let denyAll = ToolPermissions { _ in nil }

    /// Approves every action without prompting, even when stdin is not a terminal.
    /// Used only when `--allow-all` / `--yolo` is explicitly passed on the CLI.
    static let allowAll = ToolPermissions(allowAll: true) { _ in .once }

    /// Asks on the terminal when both stdin and stderr are one, and refuses otherwise.
    static func terminal(
        palette: Palette,
        allowAll: Bool = false,
        autoEdit: Bool = false,
        alwaysAllowWeb: Bool = false,
        projectRules: [PermissionStore.Rule] = [],
        sessionRules: [PermissionStore.Rule] = [],
        canSaveProjectRule: Bool = false,
        observer: ToolApprovalObserver? = nil,
        onSaveProjectRule: ((PermissionStore.Rule) -> Void)? = nil,
        onEnableAlwaysWeb: (() -> Void)? = nil
    ) -> ToolPermissions {
        final class WeakRef: @unchecked Sendable {
            weak var value: ToolPermissions?
        }
        let ref = WeakRef()
        let perms = ToolPermissions(
            allowAll: allowAll,
            autoEdit: autoEdit,
            alwaysAllowWeb: alwaysAllowWeb,
            projectRules: projectRules,
            sessionRules: sessionRules,
            canSaveProjectRule: canSaveProjectRule,
            observer: observer,
            onSaveProjectRule: onSaveProjectRule,
            onEnableAlwaysWeb: onEnableAlwaysWeb
        ) { action in
            guard Terminal.isTTY(STDIN_FILENO), Terminal.isTTY(STDERR_FILENO) else { return nil }
            let allowProject = ref.value?.lock.withLock { ref.value?.projectSaveEnabled ?? false } ?? canSaveProjectRule
            let allowAlwaysWeb = action.kind == .network && !(ref.value?.isAlwaysAllowWebEnabled ?? alwaysAllowWeb)
            let allowAutoEdit = PermissionStore.isAutoEditEligible(action) && !(ref.value?.isAutoEditEnabled ?? autoEdit)
            return TerminalApprovalPrompt.askDetailed(
                action,
                palette: palette,
                allowProject: allowProject,
                allowAlwaysWeb: allowAlwaysWeb,
                allowAutoEdit: allowAutoEdit
            )
        }
        ref.value = perms
        return perms
    }

    func authorize(_ action: ToolAction, callId: String? = nil) -> ToolPermissionDecision {
        if allowAllEnabled {
            return .allowed
        }
        let grant = ToolGrant(kind: action.kind, scope: action.scope)
        if isPreAuthorized(action, grant: grant) {
            return .allowed
        }

        let (currentObserver, allowProject, allowAlwaysWeb, allowAutoEdit) = lock.withLock {
            (
                observer,
                projectSaveEnabled && !action.forcePrompt,
                action.kind == .network && !action.forcePrompt && !alwaysAllowWebEnabled,
                PermissionStore.isAutoEditEligible(action) && !autoEditEnabled
            )
        }
        let approvalId = "apr_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())"
        let promptText = TerminalApprovalPrompt.promptLine(for: action)
        let choices = TerminalApprovalPrompt.choices(
            for: action,
            canExpand: action.fullPreviewLines.count > action.previewLines.count,
            allowProject: allowProject,
            allowAlwaysWeb: allowAlwaysWeb,
            allowAutoEdit: allowAutoEdit
        )

        currentObserver?.beforePrompt()
        currentObserver?.onRequest(approvalId, callId, action, promptText, choices)
        let outcome = askDetailed(action)
        currentObserver?.afterPrompt()

        guard let outcome else {
            currentObserver?.onResponse(approvalId, callId, action, "unanswered", nil)
            return .unanswered(action)
        }

        let effectiveApproval: ToolApproval = {
            if outcome.approval == .session && !action.allowSessionGrant {
                return .once
            }
            if action.forcePrompt && (outcome.approval == .project || outcome.approval == .alwaysWeb || outcome.approval == .autoEditSession) {
                return .once
            }
            if outcome.approval == .project && !allowProject {
                return action.allowSessionGrant ? .session : .once
            }
            if outcome.approval == .alwaysWeb && action.kind != .network {
                return .once
            }
            if outcome.approval == .autoEditSession && !PermissionStore.isAutoEditEligible(action) {
                return .once
            }
            return outcome.approval
        }()

        let effectiveDecision: String
        var savedRule: PermissionStore.Rule? = nil
        var enabledAlwaysWeb = false
        var enabledAutoEdit = false
        switch effectiveApproval {
        case .once:
            effectiveDecision = "once"
        case .session:
            effectiveDecision = "always"
            if action.allowSessionGrant {
                lock.withLock { _ = grants.insert(grant) }
            }
        case .project:
            effectiveDecision = "project"
            if !action.forcePrompt {
                let rule = PermissionStore.Rule(kind: action.kind, pattern: action.scope)
                lock.withLock {
                    _ = grants.insert(grant)
                    if !projectRules.contains(rule) {
                        projectRules.append(rule)
                    }
                }
                savedRule = rule
            }
        case .autoEditSession:
            effectiveDecision = "auto_edit"
            if PermissionStore.isAutoEditEligible(action) {
                lock.withLock {
                    autoEditEnabled = true
                    _ = grants.insert(grant)
                }
                enabledAutoEdit = true
            }
        case .alwaysWeb:
            effectiveDecision = "always_web"
            if !action.forcePrompt && action.kind == .network {
                lock.withLock {
                    alwaysAllowWebEnabled = true
                    _ = grants.insert(grant)
                }
                enabledAlwaysWeb = true
            }
        case .deny:
            effectiveDecision = "no"
        }

        if let savedRule {
            let hook = lock.withLock { onSaveProjectRule }
            hook?(savedRule)
        }
        if enabledAlwaysWeb {
            let hook = lock.withLock { onEnableAlwaysWeb }
            hook?()
        }
        if enabledAutoEdit {
            let hook = lock.withLock { onEnableAutoEditSession }
            hook?()
        }

        currentObserver?.onResponse(approvalId, callId, action, effectiveDecision, outcome.key)

        switch effectiveApproval {
        case .once, .session, .project, .autoEditSession, .alwaysWeb:
            return .allowed
        case .deny:
            return .declined(action)
        }
    }

    private func isPreAuthorized(_ action: ToolAction, grant: ToolGrant) -> Bool {
        if action.forcePrompt {
            guard action.allowSessionGrant else { return false }
            return lock.withLock { grants.contains(grant) }
        }
        return lock.withLock {
            if grants.contains(grant) { return true }
            if autoEditEnabled && PermissionStore.isAutoEditEligible(action) { return true }
            if alwaysAllowWebEnabled && action.kind == .network { return true }
            if projectRules.contains(where: { PermissionStore.matches($0, action: action) }) { return true }
            if sessionRules.contains(where: { PermissionStore.matches($0, action: action) }) { return true }
            return false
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

/// The approval question on the terminal.
/// Every tool (edits, writes, web, specialist tools) uses the same `? ` line starting at column 0
/// and accepts a single keypress with no Enter on a TTY.
enum TerminalApprovalPrompt {
    static let maxPreviewLineChars = 110

    /// The exact plain-text first line displayed at column 0 (and recorded in `approval_request.prompt`).
    static func promptLine(for action: ToolAction) -> String {
        let safeSummary = sanitize(action.summary, allowNewlines: false)
        return "? \(safeSummary)"
    }

    /// Structured single-key choices shown under the question and recorded in `approval_request.choices`.
    static func choices(
        for action: ToolAction,
        canExpand: Bool,
        allowProject: Bool = false,
        allowAlwaysWeb: Bool = false,
        allowAutoEdit: Bool = false
    ) -> [ChatTranscript.ApprovalChoice] {
        let safeScope = sanitize(action.scope, allowNewlines: false)
        var list: [ChatTranscript.ApprovalChoice] = []
        if action.forcePrompt {
            let isLockOverride = action.kind == .write
                && !action.scope.lowercased().hasPrefix("git:")
                && action.warningLines.contains(where: { $0.lowercased().contains("locked") })
            let isProtectedPath = action.kind == .write
                && !isLockOverride
                && action.warningLines.contains(where: { $0.lowercased().contains("protected path") })
            let yesLabel: String = {
                if isLockOverride { return "override lock once" }
                if isProtectedPath { return "edit once" }
                if action.kind == .command { return "run once" }
                return "yes once"
            }()
            let noLabel = isLockOverride ? "no (keep locked)" : "no"
            list.append(.init(key: "y", label: yesLabel, action: "once"))
            if action.allowSessionGrant {
                let compactScope = safeScope.count > 24 ? String(safeScope.prefix(21)) + "..." : safeScope
                list.append(.init(key: "a", label: "allow \(compactScope) this chat", action: "always"))
            }
            if canExpand {
                list.append(.init(key: "d", label: "full diff", action: "expand"))
            }
            list.append(.init(key: "n", label: noLabel, action: "no"))
        } else {
            list.append(.init(key: "y", label: "yes", action: "once"))
            if action.allowSessionGrant {
                let compactScope = safeScope.count > 26 ? String(safeScope.prefix(23)) + "..." : safeScope
                list.append(.init(key: "a", label: "allow \(compactScope)", action: "always"))
            }
            if allowAutoEdit && PermissionStore.isAutoEditEligible(action) {
                list.append(.init(key: "e", label: "auto-edit", action: "auto_edit"))
            }
            if allowProject {
                list.append(.init(key: "p", label: "allow in project", action: "project"))
            }
            if allowAlwaysWeb && action.kind == .network {
                list.append(.init(key: "w", label: "always web", action: "always_web"))
            }
            if canExpand {
                list.append(.init(key: "d", label: "full diff", action: "expand"))
            }
            list.append(.init(key: "n", label: "no", action: "no"))
        }
        return list
    }

    static func formatChoicesLine(_ choices: [ChatTranscript.ApprovalChoice]) -> String {
        choices.map { "\($0.key) \($0.label)" }.joined(separator: "  ·  ")
    }

    /// Formats single-key choices with subtle keycap emphasis and width-aware line wrapping
    /// so approval options never split mid-label on narrow terminals.
    static func formatStyledChoiceLines(
        _ choices: [ChatTranscript.ApprovalChoice],
        maxWidth: Int = ChatChrome.cardWidth(),
        palette p: Palette
    ) -> [String] {
        let sepPlain = "  ·  "
        let sepStyled = p.paint(.hairline, "  ·  ")
        let budget = max(28, maxWidth - 6)

        func styledItem(_ c: ChatTranscript.ApprovalChoice) -> (plain: String, styled: String) {
            let plain = "\(c.key) \(c.label)"
            guard p.enabled else { return (plain, plain) }
            let keyStyled: String = switch c.key {
            case "y": p.ok(c.key)
            case "n": p.dim(c.key)
            case "e": p.warn(c.key)
            default: p.ink(c.key)
            }
            return (plain, "\(keyStyled) \(p.faint(c.label))")
        }

        var lines: [String] = []
        var curPlainLen = 0
        var curStyled = ""
        for choice in choices {
            let item = styledItem(choice)
            let addLen = curPlainLen == 0 ? item.plain.count : sepPlain.count + item.plain.count
            if curPlainLen > 0 && curPlainLen + addLen > budget {
                lines.append(curStyled)
                curPlainLen = item.plain.count
                curStyled = item.styled
            } else {
                if curPlainLen > 0 {
                    curStyled += sepStyled
                    curPlainLen += sepPlain.count
                }
                curStyled += item.styled
                curPlainLen += item.plain.count
            }
        }
        if !curStyled.isEmpty {
            lines.append(curStyled)
        }
        return lines
    }

    static func ask(_ action: ToolAction, palette p: Palette) -> ToolApproval {
        askDetailed(action, palette: p).approval
    }

    static func askDetailed(
        _ action: ToolAction,
        palette p: Palette,
        allowProject: Bool = false,
        allowAlwaysWeb: Bool = false,
        allowAutoEdit: Bool = false
    ) -> ToolApprovalOutcome {
        let safeSummary = sanitize(action.summary, allowNewlines: false)
        // Starts with `? ` at column 0 so both terminal readers and Swarm recognize every approval uniformly.
        Terminal.writeError("\(p.warn("?")) \(p.heading(safeSummary))\n")
        for warnLine in action.warningLines {
            let safeWarn = sanitize(warnLine, allowNewlines: false)
            Terminal.writeError("  \(p.warn("!")) \(p.warn(safeWarn))\n")
        }
        if !action.previewLines.isEmpty {
            for formatted in formatPreviewLines(action.previewLines, palette: p) {
                Terminal.writeError("  \(formatted)\n")
            }
        } else if let preview = action.preview, !preview.isEmpty {
            let safePreview = sanitize(preview, allowNewlines: true)
            for line in safePreview.split(separator: "\n", omittingEmptySubsequences: false) {
                Terminal.writeError("  \(line)\n")
            }
        }

        let effectiveAllowProject = allowProject && !action.forcePrompt
        let effectiveAllowAlwaysWeb = allowAlwaysWeb && !action.forcePrompt && action.kind == .network
        let effectiveAllowAutoEdit = allowAutoEdit && PermissionStore.isAutoEditEligible(action)
        var canExpand = action.fullPreviewLines.count > action.previewLines.count
        while true {
            let currentChoices = choices(
                for: action,
                canExpand: canExpand,
                allowProject: effectiveAllowProject,
                allowAlwaysWeb: effectiveAllowAlwaysWeb,
                allowAutoEdit: effectiveAllowAutoEdit
            )
            let choiceLines = formatStyledChoiceLines(currentChoices, palette: p)
            if choiceLines.count <= 1 {
                Terminal.writeError("  \(choiceLines.first ?? "")  \(p.model("›")) ")
            } else {
                for line in choiceLines.dropLast() {
                    Terminal.writeError("  \(line)\n")
                }
                Terminal.writeError("  \(choiceLines.last ?? "")  \(p.model("›")) ")
            }

            #if !os(Windows)
            if Terminal.isTTY(STDIN_FILENO),
               let keyOutcome = readSingleKey(
                   allowAlways: action.allowSessionGrant,
                   allowProject: effectiveAllowProject,
                   allowAlwaysWeb: effectiveAllowAlwaysWeb,
                   allowAutoEdit: effectiveAllowAutoEdit,
                   allowExpand: canExpand
               ) {
                switch keyOutcome {
                case .expand:
                    Terminal.writeError("d\n")
                    canExpand = false
                    for formatted in formatPreviewLines(action.fullPreviewLines, palette: p) {
                        Terminal.writeError("  \(formatted)\n")
                    }
                    continue
                case .answer(let outcome):
                    let echo = outcome.key.flatMap { $0.count == 1 ? $0 : nil } ?? ""
                    Terminal.writeError("\(echo)\n")
                    return outcome
                }
            }
            #endif

            let answer = TerminalPrompt.readLineInterruptible()
            if TerminalPrompt.didCancelWithInterrupt || answer == nil {
                Terminal.writeError("\n")
                return ToolApprovalOutcome(approval: .deny, key: TerminalPrompt.didCancelWithInterrupt ? "ctrl-c" : "eof")
            }
            let norm = answer?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            if canExpand && (norm == "d" || norm == "diff") {
                canExpand = false
                Terminal.writeError("\n")
                for formatted in formatPreviewLines(action.fullPreviewLines, palette: p) {
                    Terminal.writeError("  \(formatted)\n")
                }
                continue
            }
            let parsed = parse(answer)
            if parsed == .session && !action.allowSessionGrant {
                return ToolApprovalOutcome(approval: .once, key: "y")
            }
            if action.forcePrompt && (parsed == .project || parsed == .alwaysWeb || parsed == .autoEditSession) {
                return ToolApprovalOutcome(approval: .once, key: "y")
            }
            if parsed == .project && !effectiveAllowProject {
                return action.allowSessionGrant
                    ? ToolApprovalOutcome(approval: .session, key: "a")
                    : ToolApprovalOutcome(approval: .once, key: "y")
            }
            if parsed == .alwaysWeb && !effectiveAllowAlwaysWeb {
                return ToolApprovalOutcome(approval: .once, key: "y")
            }
            if parsed == .autoEditSession && !effectiveAllowAutoEdit {
                return ToolApprovalOutcome(approval: .once, key: "y")
            }
            let key: String? = norm.isEmpty ? "enter" : String(norm.prefix(1))
            return ToolApprovalOutcome(approval: parsed, key: key)
        }
    }

    enum SingleKeyEvent: Equatable, Sendable {
        case expand
        case answer(ToolApprovalOutcome)
    }

    /// Maps one raw byte (plus `isBareEscape` when the byte is `0x1B`) to an approval event.
    /// Returns `nil` for unrecognized keys so accidental bumps do not abort the prompt.
    static func interpretSingleKeyByte(
        _ byte: UInt8,
        allowAlways: Bool,
        allowProject: Bool = false,
        allowAlwaysWeb: Bool = false,
        allowAutoEdit: Bool = false,
        allowExpand: Bool,
        isBareEscape: Bool = true
    ) -> SingleKeyEvent? {
        switch byte {
        case UInt8(ascii: "y"), UInt8(ascii: "Y"):
            return .answer(ToolApprovalOutcome(approval: .once, key: "y"))
        case UInt8(ascii: "a"), UInt8(ascii: "A"):
            guard allowAlways else { return nil }
            return .answer(ToolApprovalOutcome(approval: .session, key: "a"))
        case UInt8(ascii: "e"), UInt8(ascii: "E"):
            guard allowAutoEdit else { return nil }
            return .answer(ToolApprovalOutcome(approval: .autoEditSession, key: "e"))
        case UInt8(ascii: "p"), UInt8(ascii: "P"):
            guard allowProject else { return nil }
            return .answer(ToolApprovalOutcome(approval: .project, key: "p"))
        case UInt8(ascii: "w"), UInt8(ascii: "W"):
            guard allowAlwaysWeb else { return nil }
            return .answer(ToolApprovalOutcome(approval: .alwaysWeb, key: "w"))
        case UInt8(ascii: "d"), UInt8(ascii: "D"):
            guard allowExpand else { return nil }
            return .expand
        case UInt8(ascii: "n"), UInt8(ascii: "N"):
            return .answer(ToolApprovalOutcome(approval: .deny, key: "n"))
        case 0x0D, 0x0A: // Enter
            return .answer(ToolApprovalOutcome(approval: .deny, key: "enter"))
        case 0x03: // Ctrl-C
            return .answer(ToolApprovalOutcome(approval: .deny, key: "ctrl-c"))
        case 0x04: // Ctrl-D
            return .answer(ToolApprovalOutcome(approval: .deny, key: "eof"))
        case 0x1B: // Esc (only bare Esc denies; CSI/SS3 sequences are ignored)
            return isBareEscape ? .answer(ToolApprovalOutcome(approval: .deny, key: "esc")) : nil
        default:
            return nil
        }
    }

    #if !os(Windows)
    /// Reads one single keypress directly from the TTY with no Enter required.
    private static func readSingleKey(
        allowAlways: Bool,
        allowProject: Bool,
        allowAlwaysWeb: Bool,
        allowAutoEdit: Bool,
        allowExpand: Bool
    ) -> SingleKeyEvent? {
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { return nil }
        var raw = original
        raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
        raw.c_iflag &= ~tcflag_t(IXON | ICRNL)
        withUnsafeMutablePointer(to: &raw.c_cc) { ptr in
            let buf = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: cc_t.self)
            buf[Int(VMIN)] = 1
            buf[Int(VTIME)] = 0
        }
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { return nil }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }

        TerminalPrompt.resetInterruptState()
        while true {
            var b: UInt8 = 0
            let n = read(STDIN_FILENO, &b, 1)
            if n < 0 {
                if errno == EINTR { continue }
                return .answer(ToolApprovalOutcome(approval: .deny, key: "eof"))
            }
            if n == 0 {
                return .answer(ToolApprovalOutcome(approval: .deny, key: "eof"))
            }
            var isBareEscape = true
            if b == 0x1B {
                // Drain trailing escape-sequence bytes (e.g. arrow keys) within 20ms.
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                if poll(&pfd, 1, 20) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
                    isBareEscape = false
                    var discard: UInt8 = 0
                    while true {
                        var more = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                        guard poll(&more, 1, 10) > 0 && (more.revents & Int16(POLLIN)) != 0 else { break }
                        if read(STDIN_FILENO, &discard, 1) <= 0 { break }
                    }
                }
            }
            if b == 0x03 {
                TerminalPrompt.markInterrupted()
            }
            if let event = interpretSingleKeyByte(
                b,
                allowAlways: allowAlways,
                allowProject: allowProject,
                allowAlwaysWeb: allowAlwaysWeb,
                allowAutoEdit: allowAutoEdit,
                allowExpand: allowExpand,
                isBareEscape: isBareEscape
            ) {
                return event
            }
        }
    }
    #endif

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
            if v == 0x0A {
                if allowNewlines {
                    out.append(scalars[i])
                } else if out.last != UnicodeScalar(0x20) {
                    out.append(UnicodeScalar(0x20)!)
                }
            } else if v == 0x09 {
                out.append(UnicodeScalar(0x20)!)
            } else if v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F)
                || (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069)
                || v == 0x200E || v == 0x200F || v == 0x061C {
                // Drop control characters and Unicode BiDi override/isolate controls.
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
        case "e", "auto", "auto-edit", "autoedit": return .autoEditSession
        case "p", "project": return .project
        case "w", "web": return .alwaysWeb
        default: return .deny
        }
    }
}
