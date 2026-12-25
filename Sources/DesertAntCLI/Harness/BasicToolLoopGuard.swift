import Foundation

/// Stops repeated tool calls in builds without Ant Stride, when the model runs in this process, and in `da run`.
final class BasicToolLoopGuard: @unchecked Sendable {
    static let defaultLargeMaxReadBytes = 50 * 1024
    static let hardRepeatLimit = 8
    static let nothingNewLimit = 60

    private static let mutatingGitActions: Set<String> = [
        "stage", "add", "unstage", "commit", "checkout", "switch", "discard", "stash",
    ]

    enum ModelTier: String, Equatable, Sendable {
        case small
        case medium
        case large

        var defaultMaxReadBytes: Int {
            switch self {
            case .small: return 14 * 1024
            case .medium: return 32 * 1024
            case .large: return BasicToolLoopGuard.defaultLargeMaxReadBytes
            }
        }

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
        let normalizedSignature: String
        let toolName: String
        let targetKey: String
        let isError: Bool
        let outcome: String
    }

    private let lock = NSLock()
    private var history: [CallRecord] = []
    private var epoch = 0
    private var hardLoopMessage: String? = nil

    init() {}

    static func inferTier(modelID: String, contextWindow: Int) -> ModelTier {
        if contextWindow <= 16_384 {
            return .small
        }
        let lower = modelID.lowercased()
        let tokens = lower.split { !($0.isLetter || $0.isNumber || $0 == ".") }.map(String.init)
        var largestParamBillions: Double? = nil
        for tok in tokens {
            if tok.hasPrefix("a") { continue }
            var body = tok
            if body.hasPrefix("e") && body.count >= 3 && body.hasSuffix("b") {
                body = String(body.dropFirst())
            }
            guard body.hasSuffix("b"), body.count >= 2 else { continue }
            if let val = Double(String(body.dropLast())), val > 0 {
                largestParamBillions = max(largestParamBillions ?? 0, val)
            }
        }
        if let b = largestParamBillions {
            if b <= 9.5 { return .small }
            if b <= 40.0 { return .medium }
            return .large
        }
        return .medium
    }

    static func effectiveReadBytes(modelID: String, contextWindow: Int, contextUsed: Int) -> Int {
        let tier = inferTier(modelID: modelID, contextWindow: contextWindow)
        let remainingTokens = max(1024, contextWindow - contextUsed)
        let contextBudgetBytes = Int(Double(remainingTokens) * 0.20 * 3.5)
        return max(2_048, min(tier.defaultMaxReadBytes, contextBudgetBytes))
    }

    static func isFileReadTool(_ name: String) -> Bool {
        switch name {
        case "workspace_read_file", "workspace_list_files", "workspace_search_files", "workspace_file_outline", "context_expand":
            return true
        default:
            return false
        }
    }

    static func mayModifyDisk(_ call: ParsedToolCall) -> Bool {
        call.name == "workspace_run" || isStateMutatingCall(call)
    }

    var hardLoopReason: String? {
        lock.withLock { hardLoopMessage }
    }

    func forgetSeenReads() {
        lock.withLock {
            history.removeAll { $0.epoch == epoch && (Self.isFileReadTool($0.toolName) || !$0.isError) }
        }
    }

    func recordAndEvaluate(
        call: ParsedToolCall,
        result: ToolExecutionResult,
        workspaceChanged: Bool? = nil
    ) -> String? {
        lock.withLock {
            let didChangeDisk: Bool = {
                if let workspaceChanged { return workspaceChanged }
                return !result.isError && Self.isStateMutatingCall(call)
            }()
            if didChangeDisk {
                epoch += 1
                hardLoopMessage = nil
                return nil
            }
            let sig = Self.signature(for: call)
            let normSig = Self.normalizedSignature(sig)
            let target = Self.targetKey(for: call)
            let out = Self.outcome(of: result.jsonPayload)
            let rec = CallRecord(
                epoch: epoch,
                signature: sig,
                normalizedSignature: normSig,
                toolName: call.name,
                targetKey: target,
                isError: result.isError,
                outcome: out
            )
            history.append(rec)

            let epochRecords = history.filter { $0.epoch == epoch }
            let exactRepeats = epochRecords.filter { $0.signature == sig && $0.outcome == rec.outcome }.count
            if exactRepeats >= Self.hardRepeatLimit {
                hardLoopMessage = "Stopped repeating identical \(call.name) call (\(exactRepeats) times with the same result)."
            }
            if exactRepeats >= 2 {
                if result.isError {
                    return "Loop notice: You already tried this exact \(call.name) call and it failed. Change your approach (read the file outline or line range first, or try a different query/tool) instead of repeating it."
                }
                return "Loop notice: You already ran this exact \(call.name) call and got the same result. Use the result above and move to the next step."
            }

            let normSameOutcome = epochRecords.filter { $0.normalizedSignature == normSig && $0.outcome == rec.outcome }
            let distinctSigs = Set(normSameOutcome.map(\.signature)).count
            if distinctSigs >= 5 {
                if distinctSigs >= 10 {
                    hardLoopMessage = "Stopped counter-increment loop on \(call.name) (\(distinctSigs) numbered variants with identical output)."
                }
                return "Loop notice: You ran \(distinctSigs) numbered variants of the same \(call.name) call and got the exact same output every time. Stop iterating and change your approach."
            }

            let nothingNew = epochRecords.count - Set(epochRecords.map(\.outcome)).count
            if nothingNew >= Self.nothingNewLimit {
                hardLoopMessage = "Stopped after \(nothingNew) tool calls that showed nothing new."
                return "Loop notice: \(nothingNew) tool calls showed nothing new. Make your edit or give your final answer now."
            }

            if result.isError {
                let sameTargetFails = epochRecords.filter {
                    $0.isError && $0.toolName == call.name && $0.targetKey == target
                        && (call.name != "workspace_run" || $0.outcome == rec.outcome)
                }.count
                if sameTargetFails >= 2 {
                    switch call.name {
                    case "workspace_edit_file":
                        return "Recovery tip: \(sameTargetFails) edits to '\(target)' failed. Call workspace_read_file on the relevant lines and copy exact old_text before trying again."
                    case "workspace_search_files":
                        return "Recovery tip: Multiple searches failed. Call workspace_list_files to inspect available file paths and try a simpler keyword."
                    case "workspace_run":
                        return "Recovery tip: \(call.name) failed \(sameTargetFails) times without a file edit in between. Inspect the error output and edit the code before re-running."
                    default:
                        return "Recovery tip: \(call.name) failed \(sameTargetFails) times on '\(target)'. Re-check arguments or inspect the workspace state before retrying."
                    }
                }
            }
            return nil
        }
    }

    static func attachLoopNotice(_ hint: String?, to payload: String) -> String {
        guard let hint, !hint.isEmpty else { return payload }
        if let data = payload.data(using: .utf8),
           var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            obj["loopNotice"] = hint
            if let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
               let json = String(data: encoded, encoding: .utf8) {
                return json
            }
        }
        return payload + "\n[notice: \(hint)]"
    }

    private static func isStateMutatingCall(_ call: ParsedToolCall) -> Bool {
        switch call.name {
        case "workspace_edit_file", "workspace_write_file", "workspace_delete_file":
            return true
        case "workspace_git":
            if case .object(let map) = call.arguments,
               case .string(let action)? = map["action"] {
                return mutatingGitActions.contains(action.lowercased())
            }
            return false
        default:
            return false
        }
    }

    private static func signature(for call: ParsedToolCall) -> String {
        let canonicalArgs = call.argumentsJSONString
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
        return "\(call.name)|\(canonicalArgs)"
    }

    private static func normalizedSignature(_ sig: String) -> String {
        var out = ""
        out.reserveCapacity(sig.count)
        var inDigits = false
        for ch in sig {
            if ch.isNumber {
                if !inDigits { out.append("#"); inDigits = true }
            } else {
                inDigits = false
                out.append(ch)
            }
        }
        return out
    }

    private static func targetKey(for call: ParsedToolCall) -> String {
        guard case .object(let map) = call.arguments else { return call.name }
        for key in ["path", "query", "url", "command", "action"] {
            if case .string(let val)? = map[key] {
                let t = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return String(t.prefix(120)) }
            }
        }
        return call.name
    }

    private static func outcome(of payload: String) -> String {
        guard let data = payload.data(using: .utf8),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return payload
        }
        for key in ["elapsedMs", "elapsed_ms", "durationMs", "duration_ms", "timestamp", "timeMs"] {
            obj.removeValue(forKey: key)
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let stable = String(data: encoded, encoding: .utf8) else {
            return payload
        }
        return stable
    }
}
