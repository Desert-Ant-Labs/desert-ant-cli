import Foundation

/// Progressive, modality-gated disclosure for Desert Ant's local on-device specialist models.
///
/// Injecting 18 separate specialist JSON schemas into every chat burns thousands of prefill tokens
/// and degrades tool-selection accuracy on smaller local models (2B to 9B). Instead:
/// - When workspace files or user intent match a modality (`audio`, `vision`, `textPII`, `textTriage`),
///   we surface 1 to 3 laser-focused typed tools with explicit top-level parameters (no opaque `options`
///   bag) plus file-native/batch execution (`redact_pii`, `classify_text`).
/// - On pure coding/text turns with no matching modality, the system prompt pays zero specialist tokens
///   and only the compact `run_specialist` fallback tool is exposed.
/// - Direct `desertant_<id>` and `run_specialist` calls remain accepted for full backward compatibility.
enum SpecialistDispatcher {
    static let toolName = "run_specialist"

    enum Modality: Hashable, Sendable {
        case audio
        case vision
        case textPII
        case textTriage
    }

    static let typedToolNames: Set<String> = [
        "transcribe_audio",
        "clean_audio",
        "detect_fillers",
        "match_faces",
        "analyze_photos",
        "check_image_safety",
        "redact_pii",
        "classify_text",
    ]

    static func isTypedSpecialistTool(_ name: String) -> Bool {
        typedToolNames.contains(name.lowercased())
    }

    static func isCompoundTool(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower == "redact_pii" || lower == "classify_text"
    }

    private static let audioExtensions: Set<String> = [
        "wav", "mp3", "m4a", "flac", "ogg", "aac", "opus", "mp4", "mov", "mkv", "webm",
    ]
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "webp", "heic", "heif", "tiff", "tif", "bmp", "gif",
    ]

    /// Detects active specialist modalities from workspace media files and user prompt intent.
    static func detectModalities(workspace: WorkspaceScope?, userText: String?) -> Set<Modality> {
        var found: Set<Modality> = []
        if let workspace, let listed = try? workspace.listFilesDetailed(limit: 120) {
            for entry in listed.entries {
                let ext = URL(fileURLWithPath: entry.path).pathExtension.lowercased()
                if audioExtensions.contains(ext) { found.insert(.audio) }
                if imageExtensions.contains(ext) { found.insert(.vision) }
                if found.contains(.audio) && found.contains(.vision) { break }
            }
        }
        if let userText, !userText.isEmpty {
            let low = userText.lowercased()
            let piiTerms = [
                "anonymiz", "redact", "pii", "iban", "personal data", "personal details",
                "personal info", "hide personal", "strip personal", "mask personal", "sensitive details",
            ]
            if piiTerms.contains(where: { low.contains($0) }) {
                found.insert(.textPII)
            }
            let triageTerms = [
                "iso language", "language code", "detect each", "hate speech", "toxicity",
                "toxic", "topic tag", "moderation", "triage", "news blurb", "factual title",
                "multilingual user comment", "multilingual comment",
            ]
            if triageTerms.contains(where: { low.contains($0) }) {
                found.insert(.textTriage)
            }
            let audioTerms = ["transcrib", "filler word", "denois", "voice memo", "speech", ".wav", ".mp3", ".m4a"]
            if audioTerms.contains(where: { low.contains($0) }) {
                found.insert(.audio)
            }
            let visionTerms = ["nsfw", "same person", "face", "photos/", "uploads/", "image", "photo"]
            if visionTerms.contains(where: { low.contains($0) }) {
                found.insert(.vision)
            }
        }
        return found
    }

    /// Typed, modality-scoped tool definitions with explicit top-level parameters (zero opaque `options` bags).
    static func typedDefinitions(for modalities: Set<Modality>) -> [ServeToolDefinition] {
        var defs: [ServeToolDefinition] = []
        if modalities.contains(.audio) {
            defs.append(ServeToolDefinition(
                name: "transcribe_audio",
                description: "Transcribe a local audio or video file on device with timestamps (Voz).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to the audio or video file.")]),
                        "timestamps": .object(["type": .string("boolean"), "description": .string("Include word/segment timestamps (default true).")]),
                    ]),
                    "required": .array([.string("path")]),
                ])
            ))
            defs.append(ServeToolDefinition(
                name: "clean_audio",
                description: "Denoise and enhance speech in a local audio file and save the cleaned WAV to output_path (Clear).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to the input audio file.")]),
                        "output_path": .object(["type": .string("string"), "description": .string("Relative path where the cleaned output audio file should be saved (for example voice_memo_clean.wav).")]),
                    ]),
                    "required": .array([.string("path"), .string("output_path")]),
                ])
            ))
            defs.append(ServeToolDefinition(
                name: "detect_fillers",
                description: "Detect spoken filler words ('uh', 'um', 'hmm') with start and end timestamps in a local audio file (Uhm).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to the audio file.")]),
                    ]),
                    "required": .array([.string("path")]),
                ])
            ))
        }
        if modalities.contains(.vision) {
            defs.append(ServeToolDefinition(
                name: "match_faces",
                description: "Detect faces or find which photos in a folder match a reference person image on device (Face).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "folder": .object(["type": .string("string"), "description": .string("Relative path to the photo folder or image to search (for example photos).")]),
                        "reference_image": .object(["type": .string("string"), "description": .string("Optional relative path to the reference face image to match against (for example reference.png).")]),
                    ]),
                    "required": .array([.string("folder")]),
                ])
            ))
            defs.append(ServeToolDefinition(
                name: "analyze_photos",
                description: "Inspect one local image or a folder of images for scenes, subjects, people, faces, and quality on device (Eye).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to an image file or folder of images (for example uploads).")]),
                    ]),
                    "required": .array([.string("path")]),
                ])
            ))
            defs.append(ServeToolDefinition(
                name: "check_image_safety",
                description: "Check one local image or a folder of images for NSFW/safety status on device (Moderator).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to an image file or folder of images (for example uploads).")]),
                    ]),
                    "required": .array([.string("path")]),
                ])
            ))
        }
        if modalities.contains(.textPII) {
            defs.append(ServeToolDefinition(
                name: "redact_pii",
                description: "Anonymize personal data (names, emails, phones, addresses, IBANs) on device using Redact. Pass a workspace file or folder in `path` (and optional `output_path` file or folder to write redacted files directly), or pass raw `text`.",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "path": .object(["type": .string("string"), "description": .string("Relative path to a text file or folder of text files to redact (for example tickets).")]),
                        "output_path": .object(["type": .string("string"), "description": .string("Optional relative output file or folder path (for example redacted) to save redacted text directly.")]),
                        "text": .object(["type": .string("string"), "description": .string("Raw text to redact if not passing path.")]),
                    ]),
                ])
            ))
        }
        if modalities.contains(.textTriage) {
            defs.append(ServeToolDefinition(
                name: "classify_text",
                description: "Run on-device multilingual text specialists across one or many texts in a single batch call. Supports tasks: language (ISO code via Tongue), topic (via Gist), toxicity (hate speech via Toxic), title (short factual title + description via Title).",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "inputs": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                            "description": .string("Array of text strings to analyze in one batch call."),
                        ]),
                        "text": .object(["type": .string("string"), "description": .string("Single text string (if not passing inputs array).")]),
                        "tasks": .object([
                            "type": .string("array"),
                            "items": .object([
                                "type": .string("string"),
                                "enum": .array([.string("language"), .string("topic"), .string("toxicity"), .string("title")]),
                            ]),
                            "description": .string("Which specialists to run on every item: language, topic, toxicity, title."),
                        ]),
                    ]),
                    "required": .array([.string("tasks")]),
                ])
            ))
        }
        return defs
    }

    /// One compact fallback tool definition covering all local Desert Ant specialist models.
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
                    "description": .string("Optional specialist-specific key/value flags (for example output and force for clear; find or people for face; timestamps for voz; has/not/best/sort for eye)."),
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

    /// Modality-gated concise positive steering note. Returns `nil` (zero tokens) when no specialist
    /// modality matches the workspace or user prompt.
    static func promptBlock(for userText: String?, workspace: WorkspaceScope?) -> String? {
        let modalities = detectModalities(workspace: workspace, userText: userText)
        guard !modalities.isEmpty else { return nil }
        var lines: [String] = []
        if modalities.contains(.audio) {
            lines.append("- Audio: use transcribe_audio, clean_audio(path, output_path), and detect_fillers directly on workspace audio files.")
        }
        if modalities.contains(.vision) {
            lines.append("- Images: use match_faces(folder, reference_image), analyze_photos(path), and check_image_safety(path) directly on workspace images or folders.")
        }
        if modalities.contains(.textPII) {
            lines.append("- PII redaction: call redact_pii(text: \"...\") on pasted text, or redact_pii(path: \"tickets\", output_path: \"redacted\") on a file or folder, to anonymize on device and get exact counts.")
        }
        if modalities.contains(.textTriage) {
            lines.append("- Multilingual text triage: call classify_text(inputs=[...], tasks=[...]) to detect language, topic, toxicity, or titles across all rows in one batch call.")
        }
        return "Local on-device specialist tools are available for this workspace:\n" + lines.joined(separator: "\n")
    }

    /// Legacy unconditional prompt block (retained for backward compatibility in tests and generic chat).
    static func promptBlock() -> String {
        """
        Local on-device Desert Ant specialist models are available through run_specialist(specialist, input, options):
        - Text specialists (pass raw text or a workspace file path in input): redact, tongue, gist, toxic, title, emo.
        - Audio/video specialists (pass a local file path in input): voz, who, clear (options: {"output": "<path>", "force": true}), uhm, clips, ear, groove.
        - Image specialists (pass a local file or folder path in input): eye, face (options: {"find": "<reference_image>"} or {"people": true}), moderator.
        """
    }

    enum UnwrapResult: Sendable {
        case call(ParsedToolCall)
        case failure(ToolExecutionResult)
    }

    /// Unwraps single-call typed modality tools (`transcribe_audio`, `clean_audio`, `detect_fillers`,
    /// `match_faces`, `analyze_photos`, `check_image_safety`) into the underlying `desertant_<id>` call.
    static func unwrapTyped(_ call: ParsedToolCall) -> UnwrapResult? {
        let lower = call.name.lowercased()
        guard case .object(let obj) = call.arguments else {
            return isTypedSpecialistTool(lower) && !isCompoundTool(lower)
                ? .failure(errorResult(call, "Arguments for \(call.name) must be a JSON object."))
                : nil
        }
        switch lower {
        case "transcribe_audio":
            guard let path = firstString(in: obj, keys: ["path", "file", "input"]) else {
                return .failure(errorResult(call, "Missing required 'path' argument for transcribe_audio."))
            }
            var args: [String: ToolJSONValue] = ["path": .string(path)]
            let ts = (obj["timestamps"] == .bool(false)) ? false : true
            args["timestamps"] = .bool(ts)
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "voz"), arguments: .object(args)))

        case "clean_audio":
            guard let path = firstString(in: obj, keys: ["path", "file", "input"]) else {
                return .failure(errorResult(call, "Missing required 'path' argument for clean_audio."))
            }
            var args: [String: ToolJSONValue] = ["path": .string(path), "force": .bool(true)]
            if let out = firstString(in: obj, keys: ["output_path", "output", "out"]) {
                args["output"] = .string(out)
            }
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "clear"), arguments: .object(args)))

        case "detect_fillers":
            guard let path = firstString(in: obj, keys: ["path", "file", "input"]) else {
                return .failure(errorResult(call, "Missing required 'path' argument for detect_fillers."))
            }
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "uhm"), arguments: .object(["path": .string(path)])))

        case "match_faces":
            guard let folder = firstString(in: obj, keys: ["folder", "path", "dir", "directory", "input"]) else {
                return .failure(errorResult(call, "Missing required 'folder' argument for match_faces."))
            }
            var args: [String: ToolJSONValue] = ["path": .string(folder)]
            if let ref = firstString(in: obj, keys: ["reference_image", "reference", "find", "target"]) {
                args["find"] = .string(ref)
            } else {
                args["people"] = .bool(true)
            }
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "face"), arguments: .object(args)))

        case "analyze_photos":
            guard let path = firstString(in: obj, keys: ["path", "folder", "file", "input"]) else {
                return .failure(errorResult(call, "Missing required 'path' argument for analyze_photos."))
            }
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "eye"), arguments: .object(["path": .string(path)])))

        case "check_image_safety":
            guard let path = firstString(in: obj, keys: ["path", "folder", "file", "input"]) else {
                return .failure(errorResult(call, "Missing required 'path' argument for check_image_safety."))
            }
            return .call(ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "moderator"), arguments: .object(["path": .string(path)])))

        default:
            return nil
        }
    }

    /// Returns a permission action if a compound specialist tool (`redact_pii` with `output_path`) writes to disk.
    static func compoundApprovalAction(for call: ParsedToolCall, workspace: WorkspaceScope?) throws -> ToolAction? {
        guard call.name.lowercased() == "redact_pii",
              case .object(let obj) = call.arguments,
              let outPath = firstString(in: obj, keys: ["output_path", "output", "output_dir"]) else {
            return nil
        }
        guard let workspace, workspace.writable else {
            throw RunError("Output path '\(outPath)' is outside the writable working folder.")
        }
        let resolved = try workspace.resolveForWrite(outPath)
        let rel = workspace.relativePath(for: resolved)
        return ToolAction(
            kind: .write,
            tool: call.name,
            summary: "Write redacted output to \(rel) in \(workspace.displayName)",
            scope: rel,
            forcePrompt: true,
            warningLines: ["Specialist tool requested writing redacted output to '\(rel)'."]
        )
    }

    /// Executes file-native `redact_pii` or batch multi-task `classify_text`.
    static func executeCompound(
        _ call: ParsedToolCall,
        workspace: WorkspaceScope?
    ) async -> ToolExecutionResult {
        let lower = call.name.lowercased()
        if lower == "redact_pii" {
            return await executeRedactPII(call, workspace: workspace)
        }
        if lower == "classify_text" {
            return await executeClassifyText(call, workspace: workspace)
        }
        return errorResult(call, "Unknown compound specialist tool: \(call.name)")
    }

    private static func executeRedactPII(_ call: ParsedToolCall, workspace: WorkspaceScope?) async -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        guard case .object(let obj) = call.arguments else {
            return errorResult(call, "Arguments for redact_pii must be a JSON object.")
        }
        let rawPath = firstString(in: obj, keys: ["path", "file", "folder", "dir"])
        let rawText = firstString(in: obj, keys: ["text", "content", "input"])
        let rawOut = firstString(in: obj, keys: ["output_path", "output", "output_dir"])

        // Direct text mode (unless rawText actually names an existing file in workspace).
        if rawPath == nil, let rawText {
            if let workspace, !rawText.contains("\n"), rawText.count <= 260,
               let resolved = try? workspace.resolve(rawText),
               FileManager.default.fileExists(atPath: resolved.path) {
                var patched = obj
                patched["path"] = .string(rawText)
                patched.removeValue(forKey: "text")
                patched.removeValue(forKey: "input")
                return await executeRedactPII(ParsedToolCall(id: call.id, name: call.name, arguments: .object(patched)), workspace: workspace)
            }
            let inner = ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "redact"), arguments: .object(["text": .string(rawText)]))
            let res = await SpecialistToolRegistry.execute(call: inner, quiet: true)
            if !res.isError, let rawOut, let workspace, workspace.writable,
               let redacted = extractRedactedText(from: res.jsonPayload) {
                if let outURL = try? workspace.resolveForWrite(rawOut) {
                    try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? Data(redacted.utf8).write(to: outURL, options: .atomic)
                }
            }
            return res
        }

        guard let rawPath else {
            return errorResult(call, "Provide either 'path' (file or folder) or 'text' for redact_pii.")
        }
        guard let workspace else {
            return errorResult(call, "A workspace is required to redact files by path.")
        }

        do {
            let targetURL = try workspace.resolve(rawPath)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
                return errorResult(call, "No file or folder found at '\(rawPath)'.")
            }

            if isDir.boolValue {
                let names = (try FileManager.default.contentsOfDirectory(atPath: targetURL.path))
                    .filter { !$0.hasPrefix(".") }
                    .sorted()
                var outDirURL: URL? = nil
                if let rawOut {
                    guard workspace.writable else { throw RunError("Workspace is read-only.") }
                    let resolvedOut = try workspace.resolveForWrite(rawOut)
                    try FileManager.default.createDirectory(at: resolvedOut, withIntermediateDirectories: true)
                    outDirURL = resolvedOut
                }
                var fileResults: [String: Any] = [:]
                var counts: [String: Int] = [:]
                var totalItems = 0
                for name in names.prefix(64) {
                    let fileURL = targetURL.appendingPathComponent(name)
                    var subDir: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &subDir), !subDir.boolValue else { continue }
                    guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
                    let inner = ParsedToolCall(id: "\(call.id)_\(name)", name: SpecialistToolRegistry.toolName(for: "redact"), arguments: .object(["text": .string(content)]))
                    let res = await SpecialistToolRegistry.execute(call: inner, quiet: true)
                    if res.isError { return res }
                    let parsed = parseJSONObject(res.jsonPayload)
                    let redacted = (parsed?["redacted"] as? String) ?? content
                    let items = (parsed?["items"] as? [[String: Any]]) ?? []
                    counts[name] = items.count
                    totalItems += items.count
                    var entry: [String: Any] = ["count": items.count, "redacted": redacted]
                    if let outDirURL {
                        let dest = outDirURL.appendingPathComponent(name)
                        try Data(redacted.utf8).write(to: dest, options: .atomic)
                        entry["output_path"] = workspace.relativePath(for: dest)
                    }
                    fileResults[name] = entry
                }
                let payloadObj: [String: Any] = [
                    "counts": counts,
                    "files": fileResults,
                    "total_redacted": totalItems,
                ]
                let json = encodeAnyJSON(payloadObj)
                let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: "redact",
                    summary: "\(counts.count) files · \(totalItems) spans hidden",
                    jsonPayload: json,
                    elapsedMs: elapsed,
                    isError: false
                )
            } else {
                guard let content = try? String(contentsOf: targetURL, encoding: .utf8) else {
                    return errorResult(call, "File '\(rawPath)' is not valid UTF-8 text.")
                }
                let inner = ParsedToolCall(id: call.id, name: SpecialistToolRegistry.toolName(for: "redact"), arguments: .object(["text": .string(content)]))
                let res = await SpecialistToolRegistry.execute(call: inner, quiet: true)
                if res.isError { return res }
                let parsed = parseJSONObject(res.jsonPayload)
                let redacted = (parsed?["redacted"] as? String) ?? content
                let items = (parsed?["items"] as? [[String: Any]]) ?? []
                var outObj: [String: Any] = [
                    "path": workspace.relativePath(for: targetURL),
                    "count": items.count,
                    "redacted": redacted,
                    "items": items,
                ]
                if let rawOut {
                    guard workspace.writable else { throw RunError("Workspace is read-only.") }
                    let dest = try workspace.resolveForWrite(rawOut)
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(redacted.utf8).write(to: dest, options: .atomic)
                    outObj["output_path"] = workspace.relativePath(for: dest)
                }
                let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
                return ToolExecutionResult(
                    toolName: call.name,
                    specialistID: "redact",
                    summary: "\(items.count) spans hidden",
                    jsonPayload: encodeAnyJSON(outObj),
                    elapsedMs: elapsed,
                    isError: false
                )
            }
        } catch {
            return errorResult(call, "\(error)")
        }
    }

    private static func executeClassifyText(_ call: ParsedToolCall, workspace: WorkspaceScope?) async -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        guard case .object(let obj) = call.arguments else {
            return errorResult(call, "Arguments for classify_text must be a JSON object.")
        }
        var texts: [String] = []
        if case .array(let arr) = obj["inputs"] {
            for item in arr {
                if case .string(let s) = item { texts.append(s) }
            }
        } else if let single = firstString(in: obj, keys: ["text", "input"]) {
            texts = [single]
        }
        guard !texts.isEmpty else {
            return errorResult(call, "Provide 'inputs' (array of strings) or 'text' for classify_text.")
        }
        var rawTasks: [String] = []
        if case .array(let arr) = obj["tasks"] {
            for item in arr {
                if case .string(let s) = item { rawTasks.append(s.lowercased()) }
            }
        } else if let single = firstString(in: obj, keys: ["tasks", "task"]) {
            rawTasks = single.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        }
        if rawTasks.isEmpty { rawTasks = ["language"] }

        var specIDs: [String] = []
        for t in rawTasks {
            switch t {
            case "language", "lang", "tongue": specIDs.append("tongue")
            case "topic", "gist": specIDs.append("gist")
            case "toxicity", "toxic", "hate", "moderation": specIDs.append("toxic")
            case "title", "summary", "headline": specIDs.append("title")
            default: break
            }
        }
        // Deduplicate preserving order
        var seen: Set<String> = []
        specIDs = specIDs.filter { seen.insert($0).inserted }
        if specIDs.isEmpty { specIDs = ["tongue"] }

        var results: [[String: Any]] = []
        for (idx, itemText) in texts.prefix(64).enumerated() {
            var row: [String: Any] = ["index": idx]
            for sid in specIDs {
                let inner = ParsedToolCall(
                    id: "\(call.id)_\(idx)_\(sid)",
                    name: SpecialistToolRegistry.toolName(for: sid),
                    arguments: .object(["text": .string(itemText)])
                )
                let res = await SpecialistToolRegistry.execute(call: inner, quiet: true)
                if let parsed = parseJSONObject(res.jsonPayload) {
                    switch sid {
                    case "tongue":
                        row["language"] = parsed["language"] ?? parsed["code"] ?? parsed
                    case "gist":
                        if let topics = parsed["topics"] as? [[String: Any]], let top = topics.first {
                            row["topic"] = top["topic"] ?? top["label"] ?? top
                        } else {
                            row["topic"] = parsed["topic"] ?? parsed["topics"] ?? parsed
                        }
                    case "toxic":
                        row["toxicity"] = parsed
                    case "title":
                        row["title"] = parsed["title"] ?? ""
                        row["description"] = parsed["description"] ?? ""
                    default:
                        row[sid] = parsed
                    }
                } else {
                    row[sid] = res.summary
                }
            }
            results.append(row)
        }
        let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: specIDs.joined(separator: ","),
            summary: "\(results.count) items · \(specIDs.joined(separator: ", "))",
            jsonPayload: encodeAnyJSON(["results": results]),
            elapsedMs: elapsed,
            isError: false
        )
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

    private static func firstString(in obj: [String: ToolJSONValue], keys: [String]) -> String? {
        for key in keys {
            if case .string(let s) = obj[key] {
                let clean = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !clean.isEmpty { return clean }
            }
        }
        return nil
    }

    private static func parseJSONObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return obj
    }

    private static func extractRedactedText(from json: String) -> String? {
        parseJSONObject(json)?["redacted"] as? String
    }

    private static func encodeAnyJSON(_ obj: Any) -> String {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let str = String(data: data, encoding: .utf8)
        else { return "{}" }
        return str
    }

    private static func errorResult(_ call: ParsedToolCall, _ message: String) -> ToolExecutionResult {
        struct ErrPayload: Encodable { let error: String }
        let json = (try? JSONEncoder().encode(ErrPayload(error: message)))
            .flatMap { String(data: $0, encoding: .utf8) }
            ?? #"{"error":"Invalid specialist tool arguments"}"#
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
