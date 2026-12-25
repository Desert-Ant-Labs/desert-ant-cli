import ArgumentParser
import DesertAntDocuments
import Foundation

// MARK: - `da doc` Deterministic CLI Subcommands (Interactive, Background Tasks, & Scripts)

struct DocCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doc",
        abstract: "Read, search, edit, create, diff, validate, and render PDFs, spreadsheets, and documents.",
        subcommands: [
            Outline.self,
            Read.self,
            Search.self,
            Edit.self,
            Create.self,
            Diff.self,
            Validate.self,
            Render.self,
        ]
    )

    struct Outline: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show sheets, headings, slides, or PDF pages/bookmarks.")
        @Argument(help: "Document path.") var path: String
        @Option(name: .customLong("dir"), help: "Optional workspace root for workspace-local extensions.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .outline, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles outline for '\(url.lastPathComponent)'.")
            }
            let result = try handler.outline(at: url)
            if json {
                printJSON(result)
            } else {
                print("\(result.fileName) (\(result.format)) - \(result.summary)")
                for s in result.sections {
                    let indent = String(repeating: "  ", count: max(0, s.level - 1))
                    let extra = s.detail.map { " (\($0))" } ?? ""
                    print("\(indent)[\(s.location)] \(s.title)\(extra)")
                }
            }
        }
    }

    struct Read: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Extract structured text/tables/formulas from a document.")
        @Argument(help: "Document path.") var path: String
        @Option(name: .long, help: "Sheet/range, heading, slide, or page range (e.g. 'Q4!A1:D20', 'Pricing', 'Slide 2', '1-5').") var section: String?
        @Option(name: .long, help: "1-based starting row/block/page offset.") var offset: Int?
        @Option(name: .long, help: "Max rows, blocks, slides, or pages.") var limit: Int?
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .read, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles reading '\(url.lastPathComponent)'.")
            }
            let result = try handler.read(at: url, request: DocumentReadRequest(section: section, offset: offset, limit: limit))
            if json {
                printJSON(result)
            } else {
                print(result.text)
                if result.truncated {
                    print("\n(truncated; returned \(result.returnedRange) of \(result.totalUnits))")
                }
            }
        }
    }

    struct Search: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Search inside a PDF, spreadsheet, Word doc, or presentation.")
        @Argument(help: "Document path.") var path: String
        @Argument(help: "Search query or regex.") var query: String
        @Flag(name: .long, help: "Treat query as regex.") var regex: Bool = false
        @Flag(name: .customLong("case-sensitive"), help: "Case-sensitive search.") var caseSensitive: Bool = false
        @Option(name: .long, help: "Maximum hits (default 40).") var max: Int = 40
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .search, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles searching '\(url.lastPathComponent)'.")
            }
            let hits = try handler.search(at: url, query: DocumentSearchQuery(query: query, caseSensitive: caseSensitive, isRegex: regex, maxMatches: max))
            if json {
                printJSON(hits)
            } else if hits.isEmpty {
                print("No matches for \"\(query)\" in \(url.lastPathComponent).")
            } else {
                for h in hits {
                    print("[\(h.location)] \(h.snippet)")
                }
            }
        }
    }

    struct Edit: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Apply surgical operations to a document (supports --dry-run, --out, and Word --track-changes).")
        @Argument(help: "Document path.") var path: String
        @Option(name: .long, help: "JSON array of operations or @path/to/ops.json.") var ops: String
        @Flag(name: .customLong("track-changes"), help: "Emit native Word Tracked Changes (<w:ins>/<w:del>) for .docx edits.") var trackChanges: Bool = false
        @Option(name: .long, help: "Author name for tracked changes and comments.") var author: String = "Desert Ant"
        @Flag(name: .customLong("dry-run"), help: "Preview the semantic diff without writing to disk.") var dryRun: Bool = false
        @Option(name: .long, help: "Optional output path (writes staged copy without modifying input).") var out: String?
        @Flag(inversion: .prefixedNo, help: "Abort and do not write if post-edit validation finds errors.") var failOnInvalid: Bool = true
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .edit, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles editing '\(url.lastPathComponent)'.")
            }
            let operations = try parseOperationsArg(ops)
            let plan = try handler.planEdit(at: url, operations: operations, options: DocumentEditOptions(trackChanges: trackChanges, author: author))

            // Validate staged bytes inside a private 0o700 folder before touching target
            var issues: [DocumentValidationIssue] = []
            if handler.descriptor.capabilities.contains(.validate) {
                let valDir = FileManager.default.temporaryDirectory.appendingPathComponent("da-doc-val-\(UUID().uuidString)", isDirectory: true)
                #if os(Windows)
                try FileManager.default.createDirectory(at: valDir, withIntermediateDirectories: true)
                #else
                try FileManager.default.createDirectory(at: valDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                #endif
                defer { try? FileManager.default.removeItem(at: valDir) }
                let tmp = valDir.appendingPathComponent("staged.\(url.pathExtension)")
                try plan.proposedBytes.write(to: tmp)
                issues = handler.validate(at: tmp)
            }
            let errorIssues = issues.filter { $0.severity == .error }
            if failOnInvalid && !errorIssues.isEmpty {
                let msg = errorIssues.map { "\($0.location ?? url.lastPathComponent): \($0.message)" }.joined(separator: "; ")
                throw RunError("Validation blocked write: \(msg)")
            }

            let target = out.map { URL(fileURLWithPath: $0).standardizedFileURL } ?? url
            if !dryRun {
                try plan.proposedBytes.write(to: target, options: .atomic)
            }
            struct EditOut: Encodable {
                let path: String
                let dryRun: Bool
                let summary: String
                let diff: DocumentSemanticDiff
                let issues: [DocumentValidationIssue]
            }
            let report = EditOut(path: target.path, dryRun: dryRun, summary: plan.summary, diff: plan.diff, issues: issues)
            if json {
                printJSON(report)
            } else {
                print("\(dryRun ? "[dry-run] " : "")\(plan.summary)")
                if !plan.diff.unifiedText.isEmpty {
                    print(plan.diff.unifiedText)
                }
            }
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Create a new .xlsx, .docx, .pptx, or .pdf document.")
        @Argument(help: "Destination file path.") var path: String
        @Option(name: .long, help: "Optional document/sheet/presentation title.") var title: String?
        @Option(name: .long, help: "JSON array of operations or @path/to/ops.json.") var ops: String = "[]"
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Overwrite destination file if it already exists.") var force: Bool = false
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if !force && FileManager.default.fileExists(atPath: url.path) {
                throw RunError("File '\(url.path)' already exists. Pass --force to overwrite.")
            }
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .create, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles creating '\(url.lastPathComponent)'.")
            }
            let operations = try parseOperationsArg(ops)
            let plan = try handler.create(at: url, spec: DocumentCreateSpec(title: title, operations: operations))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try plan.proposedBytes.write(to: url, options: .atomic)
            if json {
                struct CreateOut: Encodable { let path: String; let bytes: Int; let summary: String }
                printJSON(CreateOut(path: url.path, bytes: plan.proposedBytes.count, summary: plan.summary))
            } else {
                print("\(plan.summary) (\(plan.proposedBytes.count) bytes) -> \(url.path)")
            }
        }
    }

    struct Diff: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Compute a semantic cell, paragraph, slide, or page diff between two documents.")
        @Argument(help: "Original file.") var before: String
        @Argument(help: "Updated file.") var after: String
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let aURL = URL(fileURLWithPath: before).standardizedFileURL
            let bURL = URL(fileURLWithPath: after).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: bURL, capability: .diff, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles semantic diff for '\(bURL.lastPathComponent)'.")
            }
            let aData = try Data(contentsOf: aURL)
            let bData = try Data(contentsOf: bURL)
            guard let d = handler.diff(before: aData, after: bData, relativePath: bURL.lastPathComponent) else {
                throw RunError("Could not diff '\(aURL.lastPathComponent)' and '\(bURL.lastPathComponent)'.")
            }
            if json {
                printJSON(d)
            } else {
                print("\(d.relativePath): \(d.summary)")
                if !d.unifiedText.isEmpty { print(d.unifiedText) }
            }
        }
    }

    struct Validate: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Validate document structure and spreadsheet formulas (exits non-zero on errors).")
        @Argument(help: "Document path.") var path: String
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .validate, workspaceRoot: wsRoot) else {
                throw RunError("No document extension handles validation for '\(url.lastPathComponent)'.")
            }
            let issues = handler.validate(at: url)
            if json {
                printJSON(issues)
            } else if issues.isEmpty {
                print("OK: \(url.lastPathComponent) passed validation.")
            } else {
                for i in issues {
                    let loc = i.location.map { " [\($0)]" } ?? ""
                    print("\(i.severity.rawValue.uppercased()) (\(i.code))\(loc): \(i.message)")
                }
            }
            if issues.contains(where: { $0.severity == .error }) {
                throw ExitCode(1)
            }
        }
    }

    struct Render: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Render PDF pages to PNG images for visual inspection.")
        @Argument(help: "Document path.") var path: String
        @Option(name: .long, help: "Output directory for PNG images.") var out: String
        @Option(name: .long, help: "Comma-separated 1-based page numbers (default: 1).") var pages: String = "1"
        @Option(name: .long, help: "DPI (72-300, default 144).") var dpi: Int = 144
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .render, workspaceRoot: wsRoot) else {
                throw RunError("No document extension supports rendering '\(url.lastPathComponent)' on this platform.")
            }
            let pageNums = pages.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            let rendered = try handler.render(at: url, target: DocumentRenderTarget(pages: pageNums, dpi: dpi))
            let outDir = URL(fileURLWithPath: out, isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            struct RenderedFile: Encodable { let page: Int; let path: String; let width: Int; let height: Int; let textChars: Int }
            var files: [RenderedFile] = []
            for r in rendered {
                let dst = outDir.appendingPathComponent("page-\(r.pageNumber).png")
                try r.pngData.write(to: dst)
                files.append(RenderedFile(page: r.pageNumber, path: dst.path, width: r.width, height: r.height, textChars: r.textCharacterCount))
            }
            if json {
                printJSON(files)
            } else {
                for f in files {
                    print("Page \(f.page): \(f.width)x\(f.height) -> \(f.path)")
                }
            }
        }
    }
}

// MARK: - `da extensions` Extension Management Subcommands

struct ExtensionsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "extensions",
        abstract: "List, inspect, enable, disable, trust, and test document extensions.",
        subcommands: [
            List.self,
            Inspect.self,
            Enable.self,
            Disable.self,
            Trust.self,
            Test.self,
        ],
        defaultSubcommand: List.self
    )

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List all built-in and external document extensions.")
        @Option(name: .customLong("dir"), help: "Optional workspace root to include workspace-local extensions.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            let items = DocumentExtensionRegistry.shared.listExtensions(workspaceRoot: wsRoot)
            if json {
                printJSON(items)
            } else {
                for info in items {
                    let d = info.descriptor
                    let status = !info.enabled ? "disabled" : (!info.trusted ? "untrusted" : (info.availability.available ? "ready" : "unavailable"))
                    print("\(d.id)  [\(status)]  (\(d.source.label), prio \(d.priority))")
                    print("  formats:      \(d.extensions.map { ".\($0)" }.joined(separator: ", "))")
                    print("  capabilities: \(d.capabilities.names.joined(separator: ", "))")
                    print("  backend:      \(info.availability.backend)\(info.availability.note.map { " - \($0)" } ?? "")")
                }
            }
        }
    }

    struct Inspect: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Inspect one extension by ID.")
        @Argument(help: "Extension ID (for example builtin.spreadsheet).") var id: String
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let info = DocumentExtensionRegistry.shared.listExtensions(workspaceRoot: wsRoot).first(where: { $0.descriptor.id == id }) else {
                throw RunError("Extension '\(id)' not found.")
            }
            if json {
                printJSON(info)
            } else {
                let d = info.descriptor
                print("\(d.name) (\(d.id) v\(d.version))")
                print("Summary:      \(d.summary)")
                print("Source:       \(d.source.label)\(d.source.manifestPath.map { " (\($0))" } ?? "")")
                print("Formats:      \(d.extensions.map { ".\($0)" }.joined(separator: ", "))")
                print("Capabilities: \(d.capabilities.names.joined(separator: ", "))")
                print("Enabled:      \(info.enabled) | Trusted: \(info.trusted) | Available: \(info.availability.available)")
                print("Backend:      \(info.availability.backend)")
            }
        }
    }

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Enable a disabled extension.")
        @Argument(help: "Extension ID.") var id: String

        func run() async throws {
            try DocumentExtensionRegistry.shared.setEnabled(id, enabled: true)
            print("Enabled extension '\(id)'.")
        }
    }

    struct Disable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Disable an extension.")
        @Argument(help: "Extension ID.") var id: String

        func run() async throws {
            try DocumentExtensionRegistry.shared.setEnabled(id, enabled: false)
            print("Disabled extension '\(id)'.")
        }
    }

    struct Trust: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Trust a workspace-local extension folder or manifest.")
        @Argument(help: "Path to workspace extension directory or extension.json.") var path: String

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let trustedDir = try DocumentExtensionRegistry.shared.trustWorkspaceExtension(at: url)
            let manifestURL = URL(fileURLWithPath: trustedDir, isDirectory: true).appendingPathComponent("extension.json")
            if let loaded = try? ExternalDocumentExtension.load(manifestURL: manifestURL, isWorkspaceLocal: true) {
                print("Trusted workspace extension '\(loaded.descriptor.id)' at \(trustedDir)")
                print("  command: \(loaded.command.joined(separator: " "))")
            } else {
                print("Trusted workspace extension at \(trustedDir).")
            }
        }
    }

    struct Test: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Run outline, bounded read, and validation on a file through its resolved extension.")
        @Argument(help: "Sample document path.") var path: String
        @Option(name: .customLong("dir"), help: "Optional workspace root.") var dir: String?
        @Flag(name: .long, help: "Emit machine-readable JSON.") var json: Bool = false

        func run() async throws {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let wsRoot = dir.map { URL(fileURLWithPath: $0).standardizedFileURL }
            guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .read, workspaceRoot: wsRoot) else {
                throw RunError("No active extension handles '\(url.lastPathComponent)'.")
            }
            let outline = try? handler.outline(at: url)
            let read = try handler.read(at: url, request: DocumentReadRequest(limit: 10, maxBytes: 4096))
            let issues = handler.validate(at: url)
            struct TestReport: Encodable {
                let extensionID: String
                let backend: String
                let outlineSummary: String?
                let readRange: String
                let readChars: Int
                let issues: [DocumentValidationIssue]
            }
            let rep = TestReport(
                extensionID: handler.descriptor.id,
                backend: handler.isAvailable().backend,
                outlineSummary: outline?.summary,
                readRange: read.returnedRange,
                readChars: read.text.count,
                issues: issues
            )
            if json {
                printJSON(rep)
            } else {
                print("Extension: \(rep.extensionID) (\(rep.backend))")
                if let o = rep.outlineSummary { print("Outline:   \(o)") }
                print("Read:      \(rep.readRange) (\(rep.readChars) chars)")
                print("Validate:  \(issues.isEmpty ? "OK" : "\(issues.count) issue(s)")")
            }
        }
    }
}

private func parseOperationsArg(_ raw: String) throws -> [DocumentOperation] {
    let data: Data
    if raw.hasPrefix("@") {
        let path = String(raw.dropFirst())
        data = try Data(contentsOf: URL(fileURLWithPath: path))
    } else {
        data = Data(raw.utf8)
    }
    return try JSONDecoder().decode([DocumentOperation].self, from: data)
}

private func printJSON<T: Encodable>(_ value: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(value) {
        print(String(decoding: data, as: UTF8.self))
    }
}
