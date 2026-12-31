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

    #if canImport(JavaScriptCore)
    private static let jsLock = NSLock()
    private static nonisolated(unsafe) var sharedVM: JSVirtualMachine?
    private static nonisolated(unsafe) var sharedContext: JSContext?

    private static func withJSContext<T>(_ body: (JSContext, () -> String?, () -> Void) throws -> T) throws -> T {
        jsLock.lock()
        defer { jsLock.unlock() }
        if sharedContext == nil {
            guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else {
                throw BridgeError.assetMissing("vendor/ant-canvas.iife.js")
            }
            guard let vm = JSVirtualMachine(), let ctx = JSContext(virtualMachine: vm) else {
                throw BridgeError.runtimeUnavailable
            }
            var initErr: String?
            ctx.exceptionHandler = { _, exc in initErr = exc?.toString() }
            ctx.evaluateScript("var globalThis = this;")
            ctx.evaluateScript(iife)
            if let initErr { throw BridgeError.compileFailed(initErr) }
            sharedVM = vm
            sharedContext = ctx
        }
        guard let ctx = sharedContext else { throw BridgeError.runtimeUnavailable }
        var callErr: String?
        ctx.exceptionHandler = { _, exc in callErr = exc?.toString() }
        defer { ctx.exceptionHandler = nil }
        return try body(ctx, { callErr }, { callErr = nil })
    }
    #endif

    /// Validate all ```canvas / ```viz / ```chart blocks in a Markdown document.
    static func validateMarkdownBlocks(_ markdown: String) -> [String] {
        let blocks = extractCanvasBlocks(from: markdown)
        guard !blocks.isEmpty else { return [] }
        guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else { return [] }

        #if canImport(JavaScriptCore)
        do {
            return try withJSContext { ctx, jsErr, clearErr in
                guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("validateViz") else {
                    return ["Canvas validator unavailable."]
                }
                var problems: [String] = []
                for (startLine, src) in blocks {
                    clearErr()
                    guard let res = fn.call(withArguments: [src]) else {
                        problems.append("Canvas block at line \(startLine): \(jsErr() ?? "validation error")")
                        continue
                    }
                    if let err = jsErr() {
                        problems.append("Canvas block at line \(startLine): \(err)")
                        continue
                    }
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
            }
        } catch {
            return ["Canvas validator failed: \(error.localizedDescription)"]
        }
        #else
        do {
            return try validateViaNode(blocks: blocks, iife: iife)
        } catch {
            return ["Canvas validator unavailable: \(error.localizedDescription)"]
        }
        #endif
    }

    /// Normalize an SVG scratchpad (ensuring xmlns and viewBox) before writing standalone `.svg` files.
    static func normalizeScratchpadSvg(_ rawSvg: String) -> String {
        #if canImport(JavaScriptCore)
        if let text = try? withJSContext({ ctx, jsErr, _ -> String? in
            guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("normalizeScratchpadSvg"),
                  let res = fn.call(withArguments: [rawSvg]),
                  jsErr() == nil
            else { return nil }
            return res.toString()
        }), !text.isEmpty {
            return text
        }
        #endif
        return rawSvg
    }

    /// Validate a Scratchpad payload (`html`, `svg`, or `canvas`) via JavaScriptCore (macOS)
    /// or the temp-file Node bridge (Linux/Windows). Returns actionable errors when invalid.
    static func validateScratchpad(kind: String, content: String, title: String? = nil) -> [String] {
        guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else { return [] }
        #if canImport(JavaScriptCore)
        do {
            return try withJSContext { ctx, jsErr, _ in
                guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("validateScratchpad") else {
                    return ["Scratchpad validator unavailable."]
                }
                var spec: [String: Any] = ["kind": kind, "content": content]
                if let title { spec["title"] = title }
                guard let res = fn.call(withArguments: [spec]) else {
                    return [jsErr() ?? "Scratchpad validation failed."]
                }
                if let err = jsErr() { return [err] }
                let isValid = res.objectForKeyedSubscript("valid")?.toBool() ?? true
                if isValid { return [] }
                if let issues = res.objectForKeyedSubscript("issues")?.toArray() as? [[String: Any]], !issues.isEmpty {
                    return issues.compactMap { $0["message"] as? String }
                }
                return ["Invalid scratchpad content."]
            }
        } catch {
            return ["Scratchpad validator failed: \(error.localizedDescription)"]
        }
        #else
        do {
            return try validateScratchpadViaNode(kind: kind, content: content, title: title, iife: iife)
        } catch {
            return ["Scratchpad validator unavailable: \(error.localizedDescription)"]
        }
        #endif
    }

    /// Execute a declarative `kind: "app"` compute body inside a fresh, disposable,
    /// zero-privilege `JSContext` (no host APIs, frozen prototypes, loop-step guard,
    /// 150ms wall-clock deadline) on both default and perturbed control values.
    /// Catches `ReferenceError`, `TypeError`, `NaN` KPIs, and malformed chart payloads
    /// before the sketch ever reaches the user's browser.
    static func dryRunAppSpec(content: String, title: String? = nil) -> [String] {
        #if canImport(JavaScriptCore)
        // Step 1: Parse normalized controls + compute body using read-only AntCanvas.parseAppSpec (zero execution).
        struct ParsedDryRun {
            let controlIds: [String]
            let defaultStateJSON: String
            let perturbedStateJSON: String?
            let bindingsJS: String
            let computeJS: String
        }
        let parsed: ParsedDryRun? = try? withJSContext { ctx, jsErr, _ in
            guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("parseAppSpec"),
                  let res = fn.call(withArguments: [content, title ?? ""]),
                  jsErr() == nil,
                  let spec = res.objectForKeyedSubscript("spec"),
                  !spec.isUndefined, !spec.isNull,
                  let rawControls = spec.objectForKeyedSubscript("controls")?.toArray() as? [[String: Any]],
                  let computeStr = spec.objectForKeyedSubscript("compute")?.toString(),
                  !computeStr.isEmpty
            else { return nil }

            var ids: [String] = []
            var defaultState: [String: Any] = [:]
            var perturbedState: [String: Any] = [:]
            var didPerturb = false

            for ctrl in rawControls {
                guard let id = ctrl["id"] as? String, !id.isEmpty else { continue }
                ids.append(id)
                let val = ctrl["value"] ?? 0
                defaultState[id] = val
                if !didPerturb {
                    let ctype = (ctrl["type"] as? String) ?? "range"
                    if ctype == "toggle", let b = val as? Bool {
                        perturbedState[id] = !b
                        didPerturb = true
                    } else if (ctype == "segmented" || ctype == "select"),
                              let opts = ctrl["options"] as? [Any], opts.count > 1 {
                        let nextOpt = opts.first { String(describing: $0) != String(describing: val) } ?? opts.last!
                        perturbedState[id] = nextOpt
                        didPerturb = true
                    } else if ctype != "segmented", ctype != "select", ctype != "toggle",
                              let curNum = (val as? NSNumber)?.doubleValue {
                        let lo = (ctrl["min"] as? NSNumber)?.doubleValue ?? 0
                        let hi = (ctrl["max"] as? NSNumber)?.doubleValue ?? max(lo + 100, curNum + 10)
                        let nextNum = abs(hi - curNum) > 1e-9 ? hi : lo
                        perturbedState[id] = nextNum
                        didPerturb = true
                    } else {
                        perturbedState[id] = val
                    }
                } else {
                    perturbedState[id] = val
                }
            }

            let reserved: Set<String> = [
                "break", "case", "catch", "class", "const", "continue", "debugger", "default",
                "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for",
                "function", "if", "import", "in", "instanceof", "let", "new", "null", "return",
                "super", "switch", "this", "throw", "true", "try", "typeof", "var", "void",
                "while", "with", "yield", "await", "arguments", "eval", "state", "fmt", "usd",
            ]
            var used = Set(ids)
            var bindingParts: [String] = []
            for id in ids {
                bindingParts.append("var \(id)=__s.\(id);")
                // Mirror ant-canvas camelCase <-> snake_case alias bindings
                if id.contains("_") {
                    let pieces = id.split(separator: "_", omittingEmptySubsequences: true)
                    if pieces.count > 1 {
                        let camel = String(pieces[0]) + pieces.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
                        if !used.contains(camel), !reserved.contains(camel) {
                            used.insert(camel)
                            bindingParts.append("var \(camel)=__s.\(id);")
                        }
                    }
                }
                if id.range(of: #"[a-z0-9][A-Z]"#, options: .regularExpression) != nil {
                    let snake = id.replacingOccurrences(of: #"([a-z0-9])([A-Z])"#, with: "$1_$2", options: .regularExpression).lowercased()
                    if !used.contains(snake), !reserved.contains(snake) {
                        used.insert(snake)
                        bindingParts.append("var \(snake)=__s.\(id);")
                    }
                }
            }

            guard let defData = try? JSONSerialization.data(withJSONObject: defaultState),
                  let defJSON = String(data: defData, encoding: .utf8)
            else { return nil }
            var pertJSON: String?
            if didPerturb,
               let pData = try? JSONSerialization.data(withJSONObject: perturbedState),
               let pStr = String(data: pData, encoding: .utf8) {
                pertJSON = pStr
            }

            return ParsedDryRun(
                controlIds: ids,
                defaultStateJSON: defJSON,
                perturbedStateJSON: pertJSON,
                bindingsJS: bindingParts.joined(),
                computeJS: computeStr
            )
        }
        guard let parsed else { return [] }

        // Step 2: Bound concurrent dry-run workers so adversarial braceless loops can never starve GCD.
        guard Self.dryRunSlots.wait(timeout: .now()) == .success else { return [] }

        // Use a per-invocation random const closure for the iteration counter so compute code
        // cannot reset `steps` or overwrite the tick guard, while matching buildAppRuntimeHtml's exact var scope.
        let tickId = "__da_t_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())"
        let guardedCompute = Self.injectDryRunLoopGuard(parsed.computeJS, tickId: tickId)
        let idsLabel = parsed.controlIds.joined(separator: ", ")

        let harnessScript = """
        (function() {
          "use strict";
          Object.freeze(Object.prototype);
          Object.freeze(Array.prototype);
          const \(tickId) = (function() {
            var s = 0;
            return function(reset) {
              if (reset) { s = 0; return; }
              if (++s > 50000) throw new Error("Loop exceeded safety limit (50,000 iterations)");
            };
          })();
          function __fd(d) { return typeof d === "number" && isFinite(d) ? Math.max(0, Math.min(8, Math.round(d))) : 0; }
          function __usd(n, d) { var x = Number(n); var fd = __fd(d); return isFinite(x) ? "$" + x.toLocaleString("en-US", { minimumFractionDigits: fd, maximumFractionDigits: fd }) : String(n == null ? "" : n); }
          function __fmt(n, d) {
            if (d === "currency" || d === "$" || d === "usd") return __usd(n, 2);
            if (d === "percent" || d === "%") { var p = Number(n); return isFinite(p) ? p.toLocaleString("en-US", { maximumFractionDigits: 1 }) + "%" : String(n == null ? "" : n); }
            var x = Number(n);
            return isFinite(x) ? x.toLocaleString("en-US", { maximumFractionDigits: __fd(d) }) : String(n == null ? "" : n);
          }
          function __compute(__s) {
            var state = __s, fmt = __fmt, usd = __usd;
            \(parsed.bindingsJS)
            \(guardedCompute)
          }
          function __checkOutput(out, phase) {
            if (!out || typeof out !== "object") return "compute() must return an object { kpis, chart, ... } (" + phase + ").";
            var kpis = Array.isArray(out.kpis) ? out.kpis : [];
            var hasChart = Boolean((out.chart && typeof out.chart === "object") || (Array.isArray(out.charts) && out.charts.length > 0));
            var hasTable = Boolean(out.table && typeof out.table === "object");
            var hasNote = Boolean(out.note || out.callout);
            if (kpis.length === 0 && !hasChart && !hasTable && !hasNote) {
              return "compute() returned an empty object with no kpis, chart, table, or note.";
            }
            for (var i = 0; i < kpis.length; i++) {
              var k = kpis[i];
              if (!k || typeof k !== "object") continue;
              var v = String(k.value == null ? "" : k.value);
              if (/\\b(?:NaN|undefined|Infinity)\\b|\\[object Object\\]/.test(v)) {
                return "KPI '" + String(k.label || i) + "' produced invalid value '" + v + "' (" + phase + "). Check formula math and variable names.";
              }
            }
            return "";
          }
          var s0 = \(parsed.defaultStateJSON);
          var r0 = __compute(s0);
          var err0 = __checkOutput(r0, "default state");
          if (err0) return err0;
          \(parsed.perturbedStateJSON.map { "var s1 = \($0); \(tickId)(true); var r1 = __compute(s1); var err1 = __checkOutput(r1, 'updated control state'); if (err1) return err1;" } ?? "")
          return "";
        })();
        """

        final class DryRunBox: @unchecked Sendable {
            var issue: String?
        }
        let box = DryRunBox()
        let sem = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            defer { Self.dryRunSlots.signal() }
            guard let vm = JSVirtualMachine(), let ctx = JSContext(virtualMachine: vm) else {
                sem.signal()
                return
            }
            var thrown: String?
            ctx.exceptionHandler = { _, exc in
                thrown = exc?.toString() ?? "Unknown runtime error"
            }
            let res = ctx.evaluateScript(harnessScript)
            if let thrown {
                if thrown.contains("ReferenceError") || thrown.contains("Can't find variable") || thrown.contains("is not defined") {
                    box.issue = "App runtime error: \(thrown). Available control variables: \(idsLabel) (or read state.<id>)."
                } else {
                    box.issue = "App runtime error: \(thrown)."
                }
            } else if let msg = res?.toString(), !msg.isEmpty, msg != "undefined" {
                box.issue = "App runtime error: \(msg)"
            }
            sem.signal()
        }
        let waited = sem.wait(timeout: .now() + .milliseconds(150))
        if waited == .timedOut {
            return ["App runtime error: compute() timed out (>150ms). Simplify loops or check termination conditions."]
        }
        if let issue = box.issue, !issue.isEmpty {
            return [issue]
        }
        return []
        #else
        return []
        #endif
    }

    #if canImport(JavaScriptCore)
    private static let dryRunSlots = DispatchSemaphore(value: 2)

    private static func injectDryRunLoopGuard(_ code: String, tickId: String) -> String {
        // Insert `<tickId>();` right after `{` on `for (...) {`, `while (...) {`, and `do {` loops.
        var out = code
        if let re = try? NSRegularExpression(pattern: #"\b(?:for|while)\s*\([^;\n{}]*(?:;[^;\n{}]*;[^;\n{}]*)?\)\s*\{"#, options: []) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$0 \(tickId)();")
        }
        if let re = try? NSRegularExpression(pattern: #"\bdo\s*\{"#, options: []) {
            out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$0 \(tickId)();")
        }
        return out
    }
    #endif

    static func validateScratchpadViaNode(kind: String, content: String, title: String?, iife: String) throws -> [String] {
        var spec: [String: Any] = ["kind": kind, "content": content]
        if let title { spec["title"] = title }
        let script = """
        const fs = require("fs");
        \(iife)
        const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
        const res = globalThis.AntCanvas.validateScratchpad(input.spec);
        const out = (res && res.valid === false)
          ? (Array.isArray(res.issues) && res.issues.length ? res.issues.map(i => i.message || "Invalid scratchpad content.") : ["Invalid scratchpad content."])
          : [];
        fs.writeFileSync(process.argv[3], JSON.stringify(out), "utf8");
        """
        let outData = try runNodeBridge(script: script, payload: ["spec": spec])
        return (try? JSONSerialization.jsonObject(with: outData) as? [String]) ?? []
    }

    /// Compile a Scratchpad (`app`, `html`, `svg`, or `canvas`) into a standalone offline HTML document.
    static func buildScratchpadHTML(
        kind: String,
        content: String,
        title: String? = nil,
        overrides: ThemeOverrides? = nil
    ) throws -> String {
        guard let iife = Embedded.webTextAssets["vendor/ant-canvas.iife.js"] else {
            throw BridgeError.assetMissing("vendor/ant-canvas.iife.js")
        }
        let needsCanvas = kind == "canvas" || kind == "app" || content.contains("AntCanvas")
        var spec: [String: Any] = ["kind": kind, "content": content]
        if let title { spec["title"] = title }
        var opts: [String: Any] = [:]
        if needsCanvas {
            opts["bundleJs"] = Embedded.webTextAssets["vendor/ant-canvas.bundle.js"] ?? ""
        }
        if let overrides,
           let data = try? JSONEncoder().encode(overrides),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           !obj.isEmpty
        {
            opts["theme"] = obj
            opts["preferDark"] = (overrides.preset == "dark")
        }
        #if canImport(JavaScriptCore)
        return try withJSContext { ctx, jsErr, _ in
            guard let fn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("buildScratchpadHtml") else {
                throw BridgeError.compileFailed("AntCanvas.buildScratchpadHtml not found")
            }
            let out = fn.call(withArguments: [spec, opts])
            if let err = jsErr() { throw BridgeError.compileFailed(err) }
            guard let html = out?.toString(), !html.isEmpty else {
                throw BridgeError.compileFailed("Empty scratchpad HTML output")
            }
            return html
        }
        #else
        let script = """
        const fs = require("fs");
        \(iife)
        const input = JSON.parse(fs.readFileSync(process.argv[2], "utf8"));
        const html = globalThis.AntCanvas.buildScratchpadHtml(input.spec, input.opts);
        fs.writeFileSync(process.argv[3], html, "utf8");
        """
        let outData = try runNodeBridge(script: script, payload: ["spec": spec, "opts": opts])
        return String(decoding: outData, as: UTF8.self)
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
        return try withJSContext { ctx, jsErr, _ in
            guard let compileFn = ctx.objectForKeyedSubscript("AntCanvas")?.objectForKeyedSubscript("compileDocument") else {
                throw BridgeError.compileFailed("AntCanvas.compileDocument not found")
            }
            let result = compileFn.call(withArguments: [markdown, optsDict])
            if let err = jsErr() {
                throw BridgeError.compileFailed(err)
            }
            guard let html = result?.toString(), html.hasPrefix("<!doctype html>") else {
                throw BridgeError.compileFailed("Empty HTML output")
            }
            return html
        }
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
        #if os(Windows)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        #else
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #endif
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
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        let deadline = Date().addingTimeInterval(5.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            throw BridgeError.compileFailed("Node bridge timed out after 5s")
        }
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

    /// Conditional prompt guidance injected only when the user asks for charts, diagrams,
    /// interactive sketches, or visual HTML reports. Keeps coding/plain turns zero-overhead.
    static func promptBlock(for userText: String, includeScratchpad: Bool = true) -> String? {
        let low = userText.lowercased()
        let triggers = [
            "chart", "graph", "plot", "dashboard", "visuali", "kpi", "pareto",
            "scatter", "donut", "bar chart", "line chart", "html report",
            "interactive table", "interactive report", "infographic", "ant-canvas",
            "compare", "comparison", "breakdown", "trend", "metrics", "board pack", "summary report",
            "diagram", "flowchart", "architecture", "pipeline", "workflow", "state machine",
            "sketch", "scratchpad", "widget", "interactive", "simulator", "calculator",
            "wireframe", "mockup", "draw", "svg", "explainer",
        ]
        guard triggers.contains(where: { low.contains($0) }) else { return nil }
        var lines: [String] = [
            """
            Visual output (choose the lightest option that fits):
            1. Inline ```canvas block for charts, KPIs, tables, and architecture/flow diagrams (rendered live in chat; never put ```canvas inside raw HTML):
            ```canvas
            type: bar
            title: Q4 Latency
            unit: ms
            palette: focus
            | Engine | Latency |
            | --- | --- |
            | Desert Ant | 18 |
            | Rival A | 42 |
            ```
            ```canvas
            type: flow
            title: Request Pipeline
            direction: lr
            ---
            ((Client)) -> [API Gateway | accent]: HTTPS -> [(Database)]
            ```
            Types: `kpi` (`| Metric | Value | Delta | Note |`), `bar`, `column`, `line`, `area`, `scatter` (`| Label | X | Y | Group |`, `frontier: up-left`), `donut`, `stack`, `table` (`databars: true`, `heatmap: true`), `flow` (shapes `[Box]`, `(Pill)`, `((Circle))`, `{Diamond}`, `[(DB)]`; tones `| accent`, `| positive`, `| warning`, `| negative`, `| muted`; `group Name { ... }`; `-->` dashed), `callout`, `grid` (panels separated by `---`). Put the primary/hero row or column first; use `palette: focus` for hero-vs-rivals. Only chart real numbers.
            """,
        ]
        if includeScratchpad {
            lines.append(
                """
                2. `scratchpad` tool ONLY for interactive calculators, simulators, sliders, estimators, or freeform custom SVG drawings (opens live in the side pane without touching git files; NEVER use for plain charts or flow diagrams):
                - DEFAULT for interactive tools (`kind: "app"`): pass structured `title`, optional `subtitle`, `controls`, optional `presets`, and `compute` (pure JS body returning `{ kpis, chart, charts, table, note }`). Desert Ant renders the full UI, teal sliders, segmented pills, switches, preset chips, Reset button, dark mode, and live charts automatically.
                - Control objects: slider `{ id, label, min, max, step, value, prefix, unit }`, segmented pills `{ id, label, options: [2, 4, 8, 16], value, unit }`, or switch `{ id, label, type: "toggle", value: true }`. Every control `id` is available directly as a typed JS variable inside `compute` (do not call `document.getElementById`) along with `state`, `fmt(n, d)` (for numbers/GB/ms), and `usd(n, d)` (for dollars only).
                - Example `scratchpad` call: `{"title":"Savings Growth","controls":[{"id":"principal","label":"Principal","min":1000,"max":100000,"step":1000,"value":10000,"prefix":"$"},{"id":"rate","label":"Rate","options":[3,5,7,10],"value":7,"unit":"%"}],"compute":"const labels=[],values=[]; for(let y=0;y<=10;y++){labels.push('Yr '+y);values.push(Math.round(principal*Math.pow(1+rate/100,y)));} const t=values[values.length-1]; return {kpis:[{label:'Total',value:usd(t),hero:true},{label:'Gain',value:usd(t-principal)}],chart:{type:'line',title:'Growth',unit:'$',labels,values}};"}`
                - For custom vector illustrations use `kind: "svg"` with `content` using `var(--av-bg)`, `var(--av-surface)`, `var(--av-border)`, `var(--av-ink)`, `var(--av-muted)`, `var(--av-s1)`. Only use `kind: "html"` with `content` for freeform custom canvas animations or games (no external URLs).
                - On follow-up tweaks to an interactive app, pass `id` with just the updated `controls`, `presets`, and/or `compute` fields (untouched sections are preserved automatically). For `svg` or `html` sketches, patch incrementally with `id` + `old_string` + `new_string`.
                """
            )
        }
        lines.append(
            "3. `render_report` tool to compile a multi-section Markdown report with ```canvas blocks into a standalone offline `.html` file in the workspace."
        )
        return lines.joined(separator: "\n")
    }
}
