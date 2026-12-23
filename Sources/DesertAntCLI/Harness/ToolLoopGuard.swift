import Foundation

/// Protects local models (especially 3B to 9B models) from two classic harness failure modes:
/// 1. Repeating the exact same failing search or edit in a tight loop.
/// 2. Drowning a smaller context window in oversized tool outputs.
///
/// Key invariants:
/// - File and Git mutations (`workspace_edit_file`, `workspace_write_file`, mutating
///   `workspace_git`) bump the guard's epoch on success so post-edit re-tests (`swift test`)
///   and re-reads (`workspace_read_file`) are never flagged as loops.
/// - Loop notices are injected cleanly inside the JSON payload (`"loopNotice": "..."`) so
///   tool responses always remain valid JSON for `ChatCompaction.microCompact`.
final class ToolLoopGuard: @unchecked Sendable {
    enum ModelTier: String, Equatable, Sendable {
        case small   // <= 9B or <= 32K active context
        case medium  // 10B-40B or 32K-128K context
        case large   // > 40B and > 128K context

        /// Per-call byte ceiling for `workspace_read_file` when remaining context allows it.
        var defaultMaxReadBytes: Int {
            switch self {
            case .small: return 14 * 1024
            case .medium: return 32 * 1024
            case .large: return WorkspaceScope.maxReadBytes
            }
        }

        /// Per-call byte ceiling passed to `ChatCompaction.trimToolPayload`.
        var maxToolResultBytes: Int {
            switch self {
            case .small: return 10_000
            case .medium: return 24_000
            case .large: return 48_000
            }
        }
    }

    private struct CallRecord {
        let epoch: Int
        let signature: String
        let toolName: String
        let targetKey: String
        let isError: Bool
    }

    private let lock = NSLock()
    private var history: [CallRecord] = []
    private var epoch = 0
    private var hardLoopMessage: String? = nil

    /// Conservative circuit breaker for unlimited tool loops: only trips when the exact same
    /// tool call (same name + same normalized arguments) repeats 8 times within one workspace
    /// mutation epoch (zero successful edits in between).
    static let hardRepeatLimit = 8

    /// Infers a practical model tier by parsing numeric `<N>b` parameter tags (including decimals
    /// like `2.5b`, ignoring MoE active-param tags like `a3b`) and checking active context window.
    static func inferTier(modelID: String, contextWindow: Int) -> ModelTier {
        if contextWindow <= 32_768 {
            return .small
        }
        let lower = modelID.lowercased()
        let tokens = lower.split { !($0.isLetter || $0.isNumber || $0 == ".") }.map(String.init)

        var largestParamBillions: Double? = nil
        for tok in tokens {
            // Skip MoE active-parameter suffixes such as `a3b` or `a2b`.
            if tok.hasPrefix("a") { continue }
            var body = tok
            if body.hasPrefix("e") && body.count >= 3 && body.hasSuffix("b") {
                body = String(body.dropFirst())
            }
            guard body.hasSuffix("b"), body.count >= 2 else { continue }
            let numStr = String(body.dropLast())
            if let val = Double(numStr), val > 0 {
                largestParamBillions = max(largestParamBillions ?? 0, val)
            }
        }

        if let b = largestParamBillions {
            if b <= 9.5 { return .small }
            if b <= 40.0 { return .medium }
            return .large
        }
        let smallWords: Set<String> = ["mini", "nano", "small", "tiny"]
        if tokens.contains(where: { smallWords.contains($0) }) {
            return .small
        }
        return contextWindow >= 131_072 ? .medium : .small
    }

    /// Computes a safe byte cap for `workspace_read_file` combining the active model tier
    /// and the remaining free context window.
    static func effectiveReadBytes(
        modelID: String,
        contextWindow: Int,
        contextUsed: Int
    ) -> Int {
        let tier = inferTier(modelID: modelID, contextWindow: contextWindow)
        let remainingTokens = max(1024, contextWindow - contextUsed)
        let contextBudgetBytes = Int(Double(remainingTokens) * 0.20 * 3.5)
        return max(2_048, min(tier.defaultMaxReadBytes, contextBudgetBytes))
    }

    func reset() {
        lock.withLock {
            history.removeAll(keepingCapacity: true)
            epoch = 0
            hardLoopMessage = nil
        }
    }

    /// Non-nil once the model has ignored repeated loop notices and invoked the exact same
    /// tool + arguments `hardRepeatLimit` times with no workspace edits in between.
    var hardLoopReason: String? {
        lock.withLock { hardLoopMessage }
    }

    /// Records a completed tool call and returns an optional crisp recovery hint when a loop
    /// or repeated failure is detected within the current workspace state epoch.
    func recordAndEvaluate(call: ParsedToolCall, result: ToolExecutionResult) -> String? {
        lock.withLock {
            // A successful workspace mutation changes disk state, so bump the epoch:
            // re-running `swift test`, `git diff`, or reading the edited file afterward is NOT a loop.
            if !result.isError && Self.isStateMutatingCall(call) {
                epoch += 1
                hardLoopMessage = nil
                return nil
            }

            let sig = Self.signature(for: call)
            let target = Self.targetKey(for: call)
            let rec = CallRecord(epoch: epoch, signature: sig, toolName: call.name, targetKey: target, isError: result.isError)
            history.append(rec)

            let epochRecords = history.filter { $0.epoch == epoch }
            let exactRepeats = epochRecords.filter { $0.signature == sig }.count
            if exactRepeats >= Self.hardRepeatLimit {
                hardLoopMessage = "Stopped repeating identical \(call.name) call (\(exactRepeats) times with no file edits in between)."
            }
            if exactRepeats >= 2 {
                if result.isError {
                    return "Loop notice: You already tried this exact \(call.name) call and it failed. Change your approach (read the file outline or line range first, or try a different query/tool) instead of repeating it."
                }
                return "Loop notice: You already ran this exact \(call.name) call with no file changes in between. Use the result above and move to the next step."
            }

            if result.isError {
                let sameTargetFails = epochRecords.filter { $0.isError && $0.toolName == call.name && $0.targetKey == target }.count
                if sameTargetFails >= 2 {
                    switch call.name {
                    case "workspace_edit_file":
                        return "Recovery tip: \(sameTargetFails) edits to '\(target)' failed. Call workspace_read_file on the relevant lines (or use heading or start_line/end_line) before trying again."
                    case "workspace_search_files":
                        return "Recovery tip: Multiple searches failed. Call workspace_list_files to inspect available file paths and try a simpler keyword."
                    case WorkspaceRunner.toolName:
                        return "Recovery tip: \(call.name) failed \(sameTargetFails) times without a file edit in between. Inspect the error output and edit the code before re-running."
                    default:
                        return "Recovery tip: \(call.name) failed \(sameTargetFails) times on '\(target)'. Re-check arguments or inspect the workspace state before retrying."
                    }
                }
            }

            return nil
        }
    }

    /// Injects `hint` into `payload` while preserving valid JSON so downstream parsers
    /// (such as `ChatCompaction.microCompact`) never misclassify failed tool results.
    static func attachLoopNotice(_ hint: String?, to payload: String) -> String {
        guard let hint, !hint.isEmpty else { return payload }
        if let data = payload.data(using: .utf8),
           var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            obj["loopNotice"] = hint
            if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
               let str = String(data: encoded, encoding: .utf8) {
                return str
            }
        }
        return payload
    }

    private static func isStateMutatingCall(_ call: ParsedToolCall) -> Bool {
        if call.name == "workspace_edit_file" || call.name == "workspace_write_file" {
            return true
        }
        if call.name == WorkspaceGit.toolName {
            return WorkspaceGit.isMutatingAction(in: call.arguments)
        }
        return false
    }

    private static func signature(for call: ParsedToolCall) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let argsStr = (try? encoder.encode(call.arguments)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return "\(call.name)::\(argsStr)"
    }

    private static func targetKey(for call: ParsedToolCall) -> String {
        guard case .object(let obj) = call.arguments else { return call.name }
        for key in ["path", "file", "query", "command", "url", "specialist"] {
            if case .string(let s) = obj[key], !s.isEmpty {
                return s
            }
        }
        return call.name
    }
}
