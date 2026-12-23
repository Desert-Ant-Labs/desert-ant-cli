import Foundation

/// Protects local models (especially 3B to 9B models) from two classic harness failure modes:
/// 1. Repeating the exact same failing search or edit in a tight loop.
/// 2. Drowning a smaller context window in oversized tool outputs.
///
/// Designed as a pure, stateful-per-turn helper that both `ChatREPL` and `LLMRun` can share.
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

        /// Per-call payload ceiling when injecting a tool result into conversation history.
        var maxToolResultChars: Int {
            switch self {
            case .small: return 10_000
            case .medium: return 22_000
            case .large: return 40_000
            }
        }
    }

    private struct CallRecord {
        let signature: String
        let toolName: String
        let targetKey: String
        let isError: Bool
    }

    private var history: [CallRecord] = []

    /// Infers a practical model tier from the model id and active context window.
    /// Splits on `-`, `_`, `/`, `:` so MoE active-param tags like `a3b` or `35b` never false-match `3b`.
    static func inferTier(modelID: String, contextWindow: Int) -> ModelTier {
        let lower = modelID.lowercased()
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let smallTokens: Set<String> = ["1b", "2b", "e2b", "3b", "4b", "e4b", "7b", "8b", "9b", "mini", "nano", "small"]
        if contextWindow <= 32_768 || !tokens.isDisjoint(with: smallTokens) {
            return .small
        }
        if contextWindow >= 131_072 && !tokens.contains("26b") && !tokens.contains("27b") && !tokens.contains("35b") {
            return .large
        }
        return .medium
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
        // Reserve room for reply + system prompt; spend at most 20% of remaining tokens on one read (~3.5 chars/token).
        let contextBudgetBytes = Int(Double(remainingTokens) * 0.20 * 3.5)
        return max(2_048, min(tier.defaultMaxReadBytes, contextBudgetBytes))
    }

    func reset() {
        history.removeAll(keepingCapacity: true)
    }

    /// Records a completed tool call and returns an optional crisp recovery hint to append
    /// when a loop or repeated failure is detected.
    func recordAndEvaluate(call: ParsedToolCall, result: ToolExecutionResult) -> String? {
        let sig = Self.signature(for: call)
        let target = Self.targetKey(for: call)
        let rec = CallRecord(signature: sig, toolName: call.name, targetKey: target, isError: result.isError)
        history.append(rec)

        // 1. Exact duplicate call within the same turn.
        let exactRepeats = history.filter { $0.signature == sig }.count
        if exactRepeats >= 2 {
            if result.isError {
                return "Loop notice: You already tried this exact \(call.name) call and it failed. Change your approach (read the file outline or line range first, or try a different query/tool) instead of repeating it."
            }
            return "Loop notice: You already ran this exact \(call.name) call earlier in this turn and have its result above. Use the information you already have or move to the next step."
        }

        // 2. Repeated failures on the same tool + target file/path.
        if result.isError {
            let sameTargetFails = history.filter { $0.isError && $0.toolName == call.name && $0.targetKey == target }.count
            if sameTargetFails >= 2 {
                switch call.name {
                case "workspace_edit_file":
                    return "Recovery tip: \(sameTargetFails) edits to '\(target)' failed. Call workspace_read_file on the relevant lines (or use start_line/end_line or heading) before trying again."
                case "workspace_search_files":
                    return "Recovery tip: Multiple searches failed. Call workspace_list_files to inspect available file paths and try a simpler keyword."
                default:
                    return "Recovery tip: \(call.name) failed \(sameTargetFails) times on '\(target)'. Re-check arguments or inspect the workspace state before retrying."
                }
            }
        }

        return nil
    }

    /// Trims oversized tool payloads cleanly for smaller models without breaking JSON readability.
    static func clipPayload(_ payload: String, tier: ModelTier) -> String {
        let maxChars = tier.maxToolResultChars
        guard payload.count > maxChars else { return payload }
        let headCount = Int(Double(maxChars) * 0.75)
        let tailCount = max(256, maxChars - headCount - 96)
        let head = payload.prefix(headCount)
        let tail = payload.suffix(tailCount)
        let omitted = payload.count - headCount - tailCount
        return "\(head)\n...(\(omitted) chars omitted for context budget)...\n\(tail)"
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
