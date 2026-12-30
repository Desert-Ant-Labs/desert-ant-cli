import Foundation

struct ToolExecutionResult: Sendable, Equatable {
    let toolName: String
    let specialistID: String
    let summary: String
    let jsonPayload: String
    let elapsedMs: Double
    let isError: Bool
    let declined: Bool
    let editMetadata: ChatTranscript.WorkspaceEditMetadata?

    init(
        toolName: String,
        specialistID: String,
        summary: String,
        jsonPayload: String,
        elapsedMs: Double,
        isError: Bool,
        declined: Bool = false,
        editMetadata: ChatTranscript.WorkspaceEditMetadata? = nil
    ) {
        self.toolName = toolName
        self.specialistID = specialistID
        self.summary = summary
        self.jsonPayload = jsonPayload
        self.elapsedMs = elapsedMs
        self.isError = isError
        self.declined = declined
        self.editMetadata = editMetadata
    }
}

enum SpecialistToolRegistry {
    static let toolPrefix = "desertant_"

    static func toolName(for specialistID: String) -> String {
        "\(toolPrefix)\(specialistID.lowercased())"
    }

    static func resolveSpecialistID(from toolName: String) -> String? {
        let lower = toolName.lowercased()
        let stripped = lower.hasPrefix(toolPrefix)
            ? String(lower.dropFirst(toolPrefix.count))
            : lower
        return Runners.runner(for: stripped)?.id
    }

    static func definitions(only ids: [String]? = nil) -> [ServeToolDefinition] {
        let allowed = ids.map { Set($0.map { $0.lowercased() }) }
        let sortedRunners = Runners.all.values.sorted { $0.id < $1.id }
        return sortedRunners.compactMap { runner in
            if let allowed, !allowed.contains(runner.id) { return nil }
            let meta = Manifest.shared.model(runner.id)
            let desc = meta?.summary ?? "Run Desert Ant \(runner.id) on device."
            let inputKey = runner.inputKind == .text ? "text" : "path"
            let inputDesc = runner.inputKind == .text
                ? "Input text to process."
                : "Absolute or relative path to a local \(runner.inputKind.noun) file."

            var props: [String: ToolJSONValue] = [
                inputKey: .object([
                    "type": .string("string"),
                    "description": .string(inputDesc),
                ]),
            ]
            for opt in runner.options.prefix(4) {
                props[opt.name] = .object([
                    "type": .string("string"),
                    "description": .string(opt.help),
                ])
            }
            let schema: ToolJSONValue = .object([
                "type": .string("object"),
                "properties": .object(props),
                "required": .array([.string(inputKey)]),
            ])
            return ServeToolDefinition(
                name: toolName(for: runner.id),
                description: "\(desc) Runs 100% locally on device.",
                parameters: schema
            )
        }
    }

    static func execute(
        call: ParsedToolCall,
        maxPayloadChars: Int = 16_000,
        quiet: Bool = true,
        allowDownload: Bool = true
    ) async -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        guard let id = resolveSpecialistID(from: call.name),
              let runner = Runners.runner(for: id) else {
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: call.name,
                summary: "unknown tool",
                jsonPayload: #"{"error":"Unknown specialist tool: \#(call.name)"}"#,
                elapsedMs: 0,
                isError: true
            )
        }

        guard let input = extractPrimaryInput(from: call.arguments, kind: runner.inputKind), !input.isEmpty else {
            let expected = runner.inputKind == .text ? "text" : "path"
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: id,
                summary: "missing \(expected)",
                jsonPayload: #"{"error":"Missing required argument '\#(expected)' for \#(id)."}"#,
                elapsedMs: 0,
                isError: true
            )
        }

        let resolvedInput = runner.inputKind == .text
            ? input
            : NSString(string: input).expandingTildeInPath

        var runArgs = RunArguments()
        if case .object(let obj) = call.arguments {
            for (k, v) in obj where readPathKeys.contains(k.lowercased()) {
                if case .string(let s) = v, s.trimmingCharacters(in: .whitespaces) == "-" {
                    // A tool call must never read the server's stdin (it hangs `da serve` and eats the MCP stream).
                    return ToolExecutionResult(
                        toolName: call.name,
                        specialistID: id,
                        summary: "stdin not allowed",
                        jsonPayload: #"{"error":"Reading '\#(k)' from stdin is not available to tools. Pass a file path."}"#,
                        elapsedMs: 0,
                        isError: true
                    )
                }
            }
            for (k, v) in obj where !["text", "path", "input", "file"].contains(k.lowercased()) {
                switch v {
                case .string(let s): runArgs.set(k, s)
                case .number(let n): runArgs.set(k, n.rounded() == n ? String(Int64(n)) : String(n))
                case .rawNumber(let s): runArgs.set(k, s)
                case .bool(let b): runArgs.set(k, b ? "true" : "false")
                default: break
                }
            }
        }

        do {
            try runner.validate(runArgs)
            if !runner.isDownloaded() {
                guard allowDownload else {
                    throw RunError("Model '\(runner.id)' is not downloaded yet and auto-download is disabled (--no-download). Run `\(Invocation.name) pull \(runner.id)` first.")
                }
                try await DownloadLock.withLock(key: "specialist-\(runner.id)") {
                    if !runner.isDownloaded() {
                        try DiskSpaceCheck.validateSpecialistDownload(
                            modelName: runner.id,
                            approximateBytes: runner.approximateDownloadBytes,
                            availableBytes: CacheLocation.freeDiskBytes,
                            cachePath: CacheLocation.root
                        )
                        try await runner.download { _ in }
                    }
                }
            }
            var opts = GlobalOptions()
            opts.json = true
            opts.quiet = quiet
            opts.noColor = true
            let capture = Batch()
            let capturedOut = Output(options: opts, batch: capture)
            if runner.inputKind != .text {
                let expanded = try Inputs.expand([resolvedInput], kind: runner.inputKind, recursive: false)
                if let set = runner as? any SetRunner, set.wantsSet(runArgs) || expanded.isBatch {
                    try await set.runSet(expanded.files, batch: expanded.isBatch, arguments: runArgs, out: capturedOut)
                } else if expanded.isBatch {
                    for file in expanded.files {
                        try await runner.run(file, arguments: runArgs, out: capturedOut)
                    }
                } else if let single = expanded.files.first {
                    try await runner.run(single, arguments: runArgs, out: capturedOut)
                } else {
                    try await runner.run(resolvedInput, arguments: runArgs, out: capturedOut)
                }
            } else {
                try await runner.run(resolvedInput, arguments: runArgs, out: capturedOut)
            }

            let elapsedMs = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
            let payload = encodeCaptured(capture.all, maxChars: maxPayloadChars)
            let summary = summarize(specialistID: id, json: payload)
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: id,
                summary: summary,
                jsonPayload: payload,
                elapsedMs: elapsedMs,
                isError: false
            )
        } catch {
            let elapsedMs = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
            let rawMsg = "\(error)"
            let msg = rawMsg
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "\n", with: " ")
            let summary = conciseErrorSummary(from: rawMsg)
            let payload = #"{"error":"\#(msg)","retryable":false,"instruction":"This specialist tool failed and cannot succeed by retrying right now. Do not call it again; proceed with other steps or inform the user."}"#
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: id,
                summary: summary,
                jsonPayload: payload,
                elapsedMs: elapsedMs,
                isError: true
            )
        }
    }

    private static func conciseErrorSummary(from raw: String) -> String {
        let single = raw.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if single.contains("is not in the repo at that revision") {
            if let revRange = single.range(of: "/tree/") {
                let tail = single[revRange.upperBound...]
                let rev = tail.split(whereSeparator: { $0 == "?" || $0 == " " }).first.map(String.init) ?? "revision"
                return "weights for \(rev) not published yet"
            }
            return "model weights not published at this revision"
        }
        if single.count <= 72 {
            return single.isEmpty ? "error" : single
        }
        return String(single.prefix(69)) + "..."
    }

    static let readPathKeys: Set<String> = ["similar-to", "find", "transcript", "caption-font"]
    static let writePathKeys: Set<String> = ["output", "output-dir", "out", "out-dir"]

    /// Resolves every path a call names against the uploads folder, explicitly attached read-only
    /// files, and the granted working folder, and returns the call with those paths made absolute,
    /// so the runner opens the file that was checked. Throws when a path falls outside them.
    static func scoped(
        call: ParsedToolCall,
        workspace: WorkspaceScope?,
        uploadsDir: URL,
        allowedFiles: Set<String> = []
    ) throws -> ParsedToolCall {
        guard let id = resolveSpecialistID(from: call.name), let runner = Runners.runner(for: id) else {
            return call
        }
        var obj: [String: ToolJSONValue]
        switch call.arguments {
        case .object(let o): obj = o
        case .string(let s): obj = [runner.inputKind == .text ? "text" : "path": .string(s)]
        default: obj = [:]
        }
        if runner.inputKind != .text,
           let key = primaryInputKey(in: obj, kind: runner.inputKind),
           case .string(let input) = obj[key] {
            guard let url = WorkspaceScope.resolveMediaPath(input, workspace: workspace, uploadsDir: uploadsDir, allowedFiles: allowedFiles) else {
                throw RunError("Path '\(input)' is outside the uploads folder and the granted working folder.")
            }
            obj.removeValue(forKey: key)
            obj["path"] = .string(url.path)
        } else if runner.inputKind == .text,
                  let ws = workspace,
                  let key = primaryInputKey(in: obj, kind: .text),
                  case .string(let rawInput) = obj[key] {
            // If a small model passes an existing workspace text file path into a text specialist
            // (for example `redact` with `"tickets/ticket_de.txt"`), read its UTF-8 contents directly
            // instead of running PII/language detection on the filename string.
            let candidate = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !candidate.isEmpty && !candidate.contains("\n") && candidate.count <= 260,
               let url = try? ws.resolve(candidate) {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir),
                   !isDir.boolValue,
                   let data = try? Data(contentsOf: url),
                   data.count <= 256 * 1024,
                   let content = String(data: data, encoding: .utf8) {
                    obj.removeValue(forKey: key)
                    obj["text"] = .string(content)
                }
            }
        }
        for (key, value) in obj {
            guard case .string(let raw) = value else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let lower = key.lowercased()
            if readPathKeys.contains(lower) {
                guard trimmed != "-" else { continue }
                let looksLikePath = lower != "caption-font"
                    || raw.contains("/") || raw.contains("\\")
                    || [".ttf", ".otf", ".ttc"].contains(where: { raw.lowercased().hasSuffix($0) })
                guard looksLikePath else { continue }
                guard let url = WorkspaceScope.resolveMediaPath(raw, workspace: workspace, uploadsDir: uploadsDir, allowedFiles: allowedFiles) else {
                    throw RunError("Path '\(raw)' is outside the uploads folder and the granted working folder.")
                }
                obj[key] = .string(url.path)
            } else if writePathKeys.contains(lower) {
                guard trimmed != "-" else {
                    throw RunError("Writing '\(key)' to '-' is not allowed in tool calls.")
                }
                guard let ws = workspace, ws.writable else {
                    throw RunError("Output path '\(raw)' is outside the writable working folder.")
                }
                let url: URL
                if lower == "output-dir", let dir = try? ws.resolve(raw), dir.path == ws.rootURL.path {
                    url = dir
                } else {
                    do {
                        url = try ws.resolveForWrite(raw)
                    } catch {
                        throw RunError("Output path '\(raw)' is outside the writable working folder.")
                    }
                }
                obj[key] = .string(url.path)
            }
        }
        return ParsedToolCall(id: call.id, name: call.name, arguments: .object(obj))
    }

    /// Why `scoped` would refuse a call, or nil when every path stays inside scope.
    static func scopeViolation(
        call: ParsedToolCall,
        workspace: WorkspaceScope?,
        uploadsDir: URL,
        allowedFiles: Set<String> = []
    ) -> String? {
        do {
            _ = try scoped(call: call, workspace: workspace, uploadsDir: uploadsDir, allowedFiles: allowedFiles)
            return nil
        } catch {
            return "\(error)"
        }
    }

    /// Runs a specialist call with its paths confined to the uploads folder, `allowedFiles`, and `workspace`.
    static func executeScoped(
        call: ParsedToolCall,
        workspace: WorkspaceScope?,
        uploadsDir: URL,
        allowedFiles: Set<String> = [],
        maxPayloadChars: Int = 16_000,
        quiet: Bool = true,
        allowDownload: Bool = true
    ) async -> ToolExecutionResult {
        do {
            let confined = try scoped(call: call, workspace: workspace, uploadsDir: uploadsDir, allowedFiles: allowedFiles)
            return await execute(call: confined, maxPayloadChars: maxPayloadChars, quiet: quiet, allowDownload: allowDownload)
        } catch {
            let msg = "\(error)"
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "'")
                .replacingOccurrences(of: "\n", with: " ")
            return ToolExecutionResult(
                toolName: call.name,
                specialistID: resolveSpecialistID(from: call.name) ?? call.name,
                summary: "path outside scope",
                jsonPayload: #"{"error":"\#(msg)","retryable":false}"#,
                elapsedMs: 0,
                isError: true
            )
        }
    }

    private static func primaryInputKey(in obj: [String: ToolJSONValue], kind: RunInputKind) -> String? {
        let keys = kind == .text ? ["text", "input", "content", "path"] : ["path", "file", "input", "text"]
        for key in keys {
            if case .string(let s) = obj[key], !s.isEmpty { return key }
        }
        for (key, value) in obj {
            if case .string(let s) = value, !s.isEmpty { return key }
        }
        return nil
    }

    static func extractPrimaryInput(from args: ToolJSONValue, kind: RunInputKind) -> String? {
        switch args {
        case .string(let s):
            return s
        case .object(let obj):
            guard let key = primaryInputKey(in: obj, kind: kind), case .string(let s) = obj[key] else { return nil }
            return s
        default:
            return nil
        }
    }

    static func encodeCaptured(_ items: [AnyEncodable], maxChars: Int) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let rawData: Data?
        if items.count == 1 {
            rawData = try? enc.encode(items[0])
        } else {
            rawData = try? enc.encode(items)
        }
        guard let data = rawData, let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        if str.count <= maxChars { return str }

        // Keep top-level scalar fields (like transcript `text` and `durationSec`) if giant word arrays blow the budget.
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            var slim = obj
            for heavyKey in ["words", "captions", "sentences", "beats", "bars", "hits"] {
                if let arr = slim[heavyKey] as? [Any], arr.count > 40 {
                    slim[heavyKey] = Array(arr.prefix(20))
                    slim["\(heavyKey)_truncated_total"] = arr.count
                }
            }
            // Groove's energy curves: the mean, the peak, and each section's energy stay.
            if var energy = slim["energy"] as? [String: Any] {
                let curves = ["overall", "low", "mid", "high"].filter { ((energy[$0] as? [Any])?.count ?? 0) > 40 }
                if !curves.isEmpty {
                    for curve in curves { energy.removeValue(forKey: curve) }
                    slim["energy"] = energy
                    slim["energy_curves_omitted"] = curves
                }
            }
            if let slimData = try? JSONSerialization.data(withJSONObject: slim, options: [.sortedKeys, .withoutEscapingSlashes]),
               let slimStr = String(data: slimData, encoding: .utf8),
               slimStr.count <= maxChars {
                return slimStr
            }
        }
        return String(str.prefix(maxChars)) + "…"
    }

    static func summarize(specialistID: String, json: String) -> String {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return "ok"
        }
        switch specialistID {
        case "voz":
            let words = (obj["text"] as? String)?.split(whereSeparator: \.isWhitespace).count ?? 0
            if let dur = obj["durationSec"] as? Double {
                return String(format: "%d words · %.1fs audio", words, dur)
            }
            return "\(words) words"
        case "groove":
            if let tempo = obj["tempo"] as? Double, let meter = obj["timeSignature"] as? String {
                let sections = (obj["sections"] as? [Any])?.count ?? 0
                return "\(Int(tempo.rounded())) BPM · \(meter) · \(sections) \(sections == 1 ? "section" : "sections")"
            }
        case "redact":
            let count = (obj["items"] as? [Any])?.count ?? 0
            return count == 0 ? "no PII found" : "\(count) \(count == 1 ? "span" : "spans") hidden"
        case "tongue":
            if let lang = obj["language"] as? String ?? obj["name"] as? String {
                return lang
            }
        case "emo":
            if let top = obj["label"] as? String ?? obj["emotion"] as? String {
                return top
            }
        case "toxic", "moderator":
            if let flagged = obj["flagged"] as? Bool {
                return flagged ? "flagged" : "clean"
            }
        default:
            break
        }
        return "done"
    }
}
