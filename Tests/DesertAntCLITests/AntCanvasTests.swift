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

    func testScratchpadStoreCreatePatchRestoreAndValidation() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-scratchpad-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = ScratchpadStore(directory: tmpDir, persist: true)

        // 1. Reject external CDN URLs immediately
        XCTAssertThrowsError(try store.apply(
            id: nil,
            title: "Bad CDN",
            kind: "html",
            content: #"<script src="https://cdn.jsdelivr.net/npm/chart.js"></script><div>Hi</div>"#,
            oldString: nil,
            newString: nil,
            edits: nil
        ))

        // 2. Create an interactive HTML sketch
        let (rec1, res1) = try store.apply(
            id: nil,
            title: "Token Budget Simulator",
            kind: "html",
            content: "<div class=\"card\">\n  <h2>Budget</h2>\n  <input type=\"range\" max=\"64\">\n</div>",
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertTrue(res1.ok)
        XCTAssertEqual(rec1.id, "token-budget-simulator")
        XCTAssertEqual(rec1.version, 1)
        XCTAssertFalse(res1.patched)

        // 3. Incrementally patch with minor whitespace drift (small-model friendly)
        let (rec2, res2) = try store.apply(
            id: rec1.id,
            title: nil,
            kind: nil,
            content: nil,
            oldString: "    <input type=\"range\" max=\"64\">",
            newString: "  <input type=\"range\" max=\"256\">",
            edits: nil
        )
        XCTAssertTrue(res2.ok)
        XCTAssertTrue(res2.patched)
        XCTAssertEqual(rec2.version, 2)
        XCTAssertTrue(rec2.content.contains("max=\"256\""))
        XCTAssertEqual(rec2.versions.count, 2)

        // 4. Restore v1 cleanly (creates v3 with v1 content)
        let rec3 = try store.restore(id: rec1.id, version: 1)
        XCTAssertEqual(rec3.version, 3)
        XCTAssertTrue(rec3.content.contains("max=\"64\""))

        // 5. Persistence across reloads
        let reloaded = ScratchpadStore(directory: tmpDir, persist: true)
        XCTAssertEqual(reloaded.list().count, 1)
        XCTAssertEqual(reloaded.get(id: rec1.id)?.version, 3)

        // 6. Flow diagram in kind="canvas" validates cleanly and compiles to offline HTML
        let (flowRec, _) = try store.apply(
            id: "pipeline",
            title: "Pipeline",
            kind: "canvas",
            content: "type: flow\ndirection: lr\n---\nUser((User)) -> API[Gateway | accent] -> DB[(SQLite)]",
            oldString: nil,
            newString: nil,
            edits: nil
        )
        let html = try AntCanvasBridge.buildScratchpadHTML(
            kind: flowRec.kind.rawValue,
            content: flowRec.content,
            title: flowRec.title,
            overrides: AntCanvasBridge.ThemeOverrides(preset: "dark", palette: "editorial")
        )
        XCTAssertTrue(html.contains("default-src 'none'"))
        XCTAssertTrue(html.contains("form-action 'none'"))
        XCTAssertTrue(html.contains("window.AntSketch"))
        XCTAssertTrue(html.contains("data-theme=\"dark\""))

        // 7. Strict ID lookup never coerces traversal/reserved IDs to "sketch"
        XCTAssertNil(ScratchpadStore.validatedLookupId("../"))
        XCTAssertNil(ScratchpadStore.validatedLookupId("save"))
        XCTAssertNil(ScratchpadStore.validatedLookupId("restore"))
        XCTAssertNil(ScratchpadStore.validatedLookupId("!!!"))
        XCTAssertEqual(ScratchpadStore.validatedLookupId("my-sim-2"), "my-sim-2")
        XCTAssertEqual(ScratchpadStore.validatedLookupId("compound_calculator"), "compound-calculator")
        XCTAssertFalse(store.delete(id: "../"))

        // 8. Omitting id disambiguates colliding titles (-2) instead of overwriting
        let (dupRec, _) = try store.apply(
            id: nil,
            title: "Token Budget Simulator",
            kind: "html",
            content: "<div class=\"card\">Second simulator</div>",
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertEqual(dupRec.id, "token-budget-simulator-2")
        XCTAssertEqual(dupRec.version, 1)

        // 9. Size cap enforced cleanly
        let huge = "<div class=\"card\">" + String(repeating: "a", count: ScratchpadStore.maxContentBytes + 16) + "</div>"
        XCTAssertThrowsError(try store.apply(
            id: "too-big",
            title: "Too Big",
            kind: "html",
            content: huge,
            oldString: nil,
            newString: nil,
            edits: nil
        ))

        // 10. promptBlock omits scratchpad section when includeScratchpad is false (e.g. da run)
        let noSpPrompt = AntCanvasBridge.promptBlock(for: "Build an interactive calculator", includeScratchpad: false) ?? ""
        XCTAssertTrue(noSpPrompt.contains("```canvas"))
        XCTAssertFalse(noSpPrompt.contains("`scratchpad` tool"))

        // 11. 4B-model fuzzy patch (quote + extra space + trailing newline), metadata-only rename, and closest-lines hint
        let (fuzzyRec, fuzzyRes) = try store.apply(
            id: rec1.id,
            title: nil,
            kind: nil,
            content: nil,
            oldString: "<input   type='range'  max='64'>\n",
            newString: "  <input type=\"range\" max=\"512\">",
            edits: nil
        )
        XCTAssertTrue(fuzzyRes.ok && fuzzyRes.patched)
        XCTAssertTrue(fuzzyRec.content.contains("max=\"512\""))

        let (renamedRec, renamedRes) = try store.apply(
            id: rec1.id,
            title: "Renamed Token Budget",
            kind: nil,
            content: nil,
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertTrue(renamedRes.ok && renamedRes.patched)
        XCTAssertEqual(renamedRec.title, "Renamed Token Budget")

        XCTAssertThrowsError(try store.apply(
            id: rec1.id,
            title: nil,
            kind: nil,
            content: nil,
            oldString: "<h1>Budget Missing Heading</h1>",
            newString: "<h1>Updated</h1>",
            edits: nil
        )) { err in
            XCTAssertTrue(err.localizedDescription.contains("Closest lines:"))
        }

        // 12. Declarative kind="app" validates cleanly (syntax-only on host), supports structured controls+compute+presets, and embeds AntCanvas in offline HTML
        let (appRec, appRes) = try store.apply(
            id: "vram-estimator",
            title: "VRAM Estimator",
            subtitle: "Weights and KV cache",
            kind: nil,
            content: nil,
            controls: [
                .object(["id": .string("params"), "label": .string("Model Size"), "min": .number(1), "max": .number(70), "value": .number(9), "unit": .string("B")]),
                .object(["id": .string("bits"), "label": .string("Quantization"), "options": .array([.number(4), .number(8), .number(16)]), "value": .number(4), "unit": .string("-bit")]),
            ],
            presets: [
                .object(["label": .string("9B Q4"), "params": .number(9), "bits": .number(4)]),
            ],
            compute: "const ram = params * (bits / 8) * 1.1; return { kpis: [{ label: 'RAM Needed', value: ram.toFixed(1) + ' GB', hero: true }], chart: { type: 'bar', title: 'RAM', unit: 'GB', labels: ['Weights'], values: [ram] } };",
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertTrue(appRes.ok)
        XCTAssertEqual(appRec.kind, .app)
        XCTAssertEqual(appRec.title, "VRAM Estimator")
        XCTAssertTrue(appRec.content.contains("presets:"))

        let appHtml = try AntCanvasBridge.buildScratchpadHTML(
            kind: "app",
            content: appRec.content,
            title: appRec.title,
            overrides: AntCanvasBridge.ThemeOverrides(preset: "dark", palette: "editorial")
        )
        XCTAssertTrue(appHtml.contains("id=\"sp-app-root\""))
        XCTAssertTrue(appHtml.contains("function __compute(__s,__fmt,__usd)"))
        XCTAssertTrue(appHtml.contains("globalThis.AntCanvas"))
        XCTAssertTrue(appHtml.contains("default-src 'none'"))

        // Structured partial patching on kind="app": updating only presets preserves controls & compute,
        // and updating controls + compute preserves presets.
        let (presetPatchRec, presetPatchRes) = try store.apply(
            id: appRec.id,
            title: nil,
            subtitle: nil,
            reset: nil,
            kind: nil,
            content: nil,
            controls: nil,
            presets: [
                .object(["label": .string("9B Q4"), "params": .number(9), "bits": .number(4)]),
                .object(["label": .string("70B Q4"), "params": .number(70), "bits": .number(4)]),
            ],
            compute: nil,
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertTrue(presetPatchRes.ok && presetPatchRes.patched)
        XCTAssertEqual(presetPatchRec.version, 2)
        XCTAssertTrue(presetPatchRec.content.contains("70B Q4"))
        XCTAssertTrue(presetPatchRec.content.contains("id: params"))
        XCTAssertTrue(presetPatchRec.content.contains("const ram = params"))

        let (computePatchRec, computePatchRes) = try store.apply(
            id: appRec.id,
            title: nil,
            subtitle: nil,
            reset: nil,
            kind: nil,
            content: nil,
            controls: nil,
            presets: nil,
            compute: "const ram = params * (bits / 8) * 1.15; return { kpis: [{ label: 'RAM Needed', value: ram.toFixed(1) + ' GB', hero: true }], note: 'Includes KV overhead.' };",
            oldString: nil,
            newString: nil,
            edits: nil
        )
        XCTAssertTrue(computePatchRes.ok && computePatchRes.patched)
        XCTAssertEqual(computePatchRec.version, 3)
        XCTAssertTrue(computePatchRec.content.contains("70B Q4"), "updating compute must preserve existing presets")
        XCTAssertTrue(computePatchRec.content.contains("id: params"), "updating compute must preserve existing controls")
        XCTAssertTrue(computePatchRec.content.contains("Includes KV overhead."))

        // Edge case: leading `---`, blank lines inside sections, and zero-indent YAML list items merge cleanly without leaking into otherMeta
        let quirkyYaml = "---\ntitle: Quirky\ncontrols:\n- id: a\n  min: 1\n  max: 10\n  value: 5\n\n- id: b\n  min: 1\n  max: 10\n  value: 2\npresets:\n- label: Old\n  a: 1\n\n  b: 2\n---\nreturn { kpis: [{ label: 'Sum', value: a + b }] };"
        let mergedQuirky = try ScratchpadStore.mergeDeclarativeAppContent(
            existing: quirkyYaml,
            title: nil,
            subtitle: nil,
            reset: nil,
            controls: nil,
            presets: [],
            compute: nil
        )
        XCTAssertFalse(mergedQuirky.hasPrefix("---"), "leading --- must not leak above controls")
        XCTAssertFalse(mergedQuirky.contains("Old"), "clearing presets: [] must remove blank-line-separated preset fields")
        XCTAssertFalse(mergedQuirky.contains("  b: 2"), "preset field after blank line must not leak into otherMeta")
        XCTAssertTrue(mergedQuirky.contains("- id: a") && mergedQuirky.contains("- id: b"))
        XCTAssertTrue(AntCanvasBridge.validateScratchpad(kind: "app", content: mergedQuirky, title: "Quirky").isEmpty)

        // Genuine unrepairable syntax error in kind="app" is rejected cleanly without executing code on host
        XCTAssertThrowsError(try store.apply(
            id: "bad-app",
            title: "Bad App",
            kind: "app",
            content: "controls:\n  - id: rate\n    min: 1\n    max: 10\n    value: 5\n---\nconst broken = (1 + ;\nreturn { kpis: [] };",
            oldString: nil,
            newString: nil,
            edits: nil
        )) { err in
            XCTAssertTrue(err.localizedDescription.contains("App JS syntax error"))
        }

        // 13. Isolated dry-run verifier catches ReferenceError (with variable list), NaN KPIs, and infinite loops safely
        #if canImport(JavaScriptCore)
        XCTAssertThrowsError(try store.apply(
            id: "dryrun-ref-err",
            title: "Ref Err",
            kind: nil,
            content: nil,
            controls: [
                .object(["id": .string("daily_requests"), "min": .number(100), "max": .number(10000), "value": .number(1000)]),
            ],
            presets: nil,
            compute: "return { kpis: [{ label: 'Cost', value: usd(requests * 2) }] };",
            oldString: nil,
            newString: nil,
            edits: nil
        )) { err in
            let msg = err.localizedDescription
            XCTAssertTrue(msg.contains("App runtime error"), "Expected runtime error, got: \(msg)")
            XCTAssertTrue(msg.contains("daily_requests"), "Expected available control variable hint, got: \(msg)")
        }

        XCTAssertThrowsError(try store.apply(
            id: "dryrun-nan",
            title: "NaN Check",
            kind: nil,
            content: nil,
            controls: [
                .object(["id": .string("x"), "min": .number(1), "max": .number(10), "value": .number(5)]),
            ],
            presets: nil,
            compute: "return { kpis: [{ label: 'Bad', value: String(0 / 0) }] };",
            oldString: nil,
            newString: nil,
            edits: nil
        )) { err in
            XCTAssertTrue(err.localizedDescription.contains("NaN"))
        }

        XCTAssertThrowsError(try store.apply(
            id: "dryrun-inf-loop",
            title: "Loop Guard",
            kind: nil,
            content: nil,
            controls: [
                .object(["id": .string("x"), "min": .number(1), "max": .number(10), "value": .number(5)]),
            ],
            presets: nil,
            compute: "while (true) {} return { kpis: [{ label: 'X', value: x }] };",
            oldString: nil,
            newString: nil,
            edits: nil
        )) { err in
            let msg = err.localizedDescription
            XCTAssertTrue(msg.contains("safety limit") || msg.contains("timed out"), "Unexpected loop error: \(msg)")
        }
        #endif

        // 14. Forgiving apply(arguments:) coerces synonyms (inputs/script/stringified JSON) + additive control/preset upsert
        let coercedArgs = ToolJSONValue.object([
            "app": .object([
                "id": .string("coerced-vram"),
                "title": .string("Coerced VRAM"),
                "reset": .string("true"),
                "inputs": .string(#"[{"id":"model_size","label":"Size","min":1,"max":70,"value":9},{"id":"bits","label":"Bits","options":[4,8],"value":4}]"#),
                "presets": .array([.object(["label": .string("9B Q4"), "model_size": .number(9), "bits": .number(4)])]),
                "script": .string("const gb = model_size * (bits / 8); return { kpis: [{ label: 'RAM', value: gb.toFixed(1) + ' GB', hero: true }] };"),
            ]),
        ])
        let (coercedRec, coercedRes) = try store.apply(arguments: coercedArgs)
        XCTAssertTrue(coercedRes.ok && coercedRec.kind == .app)

        // Additive control upsert: passing ONLY 1 new control (`flash_attention`) keeps `model_size` & `bits`
        let upsertCtrlArgs = ToolJSONValue.object([
            "id": .string("coerced-vram"),
            "controls": .array([
                .object(["id": .string("flash_attention"), "label": .string("Flash Attention"), "type": .string("toggle"), "value": .bool(true)]),
            ]),
            "compute": .string("const gb = model_size * (bits / 8) * (flash_attention ? 0.85 : 1); return { kpis: [{ label: 'RAM', value: gb.toFixed(1) + ' GB', hero: true }] };"),
        ])
        let (upsertedCtrlRec, _) = try store.apply(arguments: upsertCtrlArgs)
        XCTAssertTrue(upsertedCtrlRec.content.contains("id: model_size"), "additive upsert must keep existing model_size control")
        XCTAssertTrue(upsertedCtrlRec.content.contains("id: bits"), "additive upsert must keep existing bits control")
        XCTAssertTrue(upsertedCtrlRec.content.contains("id: flash_attention"), "additive upsert must append flash_attention")

        // Additive preset upsert: passing ONLY 1 new preset (`70B Q4`) keeps `9B Q4`
        let upsertPresetArgs = ToolJSONValue.object([
            "id": .string("coerced-vram"),
            "presets": .array([
                .object(["label": .string("70B Q4"), "model_size": .number(70), "bits": .number(4)]),
            ]),
        ])
        let (upsertedPresetRec, _) = try store.apply(arguments: upsertPresetArgs)
        XCTAssertTrue(upsertedPresetRec.content.contains("9B Q4"), "additive preset upsert must preserve existing 9B Q4 preset")
        XCTAssertTrue(upsertedPresetRec.content.contains("70B Q4"), "additive preset upsert must append 70B Q4 preset")
    }
}
