import Foundation

/// Progressive disclosure for Desert Ant's 18 local specialist models (`ear`, `clear`, `redact`,
/// `eye`, `gist`, `voz`, etc.).
///
/// Injecting 18 separate specialist JSON schemas into every chat burns thousands of prefill tokens
/// and degrades tool-selection accuracy on smaller local models (3B to 9B). Instead, default
/// interactive sessions expose ONE compact `run_specialist` tool covering every installed specialist,
/// while preserving full backward compatibility for direct `desertant_<id>` tool calls.
enum SpecialistDispatcher {
    static let toolName = "run_specialist"

    /// One compact tool definition covering all local Desert Ant specialist models.
    static func definition() -> ServeToolDefinition {
        let sorted = Runners.all.values.sorted { $0.id < $1.id }
        let catalog = sorted.map { runner -> String in
            let kind = runner.inputKind.noun
            let summary = Manifest.shared.model(runner.id)?.summary ?? runner.id
            let shortSummary = summary.split(separator: ".").first.map(String.init) ?? summary
            return "\(runner.id) (\(kind)): \(shortSummary)"
        }.joined(separator: "; ")

        let schema: ToolJSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "specialist": .object([
                    "type": .string("string"),
                    "description": .string("Specialist model id (for example ear, redact, gist, clear, eye, clips, uhm, voz, who, emo, face, groove, moderator, title, tongue, toxic)."),
                    "enum": .array(sorted.map { .string($0.id) }),
                ]),
                "input": .object([
                    "type": .string("string"),
                    "description": .string("Local file path (for audio, video, or image specialists) or input text (for text specialists such as redact, gist, toxic, tongue, moderator, title)."),
                ]),
                "options": .object([
                    "type": .string("object"),
                    "description": .string("Optional specialist-specific key/value flags."),
                ]),
            ]),
            "required": .array([.string("specialist"), .string("input")]),
        ])

        return ServeToolDefinition(
            name: toolName,
            description: "Run one of Desert Ant's local on-device specialist models. Available: \(catalog).",
            parameters: schema
        )
    }

    enum UnwrapResult: Sendable {
        case call(ParsedToolCall)
        case failure(ToolExecutionResult)
    }

    /// Rewrites a `run_specialist` call into the equivalent `desertant_<id>` call so all existing
    /// path-scoping, download-locking, and execution rules apply with zero duplication.
    static func unwrap(_ call: ParsedToolCall) -> UnwrapResult {
        guard case .object(let obj) = call.arguments else {
            return .failure(errorResult(call, "Arguments for \(toolName) must be a JSON object with 'specialist' and 'input'."))
        }
        let rawID: String? = {
            for key in ["specialist", "model", "id", "tool"] {
                if case .string(let s) = obj[key] {
                    let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !clean.isEmpty { return clean }
                }
            }
            return nil
        }()
        guard let rawID, let specialistID = SpecialistToolRegistry.resolveSpecialistID(from: rawID),
              let runner = Runners.runner(for: specialistID) else {
            let valid = Runners.all.keys.sorted().joined(separator: ", ")
            return .failure(errorResult(call, "Unknown specialist '\(rawID ?? "")'. Choose one of: \(valid)."))
        }

        let inputKey = runner.inputKind == .text ? "text" : "path"
        var forwarded: [String: ToolJSONValue] = [:]

        // Copy nested `options` object if supplied.
        if case .object(let opts) = obj["options"] {
            for (k, v) in opts { forwarded[k] = v }
        }
        // Also forward any top-level extra keys for forgiving small-model calls.
        let metaKeys: Set<String> = ["specialist", "model", "id", "tool", "options", "input", "path", "text", "file"]
        for (k, v) in obj where !metaKeys.contains(k.lowercased()) {
            forwarded[k] = v
        }

        let primaryValue: ToolJSONValue? = obj["input"] ?? obj[inputKey] ?? obj["path"] ?? obj["text"] ?? obj["file"]
        if let primaryValue {
            forwarded[inputKey] = primaryValue
        }

        return .call(ParsedToolCall(
            id: call.id,
            name: SpecialistToolRegistry.toolName(for: specialistID),
            arguments: .object(forwarded)
        ))
    }

    private static func errorResult(_ call: ParsedToolCall, _ message: String) -> ToolExecutionResult {
        struct ErrPayload: Encodable { let error: String }
        let json = (try? JSONEncoder().encode(ErrPayload(error: message)))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"error":"Invalid run_specialist arguments"}"#
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: toolName,
            summary: message,
            jsonPayload: json,
            elapsedMs: 0,
            isError: true
        )
    }
}
