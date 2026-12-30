import XCTest
@testable import DesertAntCLI

final class AntCanvasTests: XCTestCase {
    func testValidateMarkdownBlocksCatchesErrorsAndAcceptsValidCharts() {
        let validMd = """
        # Quarterly Report

        ```canvas
        type: bar
        title: Revenue by Region
        | Region | Q4 |
        | --- | --- |
        | EMEA | €340K |
        | NA | €265K |
        ```
        """
        XCTAssertTrue(AntCanvasBridge.validateMarkdownBlocks(validMd).isEmpty)

        let brokenMd = """
        # Broken Chart

        ```viz
        type: bogus_chart
        | A | B |
        | 1 | 2 |
        ```
        """
        let problems = AntCanvasBridge.validateMarkdownBlocks(brokenMd)
        XCTAssertEqual(problems.count, 1)
        if let first = problems.first {
            XCTAssertTrue(first.contains("Unknown chart type"), "Unexpected error: \(first)")
        }

        // WorkspaceFileValidators surfaces canvas block errors on .md files automatically.
        let wsProblems = WorkspaceFileValidators.problems(in: brokenMd, path: "report.md")
        XCTAssertTrue(wsProblems.contains { $0.contains("Unknown chart type") })
    }

    func testCompileDocumentWithThemeCascadeStaysOffline() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("da-canvas-\(UUID().uuidString)")
        let themeDir = tmpDir.appendingPathComponent(".desertant")
        try FileManager.default.createDirectory(at: themeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let wsTheme = ##"{"preset":"neutral","accent":"#2563eb","footer":"Workspace Footer"}"##
        try wsTheme.write(to: themeDir.appendingPathComponent("theme.json"), atomically: true, encoding: .utf8)

        let md = """
        ---
        title: Sales Summary
        ---

        ## Snapshot

        ```canvas
        type: kpi
        | Metric | Value | Change |
        | Revenue | €15,559 | +14.2% |
        ```
        """

        let html = try AntCanvasBridge.compileDocument(markdown: md, workspaceRoot: tmpDir)
        XCTAssertTrue(html.hasPrefix("<!doctype html>"))
        XCTAssertTrue(html.contains("--av-accent:#2563eb"))
        XCTAssertTrue(html.contains("Workspace Footer"))
        XCTAssertTrue(html.contains("Sales Summary"))
        XCTAssertFalse(html.contains("fonts.googleapis.com"))
        XCTAssertFalse(html.contains("cdn.jsdelivr.net"))
    }

    func testNodeFallbackValidateAndCompileWorkViaTempFiles() throws {
        try XCTSkipIf(SearchPath.find("node") == nil, "node is not on PATH")
        let iife = try XCTUnwrap(Embedded.webTextAssets["vendor/ant-canvas.iife.js"])
        let cssText = try XCTUnwrap(Embedded.webTextAssets["vendor/ant-canvas.css"])
        let runtimeJs = try XCTUnwrap(Embedded.webTextAssets["vendor/ant-canvas.runtime.iife.js"])

        let brokenMd = """
        ```canvas
        type: bogus_chart
        | A | B |
        | 1 | 2 |
        ```
        """
        let blocks = AntCanvasBridge.extractCanvasBlocks(from: brokenMd)
        let problems = try AntCanvasBridge.validateViaNode(blocks: blocks, iife: iife)
        XCTAssertEqual(problems.count, 1)
        XCTAssertTrue(problems.first?.contains("Unknown chart type") == true)

        let validMd = """
        # Node Compile Test

        ```canvas
        type: kpi
        | Metric | Value |
        | Revenue | $14.8M |
        ```
        """
        let html = try AntCanvasBridge.compileViaNode(
            markdown: validMd,
            iife: iife,
            optsDict: ["cssText": cssText, "runtimeJs": runtimeJs, "themeCascade": [], "standalone": true]
        )
        XCTAssertTrue(html.hasPrefix("<!doctype html>"))
        XCTAssertTrue(html.contains("Node Compile Test"))
        XCTAssertTrue(html.contains("$14.8M"))
    }

    func testConditionalPromptBlockIsZeroOverheadForCodingPrompts() {
        XCTAssertNil(AntCanvasBridge.promptBlock(for: "Fix the failing unit test in auth.py"))
        XCTAssertNotNil(AntCanvasBridge.promptBlock(for: "Build a dashboard with a bar chart and interactive table"))
    }

    func testMCPCanvasToolsValidateAndRenderReport() async throws {
        let handler = MCPProtocolHandler()
        let listResp = await handler.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"tools/list","params":{}}"#)
        XCTAssertTrue(listResp?.contains("desertant_canvas_validate") == true)
        XCTAssertTrue(listResp?.contains("desertant_render_report") == true)

        let valReq = #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_canvas_validate","arguments":{"source":"type: bar\n| Region | Q4 |\n| EMEA | 340 |"}}}"#
        let valResp = await handler.handle(line: valReq)
        XCTAssertTrue(valResp?.contains(#"\"valid\":true"#) == true)

        let renReq = ##"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desertant_render_report","arguments":{"markdown":"# Summary\n\n```canvas\ntype: kpi\n| Metric | Value |\n| Revenue | $14.8M |\n```"}}}"##
        let renResp = await handler.handle(line: renReq)
        XCTAssertTrue(renResp?.contains("<!doctype html>") == true)
        XCTAssertTrue(renResp?.contains("Revenue") == true)
    }

    func testWorkspaceRenderReportToolValidatesAndCompilesOfflineHtml() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("da-ws-render-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let ws = try WorkspaceScope(directory: tmpDir.path, writable: true)
        XCTAssertTrue(WorkspaceScope.toolDefinitions(for: ws).contains { $0.name == AntCanvasBridge.renderReportToolName })

        // Invalid canvas block returns an actionable error so models self-correct.
        let badCall = ParsedToolCall(
            id: "bad-1",
            name: AntCanvasBridge.renderReportToolName,
            arguments: .object([
                "path": .string("broken.html"),
                "markdown": .string("```canvas\ntype: bogus_chart\n| A | B |\n| 1 | 2 |\n```"),
            ])
        )
        let badResult = ws.execute(call: badCall)
        XCTAssertTrue(badResult.isError)
        XCTAssertTrue(badResult.summary.contains("Unknown chart type"))

        // Valid Markdown compiles offline and writes the HTML file cleanly.
        let goodMd = """
        ---
        title: Benchmark Summary
        ---

        ```canvas
        type: bar
        title: Pass Rate
        unit: %
        | Harness | Score |
        | --- | --- |
        | Desert Ant | 90.2 |
        | Rival | 79.4 |
        ```
        """
        let goodCall = ParsedToolCall(
            id: "good-1",
            name: AntCanvasBridge.renderReportToolName,
            arguments: .object([
                "path": .string("summary.html"),
                "markdown": .string(goodMd),
                "preset": .string("dark"),
                "palette": .string("focus"),
            ])
        )
        let goodResult = ws.execute(call: goodCall)
        XCTAssertFalse(goodResult.isError, goodResult.summary)
        let html = try String(contentsOf: tmpDir.appendingPathComponent("summary.html"), encoding: .utf8)
        XCTAssertTrue(html.hasPrefix("<!doctype html>"))
        XCTAssertTrue(html.contains("Benchmark Summary"))
        XCTAssertTrue(html.contains("av-doc-menu-btn"))
        XCTAssertFalse(html.contains("cdn.jsdelivr.net"))

        // workspace_write_file rejects raw ```canvas blocks inside .html and redirects to render_report.
        let rawCanvasHtmlCall = ParsedToolCall(
            id: "raw-html-1",
            name: "workspace_write_file",
            arguments: .object([
                "path": .string("bad-raw.html"),
                "content": .string("<!doctype html><html><body>\n```canvas\ntype: bar\n| A | B |\n| X | 1 |\n```\n</body></html>"),
            ])
        )
        let rawCanvasRes = ws.execute(call: rawCanvasHtmlCall)
        XCTAssertTrue(rawCanvasRes.isError)
        XCTAssertTrue(rawCanvasRes.summary.contains("render_report"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpDir.appendingPathComponent("bad-raw.html").path))

        // Normal .html files without raw ```canvas fences continue to work untouched.
        let normalHtmlCall = ParsedToolCall(
            id: "normal-html-1",
            name: "workspace_write_file",
            arguments: .object([
                "path": .string("app.html"),
                "content": .string("<!doctype html><html><body><h1>Hello</h1></body></html>"),
            ])
        )
        let normalHtmlRes = ws.execute(call: normalHtmlCall)
        XCTAssertFalse(normalHtmlRes.isError, normalHtmlRes.summary)
    }
}
