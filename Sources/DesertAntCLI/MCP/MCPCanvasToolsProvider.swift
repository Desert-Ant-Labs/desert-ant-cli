import Foundation

/// Exposes `desertant_canvas_validate` and `desertant_render_report` over MCP so external
/// coding and chat agents (Swarm, Claude Code, Codex, Cursor) can validate ```canvas blocks
/// and compile standalone offline HTML reports in-process via `AntCanvasBridge`.
struct MCPCanvasToolsProvider: MCPToolProvider {
    static let validateToolName = "desertant_canvas_validate"
    static let renderToolName = "desertant_render_report"

    let workspace: WorkspaceScope?
    let readOnly: Bool

    func listTools() async -> [MCPToolDescriptor] {
        [
            MCPToolDescriptor(
                name: Self.validateToolName,
                title: "Validate ant-canvas Block",
                description: "Validate ```canvas / ```viz / ```chart blocks in a Markdown document (or a bare canvas block) and return line-numbered diagnostics.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "source": .object([
                            "type": .string("string"),
                            "description": .string("Markdown containing ```canvas blocks, or a single canvas block body."),
                        ]),
                    ]),
                    "required": .array([.string("source")]),
                    "additionalProperties": .bool(false),
                ]),
                annotations: MCPToolAnnotations(
                    title: "Validate ant-canvas Block",
                    readOnlyHint: true,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ),
            MCPToolDescriptor(
                name: Self.renderToolName,
                title: "Render Offline HTML Report",
                description: "Validate all ```canvas blocks in a Markdown document and compile it into one standalone offline HTML report with zero external CDN dependencies.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "markdown": .object([
                            "type": .string("string"),
                            "description": .string("Markdown document with optional YAML frontmatter and ```canvas blocks."),
                        ]),
                        "output_path": .object([
                            "type": .string("string"),
                            "description": .string("Optional file path to write the compiled .html report."),
                        ]),
                        "preset": .object([
                            "type": .string("string"),
                            "description": .string("Optional theme preset: paper, neutral, dark, or auto."),
                        ]),
                        "palette": .object([
                            "type": .string("string"),
                            "description": .string("Optional chart palette: editorial, focus, sage, slate, terracotta, or mono."),
                        ]),
                        "accent": .object([
                            "type": .string("string"),
                            "description": .string("Optional accent hex color (for example #2a626b)."),
                        ]),
                    ]),
                    "required": .array([.string("markdown")]),
                    "additionalProperties": .bool(false),
                ]),
                annotations: MCPToolAnnotations(
                    title: "Render Offline HTML Report",
                    readOnlyHint: false,
                    destructiveHint: false,
                    idempotentHint: true,
                    openWorldHint: false
                )
            ),
        ]
    }

    func canHandle(toolName: String) async -> Bool {
        toolName == Self.validateToolName || toolName == Self.renderToolName
    }

    func callTool(name: String, arguments: ToolJSONValue, context: MCPRequestContext) async throws -> MCPToolResult {
        let obj = arguments.objectValue ?? [:]
        switch name {
        case Self.validateToolName:
            guard let raw = obj["source"]?.stringValue, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error("Missing required 'source' string.")
            }
            let markdown = raw.contains("```") || raw.contains("~~~") ? raw : "```canvas\n\(raw)\n```"
            let problems = AntCanvasBridge.validateMarkdownBlocks(markdown)
            let blocks = AntCanvasBridge.extractCanvasBlocks(from: markdown).count
            return .json(
                .object([
                    "valid": .bool(problems.isEmpty),
                    "blocks": .rawNumber(String(blocks)),
                    "issues": .array(problems.map { .string($0) }),
                ]),
                isError: !problems.isEmpty
            )

        case Self.renderToolName:
            guard let markdown = obj["markdown"]?.stringValue else {
                return .error("Missing required 'markdown' string.")
            }
            let problems = AntCanvasBridge.validateMarkdownBlocks(markdown)
            if !problems.isEmpty {
                return .json(
                    .object([
                        "ok": .bool(false),
                        "issues": .array(problems.map { .string($0) }),
                    ]),
                    isError: true
                )
            }
            let overrides = AntCanvasBridge.ThemeOverrides(
                preset: obj["preset"]?.stringValue,
                palette: obj["palette"]?.stringValue,
                accent: obj["accent"]?.stringValue
            )
            let html: String
            do {
                html = try AntCanvasBridge.compileDocument(
                    markdown: markdown,
                    workspaceRoot: workspace?.rootURL,
                    overrides: overrides
                )
            } catch {
                return .error(error.localizedDescription)
            }
            let bytes = html.utf8.count
            let blockCount = AntCanvasBridge.extractCanvasBlocks(from: markdown).count

            if let rawOut = obj["output_path"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !rawOut.isEmpty {
                if readOnly {
                    return .error("Writing output_path is disabled when MCP server is running in --read-only mode.")
                }
                let outURL: URL
                if let workspace {
                    guard workspace.writable else {
                        return .error("Workspace is read-only; omit output_path to receive HTML directly.")
                    }
                    do {
                        outURL = try workspace.resolveForWrite(rawOut)
                    } catch {
                        return .error(error.localizedDescription)
                    }
                } else {
                    outURL = URL(fileURLWithPath: (rawOut as NSString).expandingTildeInPath).standardizedFileURL
                }
                do {
                    try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(html.utf8).write(to: outURL, options: .atomic)
                } catch {
                    return .error("Failed to write \(outURL.path): \(error.localizedDescription)")
                }
                return .json(.object([
                    "ok": .bool(true),
                    "output_path": .string(outURL.path),
                    "bytes": .rawNumber(String(bytes)),
                    "canvas_blocks": .rawNumber(String(blockCount)),
                ]))
            }

            return .json(.object([
                "ok": .bool(true),
                "bytes": .rawNumber(String(bytes)),
                "canvas_blocks": .rawNumber(String(blockCount)),
                "html": .string(html),
            ]))

        default:
            return .error("Unknown tool: \(name)")
        }
    }
}
