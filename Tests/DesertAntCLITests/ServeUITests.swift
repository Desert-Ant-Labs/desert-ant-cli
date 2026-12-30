import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class ServeUITests: XCTestCase {
    func testEmbeddedWebAssetsResolveAndBlockTraversal() {
        let html = ServeUI.html(
            activeModelID: "gemma-4-e2b",
            displayName: "Gemma 4 E2B",
            edition: "Silver",
            hardware: "Apple M4 Max",
            isDiffusion: false
        )
        XCTAssertTrue(html.contains("<body class=\"app chat-shell\">"))
        XCTAssertTrue(html.contains("/assets/brand/app.css"))
        XCTAssertTrue(html.contains("/assets/theme.css"))
        XCTAssertTrue(html.contains("/assets/js/app.js"))
        XCTAssertTrue(html.contains("id=\"studio-modal\""))
        XCTAssertTrue(html.contains("id=\"record-btn\""))
        XCTAssertTrue(html.contains("rel=\"icon\""))
        XCTAssertTrue(html.contains("Gemma 4 E2B"))
        XCTAssertTrue(html.contains("id=\"edition-sep\""))
        XCTAssertTrue(html.contains("id=\"think-level\""))
        XCTAssertFalse(html.contains("id=\"think-wrap\""))
        XCTAssertFalse(html.contains("id=\"think-popover\""))
        XCTAssertFalse(html.contains("__BOOT_JSON__"))

        let theme = ServeUI.asset(at: "theme.css")
        XCTAssertNotNil(theme)
        XCTAssertEqual(theme?.contentType, "text/css; charset=utf-8")

        let appJS = ServeUI.asset(at: "js/app.js")
        XCTAssertNotNil(appJS)
        XCTAssertEqual(appJS?.contentType, "text/javascript; charset=utf-8")

        let studioJS = ServeUI.asset(at: "js/studio.js")
        XCTAssertNotNil(studioJS)
        XCTAssertEqual(studioJS?.contentType, "text/javascript; charset=utf-8")

        let font = ServeUI.asset(at: "brand/fonts/inclusive-sans-var.woff2")
        XCTAssertNotNil(font)
        XCTAssertEqual(font?.contentType, "font/woff2")
        XCTAssertGreaterThan(font?.data.count ?? 0, 1000)

        XCTAssertNil(ServeUI.asset(at: "../manifest.json"))
        XCTAssertNil(ServeUI.asset(at: "js/../../etc/passwd"))
        XCTAssertNil(ServeUI.asset(at: "does-not-exist.js"))
    }

    func testRootIconsServeTheDesertAntMark() {
        let html = ServeUI.html(
            activeModelID: "gemma-4-e2b",
            displayName: "Gemma 4 E2B",
            edition: "Silver",
            hardware: "Apple M4 Max"
        )
        XCTAssertTrue(html.contains("<link rel=\"icon\" type=\"image/x-icon\" href=\"/favicon.ico\""))
        XCTAssertTrue(html.contains("<link rel=\"apple-touch-icon\" href=\"/apple-touch-icon.png\""))

        let favicon = ServeUI.rootIcon(at: "/favicon.ico")
        XCTAssertEqual(favicon?.contentType, "image/x-icon")
        XCTAssertEqual(favicon?.data.prefix(4), Data([0, 0, 1, 0]))

        let png = Data([0x89, 0x50, 0x4E, 0x47])
        for path in [
            "/apple-touch-icon.png",
            "/apple-touch-icon-precomposed.png",
            "/apple-touch-icon-120x120.png",
            "/apple-touch-icon-180x180-precomposed.png",
        ] {
            let icon = ServeUI.rootIcon(at: path)
            XCTAssertEqual(icon?.contentType, "image/png", path)
            XCTAssertEqual(icon?.data.prefix(4), png, path)
        }

        XCTAssertNil(ServeUI.rootIcon(at: "/apple-touch-icon-x.png"))
        XCTAssertNil(ServeUI.rootIcon(at: "/apple-touch-icon-12x.png"))
        XCTAssertNil(ServeUI.rootIcon(at: "/apple-touch-icon.png.exe"))
        XCTAssertNil(ServeUI.rootIcon(at: "/favicon.png"))
    }

    func testUploadRoundTripAndValidation() throws {
        let sample = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let info = try ServeUI.saveUpload(data: sample, contentType: "image/png", originalName: "chart.png")
        XCTAssertTrue(info.url.hasPrefix("/uploads/img-"))
        XCTAssertTrue(info.filename.hasSuffix(".png"))
        XCTAssertEqual(info.bytes, sample.count)

        let loaded = ServeUI.loadUpload(named: info.filename)
        XCTAssertEqual(loaded?.data, sample)
        XCTAssertEqual(loaded?.contentType, "image/png")

        XCTAssertNil(ServeUI.loadUpload(named: "../secret.png"))
        XCTAssertNil(ServeUI.loadUpload(named: "not-an-upload.png"))

        try? FileManager.default.removeItem(atPath: info.path)
    }

    func testMarkdownStreamTablesCodeBoxesListsAndLinks() {
        let palette = Palette(enabled: true)
        var md = MarkdownStreamRenderer(enabled: true, palette: palette, indent: "  ", maxWidth: 80)
        let input = """
        ## Summary
        > Local inference stays private.
        - [x] Ship Brand v2 web chat
        - [ ] Benchmark long context
        - Bullet with *italic*, ~~old~~, and [Desert Ant](https://desertant.com)
        1. First step

        | Model | Speed |
        | --- | ---: |
        | Qwen4 | 474 tok/s |

        ```swift
        // fast path
        let speed = 474
        ```
        """
        // Stream 3 characters at a time like real token chunks to test chunk-boundary handling
        var out = ""
        var idx = input.startIndex
        while idx < input.endIndex {
            let next = input.index(idx, offsetBy: 3, limitedBy: input.endIndex) ?? input.endIndex
            out += md.push(String(input[idx..<next]))
            idx = next
        }
        out += md.push("\n") + md.finish()
        XCTAssertTrue(out.contains("Summary"))
        XCTAssertTrue(out.contains("▎ "))
        XCTAssertTrue(out.contains("☑ "))
        XCTAssertTrue(out.contains("☐ "))
        XCTAssertTrue(out.contains("• "))
        XCTAssertTrue(out.contains("\u{1B}[3mitalic\u{1B}[23m"))
        XCTAssertTrue(out.contains("\u{1B}[9m"))
        XCTAssertTrue(out.contains("\u{1B}]8;;https://desertant.com\u{1B}\\"))
        XCTAssertTrue(out.contains("─┼─"))
        XCTAssertTrue(out.contains("474 tok/s"))
        XCTAssertTrue(out.contains("── "))
        XCTAssertTrue(out.contains("swift"))
        XCTAssertTrue(out.contains("let speed = 474"))
        XCTAssertFalse(out.contains("│ let speed = 474"), "Code lines must not have left border glyphs so terminal selection copies cleanly")
    }

    func testChatChromeFormatsToolArgsConcisely() {
        let args: ToolJSONValue = .object([
            "text": .string("Contact anna@example.com about the release tomorrow morning."),
            "mode": .string("strict"),
        ])
        let preview = ChatChrome.formatToolArgs(args, maxChars: 60)
        XCTAssertTrue(preview.contains("mode=\"strict\""))
        XCTAssertTrue(preview.contains("text=\"Contact anna@example.com"))
        XCTAssertLessThanOrEqual(preview.count, 63)
    }

    func testMarkdownStreamDisabledPassesThroughUnchangedForPipes() {
        var md = MarkdownStreamRenderer(enabled: false, palette: Palette(enabled: false))
        let raw = "## Title\n\n- item\n\n```swift\nlet x = 1\n```\n"
        XCTAssertEqual(md.push(raw) + md.finish(), raw)
    }

    func testServeLogFormatsRequestsEventsModelSwitchesAndShutdown() {
        var lines: [String] = []
        let log = Serve.ServeLog(palette: Palette(enabled: false), quiet: false) { lines.append($0) }

        let metrics = LLMGenerationMetrics(
            promptTokens: 120,
            generatedTokens: 142,
            prefillSeconds: 0.026,
            decodeSeconds: 0.955,
            ttftMs: 26.0,
            promptTokPerSec: 4615.4,
            decodeTokPerSec: 148.6,
            dirtyMemoryBytes: 12_000_000_000,
            stopped: true,
            speculative: false,
            backend: "Metal"
        )
        log.logCompletion(route: "POST /v1/chat/completions", stream: true, status: 200, metrics: metrics, toolCalls: 2)
        log.logEvent(route: "POST /v1/specialists/redact", status: 200, detail: "redact", elapsedMs: 14)
        log.logEvent(route: "POST /v1/uploads", status: 400, detail: "empty upload")
        log.logModelLoading(displayName: "Gemma 4 E2B", edition: "Silver")
        log.logModelSwitch(displayName: "Gemma 4 E2B", edition: "Silver", seconds: 4.24)
        log.printShutdownSummary()

        XCTAssertEqual(lines.count, 6)
        XCTAssertTrue(lines[0].contains("● 200"))
        XCTAssertTrue(lines[0].contains("POST /v1/chat/completions"))
        XCTAssertTrue(lines[0].contains("sse "))
        XCTAssertTrue(lines[0].contains("142 tok"))
        XCTAssertTrue(lines[0].contains("+2 tools"))

        XCTAssertTrue(lines[1].contains("● 200"))
        XCTAssertTrue(lines[1].contains("14ms"))

        XCTAssertTrue(lines[2].contains("✗ 400"))
        XCTAssertTrue(lines[2].contains("empty upload"))

        XCTAssertTrue(lines[3].contains("⇄"))
        XCTAssertTrue(lines[3].contains("Loading Gemma 4 E2B (Silver)"))

        XCTAssertTrue(lines[4].contains("Switched model to Gemma 4 E2B (Silver) in 4.2s"))

        XCTAssertTrue(lines[5].contains("Stopped"))
        XCTAssertTrue(lines[5].contains("3 requests"))
        XCTAssertTrue(lines[5].contains("142 tok"))
    }

    func testBenchmarkOnlyMeasuresDesertAntModels() throws {
        let asset = try XCTUnwrap(ServeUI.asset(at: "js/benchmark.js"))
        let js = String(decoding: asset.data, as: UTF8.self)
        XCTAssertFalse(js.contains("/v1/benchmark/proxy"))
        XCTAssertNil(js.range(of: #"\b[Rr]ace"#, options: .regularExpression))
        let html = String(decoding: try XCTUnwrap(ServeUI.asset(at: "index.html")).data, as: UTF8.self)
        XCTAssertFalse(html.contains("bench-race"))
        XCTAssertFalse(html.contains("data-bench-mode"))
    }

    func testOnboardingStateAutoLaunchAndReset() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("da-onboard-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("onboarded")

        XCTAssertTrue(OnboardingState.shouldAutoLaunch(isInteractive: true, cachedLLMsEmpty: true, env: [:], markerURL: marker))
        XCTAssertFalse(OnboardingState.shouldAutoLaunch(isInteractive: false, cachedLLMsEmpty: true, env: [:], markerURL: marker))
        XCTAssertFalse(OnboardingState.shouldAutoLaunch(isInteractive: true, cachedLLMsEmpty: false, env: [:], markerURL: marker))
        XCTAssertFalse(OnboardingState.shouldAutoLaunch(isInteractive: true, cachedLLMsEmpty: true, env: ["DESERTANT_NO_INIT": "1"], markerURL: marker))
        XCTAssertFalse(OnboardingState.shouldAutoLaunch(isInteractive: true, cachedLLMsEmpty: true, env: ["CI": "true"], markerURL: marker))

        OnboardingState.markComplete(to: marker)
        XCTAssertFalse(OnboardingState.shouldAutoLaunch(isInteractive: true, cachedLLMsEmpty: true, env: [:], markerURL: marker))

        let targets = Reset.collectTargets(
            keepModels: true,
            includeGlobalSkills: false,
            apiKeyFile: dir.appendingPathComponent("missing-key"),
            updateCacheFile: dir.appendingPathComponent("missing-cache"),
            onboardingFile: marker,
            workspaceConfigFile: dir.appendingPathComponent("missing-workspace.json"),
            cacheConfigFile: dir.appendingPathComponent("missing-cache.json"),
            modelCacheRoot: dir.appendingPathComponent("missing-models").path,
            skillPaths: []
        )
        XCTAssertEqual(targets.map(\.kind), [.onboarding])
    }

    func testWorkspaceWriteConfigPersistenceAndSecurity() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("da-ws-write-\(UUID().uuidString)")
        let folder = base.appendingPathComponent("notes")
        let outsideDir = base.appendingPathComponent("outside")
        let cfgURL = base.appendingPathComponent("config/workspace.json")
        try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        XCTAssertEqual(WorkspaceConfig.expandPath("~/DesertAnt"), WorkspaceConfig.defaultFolderURL.path)
        XCTAssertEqual(WorkspaceConfig.expandPath("~\\DesertAnt"), WorkspaceConfig.defaultFolderURL.path)
        XCTAssertEqual(WorkspaceConfig.expandPath("%USERPROFILE%\\DesertAnt"), WorkspaceConfig.defaultFolderURL.path)

        let savedScope = try WorkspaceConfig.save(path: folder.path, writable: true, createIfMissing: true, to: cfgURL)
        XCTAssertTrue(savedScope.writable)
        XCTAssertEqual(savedScope.modeLabel, "rw")
        XCTAssertEqual(WorkspaceConfig.load(from: cfgURL), WorkspaceConfig.Saved(path: savedScope.rootURL.path, writable: true))

        let resolvedDefault = try WorkspaceConfig.resolveForSession(explicitDir: nil, noDir: false, readOnly: false, configURL: cfgURL)
        XCTAssertEqual(resolvedDefault?.rootURL, savedScope.rootURL)
        XCTAssertEqual(resolvedDefault?.writable, true)

        let resolvedRO = try WorkspaceConfig.resolveForSession(explicitDir: nil, noDir: false, readOnly: true, configURL: cfgURL)
        XCTAssertEqual(resolvedRO?.writable, false)
        XCTAssertEqual(resolvedRO?.modeLabel, "ro")

        let resolvedNone = try WorkspaceConfig.resolveForSession(explicitDir: nil, noDir: true, readOnly: false, configURL: cfgURL)
        XCTAssertNil(resolvedNone)

        // Tool definitions expose write and document-edit tools only when writable
        XCTAssertEqual(WorkspaceScope.toolDefinitions(for: savedScope).map(\.name), [
            "workspace_list_files", "workspace_read_file", "workspace_search_files", "workspace_edit_file", "workspace_write_file", "render_report", "workspace_edit_document",
        ])
        XCTAssertEqual(WorkspaceScope.toolDefinitions(for: resolvedRO!).map(\.name), [
            "workspace_list_files", "workspace_read_file", "workspace_search_files",
        ])

        let created = try savedScope.writeFile(path: "drafts/summary.md", content: "# Summary\nFirst line\n", append: false)
        XCTAssertTrue(created.created)
        XCTAssertFalse(created.appended)
        XCTAssertEqual(created.relativePath, "drafts/summary.md")

        let appended = try savedScope.writeFile(path: "drafts/summary.md", content: "Second line\n", append: true)
        XCTAssertFalse(appended.created)
        XCTAssertTrue(appended.appended)
        let readBack = try savedScope.readFile(path: "drafts/summary.md")
        XCTAssertEqual(readBack.content, "# Summary\nFirst line\nSecond line\n")

        XCTAssertThrowsError(try resolvedRO!.writeFile(path: "drafts/blocked.md", content: "nope"))

        // Secret paths and symlink escapes (existing dir and dangling symlink) are blocked on write
        XCTAssertThrowsError(try savedScope.writeFile(path: ".env", content: "KEY=1"))
        XCTAssertThrowsError(try savedScope.writeFile(path: "certs/server.pem", content: "secret"))
        XCTAssertThrowsError(try savedScope.writeFile(path: "../escape.txt", content: "escape"))

        try FileManager.default.createSymbolicLink(
            at: savedScope.rootURL.appendingPathComponent("escape-dir"),
            withDestinationURL: outsideDir
        )
        XCTAssertThrowsError(try savedScope.writeFile(path: "escape-dir/nested/evil.txt", content: "escape"))

        try FileManager.default.createSymbolicLink(
            at: savedScope.rootURL.appendingPathComponent("dangling-escape"),
            withDestinationURL: outsideDir.appendingPathComponent("future.txt")
        )
        XCTAssertThrowsError(try savedScope.writeFile(path: "dangling-escape", content: "escape"))

        // Reset detects workspace.json without touching user files
        let resetTargets = Reset.collectTargets(
            keepModels: true,
            includeGlobalSkills: false,
            apiKeyFile: base.appendingPathComponent("missing-key"),
            updateCacheFile: base.appendingPathComponent("missing-cache"),
            onboardingFile: base.appendingPathComponent("missing-onboard"),
            workspaceConfigFile: cfgURL,
            cacheConfigFile: base.appendingPathComponent("missing-cache.json"),
            modelCacheRoot: base.appendingPathComponent("missing-models").path,
            skillPaths: []
        )
        XCTAssertEqual(resetTargets.map(\.kind), [.workspaceConfig])
        try Reset.apply(resetTargets)
        XCTAssertNil(WorkspaceConfig.load(from: cfgURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedScope.rootURL.appendingPathComponent("drafts/summary.md").path))
    }

    func testWorkspaceScopeJailingSecretsAndTools() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("da-ws-test-\(UUID().uuidString)")
        let root = base.appendingPathComponent("project")
        let outside = base.appendingPathComponent("outside.txt")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        try "let answer = 42\n// Desert Ant local test\n".write(to: root.appendingPathComponent("src/Main.swift"), atomically: true, encoding: .utf8)
        try "SECRET_TOKEN=nope\n".write(to: root.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try "private-key-material".write(to: root.appendingPathComponent("server.pem"), atomically: true, encoding: .utf8)
        try "outside-data".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape.txt"), withDestinationURL: outside)

        let ws = try WorkspaceScope(directory: root.path)
        XCTAssertThrowsError(try ws.resolve("../outside.txt"))
        XCTAssertThrowsError(try ws.resolve("escape.txt"))
        XCTAssertThrowsError(try ws.resolve(".env"))
        XCTAssertThrowsError(try ws.resolve("server.pem"))
        XCTAssertNoThrow(try ws.resolve("src/Main.swift"))

        let list = try ws.listFiles()
        XCTAssertEqual(list.map(\.path), ["src/Main.swift"])

        let read = try ws.readFile(path: "src/Main.swift")
        XCTAssertTrue(read.content.contains("let answer = 42"))
        XCTAssertFalse(read.truncated)

        let matches = try ws.searchFiles(query: "desert ant")
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches[0].line, 2)

        XCTAssertTrue(WorkspaceScope.isAllowedMediaPath(root.appendingPathComponent("src/Main.swift").path, workspace: ws, uploadsDir: ServeUI.uploadsDirectory()))
        XCTAssertFalse(WorkspaceScope.isAllowedMediaPath(outside.path, workspace: ws, uploadsDir: ServeUI.uploadsDirectory()))

        // Multi-file ServeUI upload (Swift code + WAV audio)
        let swiftUpload = try ServeUI.saveUpload(data: Data("print(1)\n".utf8), contentType: "text/plain", originalName: "Hello.swift")
        XCTAssertEqual(swiftUpload.kind, "text")
        XCTAssertEqual(swiftUpload.textContent, "print(1)\n")
        XCTAssertTrue(swiftUpload.filename.hasPrefix("file-"))
        XCTAssertNotNil(ServeUI.loadUpload(named: swiftUpload.filename))

        let wavUpload = try ServeUI.saveUpload(data: Data([0x52, 0x49, 0x46, 0x46]), contentType: "audio/wav", originalName: "note.wav")
        XCTAssertEqual(wavUpload.kind, "audio")
        XCTAssertNil(wavUpload.textContent)
    }

    func testToolCallStreamGateThinkingFramingAndBareJSONFallback() {
        // 1. Live prose + Inkling thinking + Swift code fences stream through without false tool holdback
        var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        let inklingStream = "<|message_model|><|content_thinking|>Check file first.<|end_message|><|message_model|><|content_text|>Here is Swift:\n```swift\nlet x = {\"a\": 1}\n```<|end_message|>"
        var streamed = ""
        var i = inklingStream.startIndex
        while i < inklingStream.endIndex {
            let next = inklingStream.index(i, offsetBy: 4, limitedBy: inklingStream.endIndex) ?? inklingStream.endIndex
            streamed += gate.push(String(inklingStream[i..<next]))
            i = next
        }
        streamed += gate.finish()
        XCTAssertFalse(gate.sawToolCallPrefix)
        XCTAssertEqual(streamed, "<think>Check file first.</think>Here is Swift:\n```swift\nlet x = {\"a\": 1}\n```")

        // 2. Tool call stream suppresses <tool_call> JSON while streaming pre-tool thinking live
        var toolGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        let toolStream = "<think>Need to read ticket.</think>\n<tool_call>\n{\"name\":\"workspace_read_file\",\"arguments\":{\"path\":\"inbox/t.md\"}}\n</tool_call><|im_end|>"
        var toolOut = ""
        var j = toolStream.startIndex
        while j < toolStream.endIndex {
            let next = toolStream.index(j, offsetBy: 3, limitedBy: toolStream.endIndex) ?? toolStream.endIndex
            toolOut += toolGate.push(String(toolStream[j..<next]))
            j = next
        }
        toolOut += toolGate.finish(suppressFlush: true)
        XCTAssertTrue(toolGate.sawToolCallPrefix)
        XCTAssertEqual(toolOut, "<think>Need to read ticket.</think>\n")

        // 3. Orphan </think> (prompt-prefilled Qwen3.5/Qwen4) + bare JSON tool call fallback
        XCTAssertTrue(ThinkStreamFilter.promptPrefillsThink("<|im_start|>assistant\n<think>\n"))
        XCTAssertEqual(ThinkStreamFilter.stripThinkBlocks("Reasoning step.\n</think>\n\nFinal answer.<|im_end|>"), "Final answer.")

        let bare = "Reasoning.\n</think>\n{\"name\": \"desertant_tongue\", \"arguments\": {\"text\": \"Buon giorno!\"}}"
        let parsed = ServeToolCodec.parseToolCalls(from: bare, allowedToolNames: ["desertant_tongue"])
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls.first?.name, "desertant_tongue")
        XCTAssertEqual(parsed.content, "")

        // 4. Inkling native <|content_invoke_tool_json|> ("args") & Gemma 4 native <|tool_call>call:...
        let inklingNative = "<|message_model|><|content_thinking|>Call tongue.<|end_message|><|message_model|>desertant_tongue<|content_invoke_tool_json|>{\"name\":\"desertant_tongue\",\"args\":{\"text\":\"Guten Tag\"}}<|end_message|>"
        let parsedInkling = ServeToolCodec.parseToolCalls(from: inklingNative, allowedToolNames: ["desertant_tongue"])
        XCTAssertEqual(parsedInkling.toolCalls.count, 1)
        XCTAssertEqual(parsedInkling.toolCalls.first?.name, "desertant_tongue")
        XCTAssertEqual(parsedInkling.toolCalls.first?.argumentsJSONString, "{\"text\":\"Guten Tag\"}")

        let gemmaNative = "<|channel>thought\nRead file.<channel|><|tool_call>call:workspace_read_file{path:\"inbox/note.md\"}<tool_call|><turn|>"
        let parsedGemma = ServeToolCodec.parseToolCalls(from: gemmaNative, allowedToolNames: ["workspace_read_file"])
        XCTAssertEqual(parsedGemma.toolCalls.count, 1)
        XCTAssertEqual(parsedGemma.toolCalls.first?.name, "workspace_read_file")
        XCTAssertEqual(parsedGemma.toolCalls.first?.argumentsJSONString, "{\"path\":\"inbox/note.md\"}")

        // Gemma 4 native `<|"|>` string delimiters, nested objects, parallel calls, newline before `{`, and missing close tag.
        let gemmaDelimited = #"<|tool_call>call:identify_bird{color:<|"|>vibrant "blue" {bird}<|"|>,habitat:<|"|>forest<|"|>,meta:{count:2,tags:[<|"|>song<|"|>]}}<tool_call|><|tool_call>call:Movies_3_FindMovies"# + "\n" + #"{"genre":"Fantasy"}"#
        let parsedGemmaDelimited = ServeToolCodec.parseToolCalls(
            from: gemmaDelimited,
            allowedToolNames: ["identify_bird", "Movies_3_FindMovies"]
        )
        XCTAssertEqual(parsedGemmaDelimited.content, "")
        XCTAssertEqual(parsedGemmaDelimited.toolCalls.count, 2)
        XCTAssertEqual(parsedGemmaDelimited.toolCalls[0].name, "identify_bird")
        XCTAssertEqual(
            parsedGemmaDelimited.toolCalls[0].argumentsJSONString,
            #"{"color":"vibrant \"blue\" {bird}","habitat":"forest","meta":{"count":2,"tags":["song"]}}"#
        )
        XCTAssertEqual(parsedGemmaDelimited.toolCalls[1].name, "Movies_3_FindMovies")
        XCTAssertEqual(parsedGemmaDelimited.toolCalls[1].argumentsJSONString, #"{"genre":"Fantasy"}"#)

        // Nameless <tool_call> stays in content instead of disappearing into an empty reply.
        let nameless = #"<tool_call>{"a":3,"b":-11,"c":-4}</tool_call>"#
        let parsedNameless = ServeToolCodec.parseToolCalls(from: nameless, allowedToolNames: ["solve_quadratic"])
        XCTAssertTrue(parsedNameless.toolCalls.isEmpty)
        XCTAssertEqual(parsedNameless.content, nameless)

        // Flat top-level JSON arguments alongside "name" and "parameters" alias.
        let flatArgs = #"<tool_call>{"name":"calculate_tax","purchase_amount":999,"state":"CA"}</tool_call>"#
        let parsedFlat = ServeToolCodec.parseToolCalls(from: flatArgs, allowedToolNames: ["calculate_tax"])
        XCTAssertEqual(parsedFlat.toolCalls.count, 1)
        XCTAssertEqual(parsedFlat.toolCalls[0].argumentsJSONString, #"{"purchase_amount":999,"state":"CA"}"#)
        let paramsAlias = #"<tool_call>{"name":"calculate_tax","parameters":{"state":"NY"}}</tool_call>"#
        let parsedParams = ServeToolCodec.parseToolCalls(from: paramsAlias, allowedToolNames: ["calculate_tax"])
        XCTAssertEqual(parsedParams.toolCalls.count, 1)
        XCTAssertEqual(parsedParams.toolCalls[0].argumentsJSONString, #"{"state":"NY"}"#)

        // 5. A thinking milestone comes only from completed clauses, never a half-written fragment.
        let milestone = ChatChrome.extractThinkingMilestone(
            from: "The user asks how to improve this press release.\nNeed maybe mention factual consistency issues in the 9x and 20x benchmark claims."
        )
        XCTAssertEqual(milestone, "Factual consistency issues in the 9x and 20x benchmark claims")
        let clippedMilestone = ChatChrome.extractThinkingMilestone(
            from: "The user asks how to improve this press release.\nNeed maybe mention factual consistency issues in the 9x and 20x benchmark claims.",
            maxChars: 54
        )
        XCTAssertEqual(clippedMilestone, "Factual consistency issues in the 9x and 20x...")
        let midSentence = ChatChrome.extractThinkingMilestone(
            from: "Need maybe mention factual consistency issues in the 9x and 20x benchmark claims.\nLet me design a"
        )
        XCTAssertEqual(midSentence, "Factual consistency issues in the 9x and 20x benchmark claims")
        XCTAssertNil(ChatChrome.extractThinkingMilestone(from: "Let me design a"))
        XCTAssertEqual(ChatChrome.formatElapsed(14.24, final: false), "14s")
        XCTAssertEqual(ChatChrome.formatElapsed(14.24, final: true), "14.2s")
        XCTAssertEqual(ChatChrome.formatElapsed(65.8, final: false), "1m 05s")
        XCTAssertEqual(ChatChrome.formatElapsed(125.4, final: true), "2m 05s")

        // 6. Inkling's multi-round tool prompt: declarations, thinking, calls, and results, with no trailing newline.
        let inklingTools = [
            ServeToolDefinition(
                name: "desertant_tongue",
                description: "Detect language.",
                parameters: .object(["type": .string("object"), "properties": .object(["text": .object(["type": .string("string")])])])
            ),
        ]
        let inklingChat: [OpenAIFormat.ChatMessage] = [
            .init(role: "user", content: "Detect the language of 'Bonjour'."),
            .init(
                role: "assistant",
                content: "",
                reasoningContent: "Run desertant_tongue on Bonjour.",
                toolCalls: [
                    .init(id: "call_1", type: "function", function: .init(name: "desertant_tongue", arguments: "{\"text\":\"Bonjour\"}")),
                ]
            ),
            .init(role: "tool", content: "{\"language\":\"fr\"}", toolCallId: "call_1", name: nil),
        ]
        let inklingMsgs = OpenAIFormat.toLLMMessages(inklingChat, tools: nil, injectSystemTools: false)
        let renderedInkling = ServeToolCodec.renderInklingPrompt(messages: inklingMsgs, tools: inklingTools, toolChoice: "auto")
        XCTAssertTrue(renderedInkling.hasPrefix("<|message_system|>tool_declare<|content_xml|>["))
        XCTAssertTrue(renderedInkling.contains("<|message_system|><|content_text|>Thinking effort level: 0.9<|end_message|>"))
        XCTAssertTrue(renderedInkling.contains("<|message_model|><|content_thinking|>Run desertant_tongue on Bonjour.<|end_message|>"))
        XCTAssertTrue(renderedInkling.contains("<|message_model|>desertant_tongue<|content_invoke_tool_json|>{\"name\":\"desertant_tongue\",\"args\":{\"text\":\"Bonjour\"}}<|end_message|><|content_model_end_sampling|>"))
        XCTAssertTrue(renderedInkling.contains("<|message_tool|>desertant_tongue<|content_text|>{\"language\":\"fr\"}<|end_message|>"))
        XCTAssertTrue(renderedInkling.hasSuffix("<|end_message|>"))
        XCTAssertFalse(renderedInkling.hasSuffix("\n"))

        // 7. Both uncapped and oversized explicit max_tokens clamp to the context left, less 16 tokens of speculative headroom.
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: 32_000, sessionContextLength: 32_768, promptTokens: 1_153),
            31_599
        )
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 32_768, promptTokens: 1_153),
            31_599
        )

        // 8. Multi-turn overflow auto-compaction preserves system prompt + newest turns within budget
        var overflowMsgs: [LLMMessage] = [.system("System rules")]
        for turn in 1...30 {
            overflowMsgs.append(.user("User turn \(turn) with some extra text"))
            overflowMsgs.append(.assistant("Assistant turn \(turn) reply text"))
        }
        overflowMsgs.append(.user("Final question 31"))
        let fitted = LLMRuntime.fitMessagesToPromptBudget(messages: overflowMsgs, maxPromptTokens: 60) { msgs in
            Array(repeating: 1, count: msgs.reduce(0) { $0 + $1.content.split(separator: " ").count + 2 })
        }
        XCTAssertLessThanOrEqual(fitted.tokens.count, 60)
        XCTAssertEqual(fitted.messages.first?.role, .system)
        XCTAssertEqual(fitted.messages.last?.content, "Final question 31")

        // 9. Gemma 4 parser adversarial edge cases: streaming unparsed holdback, prose JSON isolation,
        // mixed native + XML parallel calls, and Gemma 4 framing token stripping.
        var streamGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        let streamedPrefix = streamGate.push("<tool_call>{\"a\":3}</tool_call>")
        XCTAssertEqual(streamedPrefix, "")
        XCTAssertEqual(streamGate.finish(suppressFlush: false), "<tool_call>{\"a\":3}</tool_call>")

        let proseJSON = """
        {"name": "calculate_tax", "description": "Example schema in prose"}
        """
        let proseParsed = ServeToolCodec.parseToolCalls(from: proseJSON, allowedToolNames: ["calculate_tax"])
        XCTAssertTrue(proseParsed.toolCalls.isEmpty)

        let mixedParallel = """
        <|tool_call>call:get_weather{city:<|"|>Paris<|"|>}<tool_call|>
        <tool_call>
        {"name": "get_weather", "arguments": {"city": "Tokyo"}}
        </tool_call><|tool_response>
        """
        let mixedParsed = ServeToolCodec.parseToolCalls(from: mixedParallel, allowedToolNames: ["get_weather"])
        XCTAssertEqual(mixedParsed.toolCalls.count, 2)
        XCTAssertEqual(mixedParsed.content, "")
    }

    func testWebChatSlashCommandsAndCleanApprovalPane() {
        let html = ServeUI.html(
            activeModelID: "qwen3.5-4b",
            displayName: "Qwen3.5 4B",
            edition: "Silver",
            hardware: "Apple M6",
            isDiffusion: false
        )
        let appJS = String(decoding: ServeUI.asset(at: "js/app.js")?.data ?? Data(), as: UTF8.self)
        let manifestCSS = String(decoding: ServeUI.asset(at: "chat.css")?.data ?? Data(), as: UTF8.self)
        let filesCSS = String(decoding: ServeUI.asset(at: "css/files.css")?.data ?? Data(), as: UTF8.self)

        // Slash command autocomplete popover + command dispatcher
        XCTAssertTrue(html.contains("id=\"slash-popover\""))
        XCTAssertTrue(appJS.contains("SLASH_COMMANDS"))
        XCTAssertTrue(appJS.contains("tryHandleSlashInput"))
        XCTAssertTrue(appJS.contains("\"/edition\""))
        XCTAssertTrue(appJS.contains("\"/agents\""))
        XCTAssertTrue(appJS.contains("\"/help\""))

        // Modular CSS manifest is inlined into a single cached /assets/chat.css response with an ETag
        let chatAsset = try? XCTUnwrap(ServeUI.asset(at: "chat.css"))
        XCTAssertNotNil(chatAsset)
        XCTAssertFalse(chatAsset?.etag.isEmpty ?? true)
        XCTAssertFalse(manifestCSS.contains("@import url("), "Served chat.css should inline all CSS @import modules")
        XCTAssertTrue(manifestCSS.contains("/* @inlined /assets/css/files.css */"))
        XCTAssertTrue(html.contains("rel=\"modulepreload\""))
        XCTAssertTrue(html.contains("class=\"ws-pane-head-top\""))
        XCTAssertTrue(html.contains("id=\"ws-pane-head-bar\""))
        XCTAssertTrue(filesCSS.contains(".ws-pane-head-top"))
        XCTAssertTrue(filesCSS.contains(".ws-pane-head-bar"))
        if let start = filesCSS.range(of: ".ws-approval-banner {"),
           let end = filesCSS[start.upperBound...].range(of: "}") {
            let block = String(filesCSS[start.lowerBound..<end.upperBound])
            XCTAssertTrue(block.contains("background: var(--chat-pane-head-bg);"))
            XCTAssertFalse(block.contains("--chat-warn"))
        } else {
            XCTFail("Missing .ws-approval-banner rule in css/files.css")
        }
    }

    func testWebChatConversationPolishAssets() {
        let appJS = String(decoding: ServeUI.asset(at: "js/app.js")?.data ?? Data(), as: UTF8.self)
        let mdJS = String(decoding: ServeUI.asset(at: "js/markdown.js")?.data ?? Data(), as: UTF8.self)
        let toolsJS = String(decoding: ServeUI.asset(at: "js/tools.js")?.data ?? Data(), as: UTF8.self)
        let compactionJS = String(decoding: ServeUI.asset(at: "js/compaction.js")?.data ?? Data(), as: UTF8.self)
        let stepsCSS = String(decoding: ServeUI.asset(at: "css/steps.css")?.data ?? Data(), as: UTF8.self)
        let mdCSS = String(decoding: ServeUI.asset(at: "css/markdown.css")?.data ?? Data(), as: UTF8.self)

        // 1. Folded plain-language steps summary + inline diff
        XCTAssertTrue(toolsJS.contains("export function summarizeToolSteps"))
        XCTAssertTrue(toolsJS.contains("export function describeToolStep"))
        XCTAssertTrue(toolsJS.contains("export function buildCompactDiff"))
        XCTAssertTrue(appJS.contains("steps-group"))
        XCTAssertTrue(appJS.contains("steps-summary"))
        XCTAssertTrue(stepsCSS.contains(".steps-group"))
        XCTAssertTrue(stepsCSS.contains(".steps-summary"))

        // 2 & 3. Thought duration + live working line with animated dots, clock, tokens, steps, and thought line
        XCTAssertTrue(appJS.contains("Thought for "))
        XCTAssertTrue(appJS.contains("turn-status-dots"))
        XCTAssertTrue(appJS.contains("turn-status-note"))
        XCTAssertTrue(appJS.contains("warming_model"))
        XCTAssertTrue(stepsCSS.contains("@keyframes turn-dots-pulse"))
        XCTAssertTrue(appJS.contains("turn-status-clock"))
        XCTAssertTrue(appJS.contains("turn-status-tokens"))
        XCTAssertTrue(appJS.contains("turn-status-steps"))
        XCTAssertFalse(appJS.contains("quiet for "))
        XCTAssertTrue(appJS.contains("turn-status-thought"))
        XCTAssertTrue(mdJS.contains("export function extractLatestThoughtLine"))

        // 4. Links wrapped in code (inline and fenced URL-only blocks)
        XCTAssertTrue(mdJS.contains("export function extractSoleWebURL"))
        XCTAssertTrue(mdJS.contains("md-code-link"))
        XCTAssertTrue(mdJS.contains("md-url-list"))
        XCTAssertTrue(mdCSS.contains(".md a.md-code-link"))
        XCTAssertTrue(mdCSS.contains(".md ul.md-url-list"))

        // 5. Tap code block or block quote to copy
        XCTAssertTrue(mdJS.contains("data-tap-copy=\"code\""))
        XCTAssertTrue(mdJS.contains("data-tap-copy=\"quote\""))
        XCTAssertTrue(appJS.contains("closest(\"[data-tap-copy]\")"))
        XCTAssertTrue(appJS.contains("flashCopiedBlock"))
        XCTAssertTrue(mdCSS.contains("blockquote[data-tap-copy=\"quote\"][data-copied=\"true\"]"))

        // 6. Top approval banner in file pane + synced inline approval card in chat
        let html = ServeUI.html(
            activeModelID: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "Silver",
            hardware: "Apple M6",
            isDiffusion: false
        )
        let bannerPos = html.range(of: "id=\"ws-approval-banner\"")?.lowerBound
        let bodyPos = html.range(of: "id=\"ws-pane-body\"")?.lowerBound
        XCTAssertNotNil(bannerPos)
        XCTAssertNotNil(bodyPos)
        if let bannerPos, let bodyPos {
            XCTAssertLessThan(bannerPos, bodyPos, "Approval banner should sit above the diff body")
        }
        XCTAssertTrue(appJS.contains("mountInlinePlanApproval"))
        XCTAssertTrue(appJS.contains("resolvePendingPlan"))
        XCTAssertTrue(stepsCSS.contains(".inline-approval-card"))

        // 7. Auto-compaction + manual /compact + collapsible compaction card
        XCTAssertTrue(appJS.contains("compactWebConversation"))
        XCTAssertTrue(appJS.contains("\"/compact\""))
        XCTAssertTrue(compactionJS.contains("compaction-card"))
        XCTAssertTrue(stepsCSS.contains(".compaction-card"))
    }
}
