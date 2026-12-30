import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
#endif

/// Bridge to the embedded `ant-canvas` visualization and standalone HTML document engine.
/// On macOS, executes in-process via JavaScriptCore with zero external dependencies.
/// On Linux/Windows, falls back to `node` when available.
enum AntCanvasBridge {
    static let renderReportToolName = "render_report"

    struct ThemeOverrides: Encodable, Sendable {
        var preset: String?
        var palette: String?
        var font: String?
        var mono: String?
        var bg: String?
        var surface: String?
        var ink: String?
        var muted: String?
        var accent: String?
        var radius: Double?
        var footer: String?
    }

    static func renderReportToolDefinition(for workspace: WorkspaceScope) -> ServeToolDefinition {
        ServeToolDefinition(
            name: renderReportToolName,
            description: "Validate ```canvas blocks and compile a Markdown report (with charts, KPI tiles, and interactive tables) into a standalone offline HTML report file in '\(workspace.displayName)'.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "path": .object([
                        "type": .string("string"),
                        "description": .string("Relative output .html path (for example q4-report.html)."),
                    ]),
                    "markdown": .object([
                        "type": .string("string"),
                        "description": .string("Markdown report content with optional YAML frontmatter and ```canvas blocks. Omit if passing input_path."),
                    ]),
                    "input_path": .object([
                        "type": .string("string"),
                        "description": .string("Optional relative path to an existing Markdown file (.md) in the workspace to compile."),
                    ]),
                    "preset": .object([
                        "type": .string("string"),
                        "description": .string("Optional theme mode: light (default paper), dark, or auto."),
                    ]),
                    "palette": .object([
                        "type": .string("string"),
                        "description": .string("Optional chart color palette: editorial (Teal + Terracotta + Sand), focus (Teal primary + grayscale comparisons), sage, slate, terracotta, or mono."),
                    ]),
                    "accent": .object([
                        "type": .string("string"),
                        "description": .string("Optional custom accent hex color (for example #2a626b)."),
                    ]),
                ]),
                "required": .array([.string("path")]),
            ])
        )
    }

    enum BridgeError: LocalizedError {
        case assetMissing(String)
        case runtimeUnavailable
        case compileFailed(String)

        var errorDescription: String? {
            switch self {
            case .assetMissing(let name):
                return "Embedded ant-canvas asset missing: \(name). Run Tools/embed."
            case .runtimeUnavailable:
                return "Rendering requires JavaScriptCore (macOS) or Node.js on PATH."
            case .compileFailed(let detail):
                return "ant-canvas failed: \(detail)"
            }
        }
    }

    /// Extract all ```canvas / ```viz / ```chart blocks from a Markdown document with 1-based start lines.
    static func extractCanvasBlocks(from markdown: String) -> [(startLine: Int, source: String)] {
        let lines = markdown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var blocks: [(Int, String)] = []
        var i = 0
        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let markerChar = trimmed.first!
                let markerCount = trimmed.prefix(while: { $0 == markerChar }).count
                if markerCount >= 3 {
                    let lang = trimmed.dropFirst(markerCount).trimmingCharacters(in: .whitespaces).lowercased()
                    let startLine = i + 1
                    var body: [String] = []
                    i += 1
                    while i < lines.count {
                        let candidate = lines[i].trimmingCharacters(in: .whitespaces)
                        if candidate.allSatisfy({ $0 == markerChar }) && candidate.count >= markerCount {
                            break
                        }
                        body.append(lines[i])
                        i += 1
                    }
                    if lang == "canvas" || lang == "viz" || lang == "chart" {
                        blocks.append((startLine, body.joined(separator: "\n")))
                    }
                }
            }
            i += 1
        }
        return blocks
    }

    /// Resolve the 4-level theme cascade (user config -> workspace .desertant/theme.json -> explicit file -> CLI overrides).
    static func loadThemeCascade(
        workspaceRoot: URL? = nil,
        themeFile: URL? = nil,
        overrides: ThemeOverrides? = nil
    ) -> [[String: Any]] {
        var cascade: [[String: Any]] = []
        let candidates: [URL?] = [
            URL(fileURLWithPath: userHomeDirectory()).appendingPathComponent(".config/desertant/theme.json"),
            workspaceRoot?.appendingPathComponent(".desertant/theme.json"),
            themeFile,
        ]
        for url in candidates.compactMap({ $0 }) {
            if let data = try? Data(contentsOf: url),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            {
                cascade.append(obj)
            }
        }
        if let overrides,
           let data = try? JSONEncoder().encode(overrides),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           !obj.isEmpty
        {
            cascade.append(obj)
        }
        return cascade
    }

    /// Validate all ```canvas / ```viz / ```chart blocks in a Markdown document.
    static func validateMarkdownBlocks(_ markdown: String) -> [String] {
        let blocks = extractCanvasBlocks(from: markdown)
        guard !blocks.isEmpty else { return [] }
        guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else { return [] }

        #if canImport(JavaScriptCore)
        guard let ctx = JSContext() else { return [] }
        ctx.evaluateScript("var globalThis = this;")
        ctx.evaluateScript(iife)
        guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("validateViz") else {
            return []
        }
        var problems: [String] = []
        for (startLine, src) in blocks {
            guard let res = fn.call(withArguments: [src]) else { continue }
            let isValid = res.objectForKeyedSubscript("valid")?.toBool() ?? true
            if !isValid {
                if let issues = res.objectForKeyedSubscript("issues")?.toArray() as? [[String: Any]] {
                    for issue in issues {
                        let relLine = (issue["line"] as? Int) ?? 1
                        let msg = (issue["message"] as? String) ?? "Invalid visualization block."
                        problems.append("Canvas block at line \(startLine + max(0, relLine - 1)): \(msg)")
                    }
                } else {
                    problems.append("Invalid canvas block starting at line \(startLine).")
                }
            }
        }
        return problems
        #else
        return (try? validateViaNode(blocks: blocks, iife: iife)) ?? []
        #endif
    }

    /// Compile a Markdown report (with frontmatter, ```canvas/```viz/```chart blocks, and theme cascade)
    /// into one standalone offline HTML file.
    static func compileDocument(
        markdown: String,
        workspaceRoot: URL? = nil,
        themeFile: URL? = nil,
        overrides: ThemeOverrides? = nil
    ) throws -> String {
        guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else {
            throw BridgeError.assetMissing("vendor/ant-canvas.iife.js")
        }
        guard let cssText = Embedded.webTextAssets["vendor/ant-canvas.css"] else {
            throw BridgeError.assetMissing("vendor/ant-canvas.css")
        }
        guard let runtimeJs = Embedded.webTextAssets["vendor/ant-canvas.runtime.iife.js"] else {
            throw BridgeError.assetMissing("vendor/ant-canvas.runtime.iife.js")
        }

        let cascade = loadThemeCascade(workspaceRoot: workspaceRoot, themeFile: themeFile, overrides: overrides)
        let optsDict: [String: Any] = [
            "cssText": cssText,
            "runtimeJs": runtimeJs,
            "themeCascade": cascade,
            "standalone": true,
        ]

        #if canImport(JavaScriptCore)
        guard let ctx = JSContext() else {
            throw BridgeError.runtimeUnavailable
        }
        var jsErr: String?
        ctx.exceptionHandler = { _, exc in
            jsErr = exc?.toString()
        }
        ctx.evaluateScript("var globalThis = this;")
        ctx.evaluateScript(iife)
        if let jsErr {
            throw BridgeError.compileFailed(jsErr)
        }
        guard let compileFn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("compileDocument") else {
            throw BridgeError.compileFailed("AntCanvas.compileDocument not found")
        }
        let result = compileFn.call(withArguments: [markdown, optsDict])
        if let jsErr {
            throw BridgeError.compileFailed(jsErr)
        }
        guard let html = result?.toString(), html.hasPrefix("<!doctype html>") else {
            throw BridgeError.compileFailed("Empty HTML output")
        }
        return html
        #else
        return try compileViaNode(markdown: markdown, iife: iife, optsDict: optsDict)
        #endif
    }

    /// Executes a Node.js helper script using temp files for both script and JSON payload
    /// (avoiding Windows' 32KB command-line limit and stdout/stdin pipe deadlocks).
    private static func runNodeBridge(script: String, payload: [String: Any]) throws -> Data {
        guard let nodePath = SearchPath.find("node") else {
            throw BridgeError.runtimeUnavailable
        }
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("da-canvas-node-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let scriptURL = tmpDir.appendingPathComponent("run.cjs")
        let inputURL = tmpDir.appendingPathComponent("input.json")
        let outputURL = tmpDir.appendingPathComponent("output.bin")

        let payloadData = try JSONSerialization.data(withJSONObject: payload)
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try payloadData.write(to: inputURL, options: .atomic)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: nodePath)
        proc.arguments = [scriptURL.path, inputURL.path, outputURL.path]
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw BridgeError.compileFailed(String(decoding: errData, as: UTF8.self))
        }
        return try Data(contentsOf: outputURL)
    }

    static func validateViaNode(blocks: [(startLine: Int, source: String)], iife: String) throws -> [String] {
        let blockPayload: [[String: Any]] = blocks.map { ["startLine": $0.startLine, "source": $0.source] }
        let script = """
        const fs = require("fs");
        \(iife)
        const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
        const problems = [];
        for (const blk of input.blocks) {
          const res = globalThis.AntCanvas.validateViz(blk.source);
          if (res && res.valid === false) {
            if (Array.isArray(res.issues) && res.issues.length > 0) {
              for (const issue of res.issues) {
                const relLine = typeof issue.line === "number" ? issue.line : 1;
                const msg = typeof issue.message === "string" ? issue.message : "Invalid visualization block.";
                problems.push(`Canvas block at line ${blk.startLine + Math.max(0, relLine - 1)}: ${msg}`);
              }
            } else {
              problems.push(`Invalid canvas block starting at line ${blk.startLine}.`);
            }
          }
        }
        fs.writeFileSync(process.argv[3], JSON.stringify(problems), "utf8");
        """
        let outData = try runNodeBridge(script: script, payload: ["blocks": blockPayload])
        return (try? JSONSerialization.jsonObject(with: outData) as? [String]) ?? []
    }

    static func compileViaNode(markdown: String, iife: String, optsDict: [String: Any]) throws -> String {
        let script = """
        const fs = require("fs");
        \(iife)
        const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
        const html = globalThis.AntCanvas.compileDocument(input.markdown, input.opts);
        fs.writeFileSync(process.argv[3], html, "utf8");
        """
        let outData = try runNodeBridge(script: script, payload: ["markdown": markdown, "opts": optsDict])
        let html = String(decoding: outData, as: UTF8.self)
        guard html.hasPrefix("<!doctype html>") else {
            throw BridgeError.compileFailed("Empty HTML output")
        }
        return html
    }

    /// Returns true when raw uncompiled ```canvas / ```viz / ```chart fences appear inside
    /// hand-written HTML, which would display literal backticks in a browser instead of charts.
    static func containsRawCanvasFence(_ text: String) -> Bool {
        guard !text.contains("class=\"av-doc\"") && !text.contains("av-doc-menu-btn") else {
            return false
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
            if trimmed == "```canvas" || trimmed == "```viz" || trimmed == "```chart"
                || trimmed == "~~~canvas" || trimmed == "~~~viz" || trimmed == "~~~chart"
            {
                return true
            }
        }
        return false
    }

    /// Conditional prompt guidance injected only when the user asks for charts, dashboards,
    /// interactive tables, or visual HTML reports. Keeps 32K coding/plain turns zero-overhead.
    static func promptBlock(for userText: String) -> String? {
        let low = userText.lowercased()
        let triggers = [
            "chart", "graph", "plot", "dashboard", "visuali", "kpi", "pareto",
            "scatter", "donut", "bar chart", "line chart", "html report",
            "interactive table", "interactive report", "infographic", "ant-canvas",
            "compare", "comparison", "breakdown", "trend", "metrics", "board pack", "summary report",
        ]
        guard triggers.contains(where: { low.contains($0) }) else { return nil }
        return """
        To show charts, KPI tiles, or interactive tables inline, write a fenced ```canvas block (rendered live in Web Chat). Never put ```canvas blocks inside raw HTML via workspace_write_file. To save a standalone offline HTML report file, always call `render_report` with `path` and Markdown (`markdown`) containing ```canvas blocks:
        ```canvas
        type: bar
        title: Q4 Revenue
        unit: K
        | Region | Q4 |
        | --- | --- |
        | EMEA | 340 |
        | US | 265 |
        ```
        Types: `kpi` (`| Metric | Value | Delta | Note |`; add `Spark` only for real sequential time series, never for categorical comparisons), `bar`, `column`, `line`, `area`, `scatter` (`| Label | X | Y | Group |`, `x:`, `y:`, `frontier: up-left`; include `Group` column to color-code categories), `donut`, `stack`, `table` (`databars: true`, `heatmap: true`), `callout`, `grid` (panels separated by `---`).
        Color hierarchy: series colors follow column order (col 1 = Teal primary, col 2 = Terracotta secondary, col 3 = Warm Sand tertiary, cols 4+ = grayscale). Always put the primary subject or hero metric in column 1; set `palette: focus` for hero-vs-rivals benchmarks so all rivals stay grayscale. Only chart real numbers from the user or workspace files.
        """
    }
}
