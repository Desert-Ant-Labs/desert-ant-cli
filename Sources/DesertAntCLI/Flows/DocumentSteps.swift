import DesertAntDocuments
import Foundation

/// Deterministic document steps for `da flow` and `da cron` background automation.
enum DocumentSteps {
    static let all: [StepDef] = [read, outline, validate, edit]

    /// Resolves a flow step's input document path safely: accepts typed `.path` values directly,
    /// and restricts untrusted `.string` paths to `outputRoot` (preventing prompt-injected reads/writes
    /// of arbitrary host files).
    private static func resolveSafeFlowURL(from run: StepRun, forWrite: Bool = false) throws -> URL {
        let rawVal = run.inputs["file"]
        let url: URL
        if let typedPath = rawVal?.path, !typedPath.isEmpty {
            url = URL(fileURLWithPath: typedPath).resolvingSymlinksInPath()
        } else if let strPath = rawVal?.string, !strPath.isEmpty {
            let candidate = URL(fileURLWithPath: strPath, relativeTo: run.context.run.outputRoot).resolvingSymlinksInPath()
            let rootPath = run.context.run.outputRoot.resolvingSymlinksInPath().path
            let cleanRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
            guard candidate.path == cleanRoot || candidate.path.hasPrefix(cleanRoot + "/") else {
                throw StepError("String file path '\(strPath)' escapes the flow working directory.")
            }
            url = candidate
        } else {
            throw StepError("Document step requires a file path input.")
        }
        if !forWrite {
            do {
                try DocumentWorkspaceBridge.ensureSafeInputFile(at: url)
            } catch {
                throw StepError("\(error)")
            }
        }
        return url
    }

    static let read = StepDef(
        type: "doc.read",
        summary: "Reads structured text/tables/formulas from a PDF, spreadsheet, Word doc, or presentation.",
        category: .input,
        inputs: [Port(id: "file", type: .any)],
        outputs: [Port(id: "text", type: .text)],
        defaults: ["section": "", "limit": 120]
    ) { run in
        let url = try resolveSafeFlowURL(from: run)
        let wsRoot = run.context.run.outputRoot
        guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .read, workspaceRoot: wsRoot) else {
            throw StepError("No document extension handles reading \(url.lastPathComponent).")
        }
        let sec = run.params["section"]?.string
        let limit = run.params["limit"]?.int ?? 120
        let res = try handler.read(at: url, request: DocumentReadRequest(
            section: sec?.isEmpty == false ? sec : nil,
            limit: limit
        ))
        return ["text": .text(res.text)]
    }

    static let outline = StepDef(
        type: "doc.outline",
        summary: "Extracts sheets, headings, slides, or PDF bookmarks/pages from a document.",
        category: .input,
        inputs: [Port(id: "file", type: .any)],
        outputs: [Port(id: "text", type: .text)]
    ) { run in
        let url = try resolveSafeFlowURL(from: run)
        let wsRoot = run.context.run.outputRoot
        guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .outline, workspaceRoot: wsRoot) else {
            throw StepError("No document extension handles outlining \(url.lastPathComponent).")
        }
        let out = try handler.outline(at: url)
        let lines = ["\(out.fileName): \(out.summary)"] + out.sections.map { "[\($0.location)] \($0.title)" }
        return ["text": .text(lines.joined(separator: "\n"))]
    }

    static let validate = StepDef(
        type: "doc.validate",
        summary: "Validates a spreadsheet, Word doc, presentation, or PDF and returns issues (fails on errors if strict=true).",
        category: .logic,
        inputs: [Port(id: "file", type: .any)],
        outputs: [Port(id: "text", type: .text)],
        defaults: ["strict": false]
    ) { run in
        let url = try resolveSafeFlowURL(from: run)
        let wsRoot = run.context.run.outputRoot
        guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .validate, workspaceRoot: wsRoot) else {
            return ["text": .text("OK (no validator registered for .\(url.pathExtension))")]
        }
        let issues = handler.validate(at: url)
        let strict = run.params["strict"]?.bool ?? false
        if strict && issues.contains(where: { $0.severity == .error }) {
            let summary = issues.map(\.message).joined(separator: "; ")
            throw StepError("Document validation failed for \(url.lastPathComponent): \(summary)")
        }
        let text = issues.isEmpty ? "OK" : issues.map { "\($0.severity.rawValue): \($0.message)" }.joined(separator: "\n")
        return ["text": .text(text)]
    }

    static let edit = StepDef(
        type: "doc.edit",
        summary: "Applies surgical JSON operations to a document (previews diff unless --apply is passed).",
        category: .output,
        inputs: [Port(id: "file", type: .any)],
        outputs: [Port(id: "text", type: .text)],
        defaults: ["operations": "[]", "track_changes": false, "author": "Desert Ant"]
    ) { run in
        let url = try resolveSafeFlowURL(from: run, forWrite: true)
        do { try DocumentWorkspaceBridge.ensureSafeInputFile(at: url) } catch { throw StepError("\(error)") }
        let wsRoot = run.context.run.outputRoot
        guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .edit, workspaceRoot: wsRoot) else {
            throw StepError("No document extension handles editing \(url.lastPathComponent).")
        }
        let opsJSON = run.params["operations"]?.string ?? "[]"
        let ops = try JSONDecoder().decode([DocumentOperation].self, from: Data(opsJSON.utf8))
        let track = run.params["track_changes"]?.bool ?? false
        let author = run.params["author"]?.string ?? "Desert Ant"
        let editOpts = DocumentEditOptions(trackChanges: track, author: author, allowedRoot: wsRoot)
        let plan = try handler.planEdit(at: url, operations: ops, options: editOpts)

        guard plan.proposedBytes.count <= DocumentWorkspaceBridge.maxRichDocumentBytes else {
            throw StepError("Proposed document exceeds maximum size limit.")
        }

        // Validate staged bytes in a private 0o700 temp folder before writing!
        if handler.descriptor.capabilities.contains(.validate) {
            let valDir = FileManager.default.temporaryDirectory.appendingPathComponent("da-flow-val-\(UUID().uuidString)", isDirectory: true)
            #if os(Windows)
            try FileManager.default.createDirectory(at: valDir, withIntermediateDirectories: true)
            #else
            try FileManager.default.createDirectory(at: valDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            #endif
            defer { try? FileManager.default.removeItem(at: valDir) }
            let staged = valDir.appendingPathComponent("staged.\(url.pathExtension)")
            try plan.proposedBytes.write(to: staged)
            let issues = handler.validate(at: staged).filter { $0.severity == .error }
            if !issues.isEmpty {
                let msg = issues.map(\.message).joined(separator: "; ")
                throw StepError("Post-edit document validation failed: \(msg)")
            }
        }

        guard run.context.run.options.apply else {
            run.context.note = "pass --apply to write \(url.lastPathComponent)"
            return ["text": .text("[dry-run] \(plan.summary)\n\(plan.diff.unifiedText)")]
        }
        try plan.proposedBytes.write(to: url, options: .atomic)
        run.context.run.wrote(url.path)
        return ["text": .text("\(plan.summary)\n\(plan.diff.unifiedText)")]
    }
}
