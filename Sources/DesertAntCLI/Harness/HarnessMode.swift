import Foundation

/// Unified 3-mode interaction state shared across CLI (`Shift+Tab` / `/mode`), Web Chat, and Swarm.
///
/// - `ask`: Default balanced mode. Confirms every edit and command unless covered by a project rule.
/// - `plan`: Strictly read-only exploration. The assistant reads files, inspects outlines/git/web,
///   and presents a clear numbered plan before making any edits or running commands.
/// - `autoEdit`: Edits unlocked, unprotected files without asking (locked lines, protected paths,
///   Git commits, and commands still ask).
enum HarnessMode: String, Codable, Equatable, CaseIterable, Sendable {
    case ask = "ask"
    case plan = "plan"
    case autoEdit = "auto-edit"

    var displayLabel: String {
        switch self {
        case .plan: return "Plan first"
        case .ask: return "Ask before editing"
        case .autoEdit: return "Auto-edit"
        }
    }

    var shortLabel: String {
        switch self {
        case .plan: return "plan"
        case .ask: return "ask"
        case .autoEdit: return "auto-edit"
        }
    }

    static func parse(_ raw: String) -> HarnessMode? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "plan", "plan-first", "readonly", "read-only":
            return .plan
        case "ask", "confirm", "default", "normal":
            return .ask
        case "auto", "auto-edit", "autoedit", "edit":
            return .autoEdit
        default:
            return nil
        }
    }

    /// Safe cycle order (`ask -> plan -> auto-edit -> ask`) so the first `Shift+Tab` from default
    /// Ask mode enters read-only Plan mode rather than escalating straight into Auto-edit.
    func next(hasWritableWorkspace: Bool) -> HarnessMode {
        switch self {
        case .ask:
            return .plan
        case .plan:
            return hasWritableWorkspace ? .autoEdit : .ask
        case .autoEdit:
            return .ask
        }
    }

    private static let readOnlyGitActions: Set<String> = [
        "status", "diff", "log", "show", "blame", "branch", "stash_list",
    ]

    private static let specialistWriteKeys: Set<String> = [
        "output", "output-dir", "out", "out-dir",
    ]

    /// True if `arguments` contains a non-empty case-insensitive output path key at top level
    /// or inside a nested `options` object.
    static func specialistWritePath(in arguments: ToolJSONValue) -> String? {
        guard case .object(let obj) = arguments else { return nil }
        for (k, v) in obj where specialistWriteKeys.contains(k.lowercased()) {
            if case .string(let s) = v {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        if case .object(let opts) = obj["options"] {
            for (k, v) in opts where specialistWriteKeys.contains(k.lowercased()) {
                if case .string(let s) = v {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { return clean }
                }
            }
        }
        return nil
    }

    /// Fail-closed check used by `ToolExecutor` in Plan mode so no file write, mutating Git op,
    /// command execution, or specialist output write can ever occur while planning.
    static func blockedReasonInPlanMode(for call: ParsedToolCall) -> String? {
        if WorkspaceScope.isMutatingWorkspaceTool(call.name) {
            return "Blocked in Plan mode: file edits are paused while planning. Present your plan clearly and ask the user to switch to Ask or Auto-edit mode (Shift+Tab or /mode ask) to apply changes."
        }
        switch call.name {
        case WorkspaceRunner.toolName:
            return "Blocked in Plan mode: running commands is paused while planning. Include the verification command in your plan so the user can approve it once out of Plan mode."
        case WorkspaceGit.toolName:
            let act: String = {
                guard case .object(let obj) = call.arguments else { return "" }
                for key in ["action", "operation"] {
                    if case .string(let s) = obj[key] {
                        return s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    }
                }
                return ""
            }()
            if !readOnlyGitActions.contains(act) {
                return "Blocked in Plan mode: mutating or unknown Git actions are paused while planning. Read-only Git inspection (status, diff, log, show, blame, branch, stash_list) is still available."
            }
            return nil
        default:
            if specialistWritePath(in: call.arguments) != nil {
                return "Blocked in Plan mode: writing specialist output files is paused while planning."
            }
            return nil
        }
    }

    /// Short, small-model-friendly system instruction injected only when in Plan mode.
    static func promptBlock(for mode: HarnessMode, workspaceKind: WorkspaceProfile.Kind? = nil) -> String? {
        guard mode == .plan else { return nil }
        let targetNoun = workspaceKind == .writing ? "drafts or notes" : "files"
        return """
        Active mode: PLAN FIRST (read-only).
        Do not edit \(targetNoun), write files, or run commands yet. Inspect the relevant \(targetNoun) with read-only tools, then present a short, clear numbered plan covering:
        1. Which files or sections you will change and why.
        2. Any open questions, trade-offs, or verification steps.
        End by inviting the user to approve the plan (press Shift+Tab or run /mode ask to apply it).
        """
    }
}
