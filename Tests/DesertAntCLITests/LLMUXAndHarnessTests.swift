import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class LLMUXAndHarnessTests: XCTestCase {
    func testFuzzyModelSuggestions() {
        let qwenSuggestions = LLMCatalog.suggestMatches(for: "qwen4-35")
        XCTAssertEqual(qwenSuggestions.first?.id, "qwen4-35b-a3b")

        let gemmaSuggestions = LLMCatalog.suggestMatches(for: "gema4-e4")
        XCTAssertTrue(gemmaSuggestions.contains { $0.id == "gemma-4-e4b" })

        let ministralSuggestions = LLMCatalog.suggestMatches(for: "minstral")
        XCTAssertEqual(ministralSuggestions.first?.id, "ministral-3-3b")

        let diffSuggestions = LLMCatalog.suggestMatches(for: "difusion-gema")
        XCTAssertEqual(diffSuggestions.first?.id, "diffusion-gemma-26b")

        let inklingSuggestions = LLMCatalog.suggestMatches(for: "inklin")
        XCTAssertEqual(inklingSuggestions.first?.id, "inkling-2-mini")
    }

    func testEffectiveMaxTokensClamping() {
        // Default is uncapped and fills the remaining context window (minus 16-token speculative headroom).
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 32768, promptTokens: 200),
            32552
        )
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 65536, promptTokens: 500),
            65020
        )
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 131072, promptTokens: 1000),
            130056
        )
        // Smaller context clamps to remaining budget (with 16-token speculative headroom).
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 4096, promptTokens: 1000),
            3080
        )
        // Explicit request within remaining context is respected verbatim; excess clamps to remaining KV slots.
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: 512, sessionContextLength: 4096, promptTokens: 1000),
            512
        )
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: 10000, sessionContextLength: 4096, promptTokens: 3000),
            1080
        )
        // Never drops below 256 floor on default budget when prompt exceeds context.
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 128, promptTokens: 500),
            256
        )
        // Unknown session context falls back cleanly when uncapped and honors explicit requests.
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: nil, sessionContextLength: 0, promptTokens: 0),
            LLMRuntime.defaultUnknownContextMaxTokens
        )
        XCTAssertEqual(
            LLMRuntime.effectiveMaxTokens(requested: 4096, sessionContextLength: 0, promptTokens: 0),
            4096
        )
    }

    func testDiffusionMaxTokensCanvasClamping() {
        // Uncapped diffusion request rounds down to whole canvases so `used + ceil(max/canvas)*canvas <= ctx`.
        let clamped64k = LLMRuntime.clampedDiffusionMaxTokens(
            requested: 65520,
            sessionContextLength: 65536,
            usedTokens: 100,
            canvasLength: 128
        )
        XCTAssertEqual(clamped64k, 65408)
        XCTAssertLessThanOrEqual(100 + ((clamped64k + 127) / 128) * 128, 65536)

        // Works across 64, 128, and 256 canvas lengths.
        let clamped256 = LLMRuntime.clampedDiffusionMaxTokens(
            requested: 131056,
            sessionContextLength: 131072,
            usedTokens: 300,
            canvasLength: 256
        )
        XCTAssertEqual(clamped256, 130560)
        XCTAssertLessThanOrEqual(300 + ((clamped256 + 255) / 256) * 256, 131072)

        // Explicit smaller request is preserved verbatim.
        XCTAssertEqual(
            LLMRuntime.clampedDiffusionMaxTokens(
                requested: 500,
                sessionContextLength: 65536,
                usedTokens: 100,
                canvasLength: 128
            ),
            500
        )
    }

    func testFailIfThinkingAteTheAnswerMessages() {
        let metrics = LLMGenerationMetrics(
            promptTokens: 50, generatedTokens: 4096, prefillSeconds: 0.1, decodeSeconds: 10.0,
            ttftMs: 100, promptTokPerSec: 500, decodeTokPerSec: 409.6, dirtyMemoryBytes: 0,
            stopped: false, speculative: false, backend: "Metal"
        )
        let result = LLMStreamResult(text: "<think>still reasoning without closing", metrics: metrics)

        XCTAssertThrowsError(try LLMRun.failIfThinkingAteTheAnswer(result, maxTokens: 4096, explicitCap: true)) { err in
            XCTAssertTrue("\(err)".contains("--max-tokens (it was 4096)"))
        }
        XCTAssertThrowsError(try LLMRun.failIfThinkingAteTheAnswer(result, maxTokens: 32752, explicitCap: false)) { err in
            XCTAssertTrue("\(err)".contains("filled the context window"))
            XCTAssertTrue("\(err)".contains("--context"))
        }
    }

    func testMarkdownStreamRendererFormatting() throws {
        let palette = Palette(enabled: true)
        var md = MarkdownStreamRenderer(enabled: true, palette: palette)
        let out = md.push("# Heading\n")
            + md.push("Use **bold** and `code` here.\n")
            + md.push("```swift\nlet x = 1\n```\n")
            + md.finish()
        XCTAssertTrue(out.contains("Heading"))
        XCTAssertTrue(out.contains("bold"))
        XCTAssertFalse(out.contains("**bold**"))
        XCTAssertTrue(out.contains("code"))
        XCTAssertTrue(out.contains("let x = 1"))

        var plain = MarkdownStreamRenderer(enabled: false, palette: Palette(enabled: false))
        let raw = "# Heading\n**bold** and `code`"
        XCTAssertEqual(plain.push(raw) + plain.finish(), raw)

        // Word-wraps long prose and preserves hanging indent on bullet lists while keeping code blocks verbatim.
        var wrapped = MarkdownStreamRenderer(enabled: true, palette: palette, indent: "  ", maxWidth: 44)
        let longProse = "This is a deliberately long sentence that should wrap cleanly inside forty four columns.\n"
            + "- A bullet point with enough words to wrap onto a second aligned line cleanly.\n"
            + "```swift\nlet longUnwrappedCodeLine = \"do not wrap code lines even past forty four chars\"\n```\n"
        let outWrapped = wrapped.push(longProse) + wrapped.finish()
        let lines = outWrapped.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        XCTAssertTrue(lines.contains { $0.contains("longUnwrappedCodeLine") && $0.contains("forty four chars") })
        let bulletIdx = try XCTUnwrap(lines.firstIndex { $0.contains("• ") })
        XCTAssertTrue(lines[bulletIdx + 1].hasPrefix("    "), "Wrapped bullet continuation should align under bullet text")

        XCTAssertEqual(ChatChrome.visibleLength("\u{1B}[1m\u{1B}[36mQwen3.5 4B\u{1B}[0m"), 10)
        XCTAssertEqual(ChatChrome.formatLatency(420), "420ms")
        XCTAssertEqual(ChatChrome.formatLatency(2698), "2.7s")
    }

    func testFileAttachmentsLoadingAndComposition() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-attach-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let swiftFile = tmp.appendingPathComponent("hello.swift")
        try "print(\"hi\")\n".write(to: swiftFile, atomically: true, encoding: .utf8)

        let attachments = try LLMFileAttachments.load(paths: [swiftFile.path])
        XCTAssertEqual(attachments.count, 1)
        XCTAssertFalse(attachments[0].truncated)
        let composed = LLMFileAttachments.composePrompt(userPrompt: "Explain this", files: attachments)
        XCTAssertTrue(composed.contains("<file path=\""))
        XCTAssertTrue(composed.contains("hello.swift"))
        XCTAssertTrue(composed.contains("print(\"hi\")"))
        XCTAssertTrue(composed.contains("</file>"))
        XCTAssertTrue(composed.contains("Explain this"))
    }

    func testServeToolCodecInjectionAndParsing() {
        let tools = [
            ServeToolDefinition(
                name: "read_file",
                description: "Read a file from disk",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["path": .object(["type": .string("string")])]),
                ])
            ),
            ServeToolDefinition(
                name: "run_shell",
                description: "Execute a command",
                parameters: nil
            ),
        ]

        let msgs: [LLMMessage] = [.system("You are a coding agent."), .user("Read main.swift")]
        let injected = ServeToolCodec.injectTools(into: msgs, tools: tools, toolChoice: "required")
        XCTAssertEqual(injected.count, 2)
        XCTAssertEqual(injected[0].role, .system)
        XCTAssertTrue(injected[0].content.contains("You are a coding agent."))
        XCTAssertTrue(injected[0].content.contains("read_file"))
        XCTAssertTrue(injected[0].content.contains("You MUST call at least one tool"))

        XCTAssertEqual(ServeToolCodec.injectTools(into: msgs, tools: tools, toolChoice: "none"), msgs)

        // Parse <tool_call> after <think> block.
        let raw = """
        <think>Need to inspect main.swift</think>
        Checking the file now.
        <tool_call>
        {"name": "read_file", "arguments": {"path": "Sources/main.swift"}}
        </tool_call>
        """
        let parsed = ServeToolCodec.parseToolCalls(from: raw, allowedToolNames: ["read_file", "run_shell"])
        XCTAssertEqual(parsed.content, "Checking the file now.")
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls[0].name, "read_file")
        XCTAssertEqual(parsed.toolCalls[0].argumentsJSONString, #"{"path":"Sources/main.swift"}"#)

        // Mistral [TOOL_CALLS] syntax.
        let mistral = #"[TOOL_CALLS] [{"name": "run_shell", "arguments": {"cmd": "swift test"}}]"#
        let parsedMistral = ServeToolCodec.parseToolCalls(from: mistral, allowedToolNames: ["run_shell"])
        XCTAssertEqual(parsedMistral.toolCalls.count, 1)
        XCTAssertEqual(parsedMistral.toolCalls[0].name, "run_shell")

        // Unknown tool rejected when allowedToolNames is set.
        let bad = #"<tool_call>{"name": "delete_all", "arguments": {}}</tool_call>"#
        let parsedBad = ServeToolCodec.parseToolCalls(from: bad, allowedToolNames: ["read_file"])
        XCTAssertTrue(parsedBad.toolCalls.isEmpty)
    }

    func testOpenAIAndAnthropicToolRoundTrip() throws {
        // OpenAI request with tools + tool response history
        let oaPayload = """
        {
          "model": "qwen4-35b-a3b",
          "tools": [
            {
              "type": "function",
              "function": {
                "name": "bash",
                "description": "Run a shell command",
                "parameters": {"type": "object", "properties": {"cmd": {"type": "string"}}}
              }
            }
          ],
          "tool_choice": "auto",
          "messages": [
            {"role": "user", "content": "Run tests"},
            {
              "role": "assistant",
              "content": "",
              "tool_calls": [
                {"id": "call_1", "type": "function", "function": {"name": "bash", "arguments": "{\\"cmd\\":\\"swift test\\"}"}}
              ]
            },
            {"role": "tool", "tool_call_id": "call_1", "name": "bash", "content": "All 10 tests passed."}
          ]
        }
        """.data(using: .utf8)!

        let oaReq = try OpenAIFormat.parseChatRequest(oaPayload)
        XCTAssertEqual(oaReq.tools?.count, 1)
        XCTAssertEqual(oaReq.toolChoice, "auto")
        XCTAssertNil(oaReq.requestedMaxTokens)
        XCTAssertEqual(oaReq.effectiveMaxTokens(contextWindow: 32768, promptTokens: 200), 32552)
        let oaMsgs = OpenAIFormat.toLLMMessages(oaReq.messages, tools: oaReq.tools, toolChoice: oaReq.toolChoice)
        XCTAssertEqual(oaMsgs[0].role, .system)
        XCTAssertTrue(oaMsgs[0].content.contains("bash"))
        XCTAssertTrue(oaMsgs[2].content.contains("<tool_call>"))
        XCTAssertTrue(oaMsgs[3].content.contains("<tool_response"))

        let metrics = LLMGenerationMetrics(
            promptTokens: 40, generatedTokens: 18, prefillSeconds: 0.05, decodeSeconds: 0.1,
            ttftMs: 50, promptTokPerSec: 800, decodeTokPerSec: 180, dirtyMemoryBytes: 512 * 1_048_576,
            stopped: true, speculative: true, backend: "Metal"
        )
        let call = ParsedToolCall(id: "call_abc", name: "bash", arguments: .object(["cmd": .string("ls")]))
        let oaResp = OpenAIFormat.encodeCompletion(
            id: "chatcmpl-1", created: 1_700_000_000, model: "qwen4-35b-a3b",
            content: "", metrics: metrics, toolCalls: [call]
        )
        let oaJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: oaResp) as? [String: Any])
        let choice = try XCTUnwrap((oaJSON["choices"] as? [[String: Any]])?.first)
        XCTAssertEqual(choice["finish_reason"] as? String, "tool_calls")
        let msgObj = try XCTUnwrap(choice["message"] as? [String: Any])
        let respCalls = try XCTUnwrap(msgObj["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(respCalls.count, 1)

        // Models list metadata + Ollama tags
        let modelsData = OpenAIFormat.encodeModelsList(
            activeModelID: "qwen4-35b-a3b", activeEdition: .desertAntSilver, created: 1_700_000_000, contextWindow: 32768
        )
        let modelsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: modelsData) as? [String: Any])
        let firstModel = try XCTUnwrap((modelsJSON["data"] as? [[String: Any]])?.first)
        XCTAssertEqual(firstModel["context_window"] as? Int, 32768)
        XCTAssertEqual(firstModel["max_model_len"] as? Int, 32768)
        XCTAssertEqual((firstModel["meta"] as? [String: Any])?["n_ctx"] as? Int, 32768)
        XCTAssertEqual(firstModel["max_tokens"] as? Int, 32752)

        // Zero context window is omitted rather than emitted as max_model_len: 0.
        let zeroCtxData = OpenAIFormat.encodeModelsList(
            activeModelID: "qwen4-35b-a3b", activeEdition: .desertAntSilver, created: 1_700_000_000, contextWindow: 0
        )
        let zeroCtxJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: zeroCtxData) as? [String: Any])
        let zeroModel = try XCTUnwrap((zeroCtxJSON["data"] as? [[String: Any]])?.first)
        XCTAssertNil(zeroModel["max_model_len"])
        XCTAssertNil(zeroModel["meta"])

        // Benchmark harness OpenAI fields: ignore_eos, min_tokens, draft counts, cached_tokens, RSS, TTFT prefill fallback
        let benchReqPayload = """
        {
          "model": "qwen4-35b-a3b",
          "messages": [{"role": "user", "content": "Write 64 tokens"}],
          "max_tokens": 64,
          "min_tokens": 32,
          "ignore_eos": true,
          "tools": [{"type": "function", "function": {"name": "read", "description": "Read", "parameters": {"type": "object"}}}]
        }
        """.data(using: .utf8)!
        let benchReq = try OpenAIFormat.parseChatRequest(benchReqPayload)
        XCTAssertEqual(benchReq.ignoreEOS, true)
        XCTAssertEqual(benchReq.minTokens, 32)
        XCTAssertEqual(benchReq.tools?.count, 1)

        let nativeStops: Set<Int> = [151645, 151643]
        XCTAssertFalse(ServeEngine.shouldStopOnNativeToken(token: 151645, emittedCount: 10, nativeStops: nativeStops, ignoreEOS: true, minTokens: 0))
        XCTAssertFalse(ServeEngine.shouldStopOnNativeToken(token: 151645, emittedCount: 32, nativeStops: nativeStops, ignoreEOS: false, minTokens: 32))
        XCTAssertTrue(ServeEngine.shouldStopOnNativeToken(token: 151645, emittedCount: 33, nativeStops: nativeStops, ignoreEOS: false, minTokens: 32))
        XCTAssertFalse(ServeEngine.shouldStopOnNativeToken(token: 42, emittedCount: 33, nativeStops: nativeStops, ignoreEOS: false, minTokens: 32))

        let fallbackPrefill = ServeEngine.effectivePromptTokPerSec(
            evaluatedPromptTokens: 250, systemPrefillSeconds: 0, genPrefillSeconds: 0, firstTokenSeconds: 0.05
        )
        XCTAssertEqual(fallbackPrefill.totalPrefillSeconds, 0.05, accuracy: 1e-6)
        XCTAssertEqual(fallbackPrefill.promptTokPerSec, 5000.0, accuracy: 0.01)

        let combinedPrefill = ServeEngine.effectivePromptTokPerSec(
            evaluatedPromptTokens: 600, systemPrefillSeconds: 0.02, genPrefillSeconds: 0, firstTokenSeconds: 0.10
        )
        XCTAssertEqual(combinedPrefill.totalPrefillSeconds, 0.12, accuracy: 1e-6)
        XCTAssertEqual(combinedPrefill.promptTokPerSec, 5000.0, accuracy: 0.01)

        let subMsPrefill = ServeEngine.effectivePromptTokPerSec(
            evaluatedPromptTokens: 16, systemPrefillSeconds: 0, genPrefillSeconds: 0.0004, firstTokenSeconds: 0.0004
        )
        XCTAssertEqual(subMsPrefill.promptTokPerSec, 40000.0, accuracy: 0.1)

        let draftedMetrics = LLMGenerationMetrics(
            promptTokens: 300,
            generatedTokens: 128,
            prefillSeconds: 0.03,
            decodeSeconds: 0.2,
            ttftMs: 30,
            promptTokPerSec: 10_000,
            decodeTokPerSec: 640,
            dirtyMemoryBytes: 1_500_000_000,
            rssMemoryBytes: 28_000_000_000,
            cachedPromptTokens: 180,
            draftedTokens: 96,
            acceptedDraftTokens: 74,
            stopped: true,
            speculative: true,
            backend: "CUDA"
        )
        let draftedData = OpenAIFormat.encodeCompletion(
            id: "chatcmpl-bench", created: 1_700_000_000, model: "qwen4-35b-a3b",
            content: "done", reasoningContent: nil, metrics: draftedMetrics
        )
        let draftedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: draftedData) as? [String: Any])
        let draftedUsage = try XCTUnwrap(draftedJSON["usage"] as? [String: Any])
        XCTAssertEqual((draftedUsage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int, 180)
        let draftedTimings = try XCTUnwrap(draftedJSON["timings"] as? [String: Any])
        XCTAssertEqual(draftedTimings["draft_n"] as? Int, 96)
        XCTAssertEqual(draftedTimings["draft_n_accepted"] as? Int, 74)
        XCTAssertEqual(draftedTimings["dirty_memory_bytes"] as? UInt64, 1_500_000_000)
        XCTAssertEqual(draftedTimings["rss_memory_bytes"] as? UInt64, 28_000_000_000)

        let plainData = OpenAIFormat.encodeCompletion(
            id: "chatcmpl-plain", created: 1_700_000_000, model: "qwen4-35b-a3b",
            content: "done", reasoningContent: nil, metrics: metrics
        )
        let plainJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: plainData) as? [String: Any])
        let plainTimings = try XCTUnwrap(plainJSON["timings"] as? [String: Any])
        XCTAssertNil(plainTimings["draft_n"])
        XCTAssertNil(plainTimings["draft_n_accepted"])
        XCTAssertNil(plainTimings["rss_memory_bytes"])

        let tagsData = OpenAIFormat.encodeOllamaTags(activeModelID: "qwen4-35b-a3b", activeEdition: .desertAntSilver)
        let tagsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: tagsData) as? [String: Any])
        let tagsModels = try XCTUnwrap(tagsJSON["models"] as? [[String: Any]])
        XCTAssertEqual(tagsModels.first?["name"] as? String, "qwen4-35b-a3b")

        // Anthropic request with tools + tool_use/tool_result blocks
        let antPayload = """
        {
          "model": "claude-sonnet-4-5",
          "tools": [
            {"name": "read", "description": "Read a file", "input_schema": {"type": "object"}}
          ],
          "messages": [
            {"role": "user", "content": "Open README"},
            {"role": "assistant", "content": [{"type": "tool_use", "id": "toolu_1", "name": "read", "input": {"path": "README.md"}}]},
            {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_1", "content": "# Hello"}]}
          ]
        }
        """.data(using: .utf8)!
        let antReq = try AnthropicFormat.parseMessagesRequest(antPayload)
        XCTAssertEqual(antReq.tools?.count, 1)
        let antMsgs = AnthropicFormat.toLLMMessages(antReq)
        XCTAssertEqual(antMsgs[0].role, .system)
        XCTAssertTrue(antMsgs[0].content.contains("read"))
        XCTAssertTrue(antMsgs[2].content.contains("<tool_call>"))
        XCTAssertTrue(antMsgs[3].content.contains("<tool_response"))

        let antCall = ParsedToolCall(id: "toolu_xyz", name: "read", arguments: .object(["path": .string("README.md")]))
        let antResp = AnthropicFormat.encodeMessage(
            id: "msg_1", model: "claude-sonnet-4-5", content: "", metrics: metrics, toolCalls: [antCall]
        )
        let antJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: antResp) as? [String: Any])
        XCTAssertEqual(antJSON["stop_reason"] as? String, "tool_use")
        let blocks = try XCTUnwrap(antJSON["content"] as? [[String: Any]])
        XCTAssertEqual(blocks.first?["type"] as? String, "tool_use")
        XCTAssertEqual(blocks.first?["name"] as? String, "read")

        let tuStart = AnthropicFormat.encodeToolUseBlockStart(index: 0, id: "toolu_xyz", name: "read")
        XCTAssertTrue(tuStart.contains("\"tool_use\""))
        let tuDelta = AnthropicFormat.encodeInputJSONDelta("{\"path\":\"README.md\"}", index: 0)
        XCTAssertTrue(tuDelta.contains("\"input_json_delta\""))
    }

    func testHarnessConfigurePiMergesAndPreservesExistingProviders() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-pi-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let modelsPath = tmp.appendingPathComponent("models.json").path
        let existing = """
        {
          "providers": {
            "custom-other": {
              "baseUrl": "http://localhost:9999/v1",
              "apiKey": "secret"
            }
          }
        }
        """
        try existing.write(toFile: modelsPath, atomically: true, encoding: .utf8)

        let written = try HarnessConfig.configurePi(
            baseURL: "http://127.0.0.1:8080",
            activeModelID: "qwen4-35b-a3b",
            contextWindow: 32768,
            modelsFilePath: modelsPath
        )
        XCTAssertEqual(written, modelsPath)

        let data = try XCTUnwrap(FileManager.default.contents(atPath: modelsPath))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let providers = try XCTUnwrap(root["providers"] as? [String: Any])
        XCTAssertNotNil(providers["custom-other"], "Existing user providers must be preserved")
        let da = try XCTUnwrap(providers["desert-ant"] as? [String: Any])
        XCTAssertEqual(da["baseUrl"] as? String, "http://127.0.0.1:8080/v1")
        XCTAssertEqual(da["api"] as? String, "openai-completions")
        let models = try XCTUnwrap(da["models"] as? [[String: Any]])
        XCTAssertEqual(models.first?["id"] as? String, "qwen4-35b-a3b")
        XCTAssertEqual(models.first?["contextWindow"] as? Int, 32768)
        XCTAssertEqual(models.first?["maxTokens"] as? Int, 32752)
    }

    func testHarnessDefaultGooseProviderPathsAcrossPlatforms() {
        XCTAssertEqual(
            HarnessConfig.defaultGooseProviderPath(env: [:], homeDirectory: "/Users/alice", isWindows: false),
            "/Users/alice/.config/goose/custom_providers/desert-ant.json"
        )
        XCTAssertEqual(
            HarnessConfig.defaultGooseProviderPath(
                env: ["XDG_CONFIG_HOME": "/tmp/xdg-cfg"],
                homeDirectory: "/home/alice",
                isWindows: false
            ),
            "/tmp/xdg-cfg/goose/custom_providers/desert-ant.json"
        )
        XCTAssertEqual(
            HarnessConfig.defaultGooseProviderPath(
                env: ["GOOSE_PATH_ROOT": "/tmp/goose-root"],
                homeDirectory: "/Users/alice",
                isWindows: false
            ),
            "/tmp/goose-root/config/custom_providers/desert-ant.json"
        )
        XCTAssertEqual(
            HarnessConfig.defaultGooseProviderPath(
                env: ["APPDATA": #"C:\Users\alice\AppData\Roaming"#],
                homeDirectory: #"C:\Users\alice"#,
                isWindows: true
            ),
            #"C:\Users\alice\AppData\Roaming\Block\goose\config\custom_providers\desert-ant.json"#
        )
        XCTAssertEqual(
            HarnessConfig.defaultGooseProviderPath(
                env: [:],
                homeDirectory: #"C:\Users\alice"#,
                isWindows: true
            ),
            #"C:\Users\alice\AppData\Roaming\Block\goose\config\custom_providers\desert-ant.json"#
        )
    }

    func testHarnessConfigureGooseSchemaPermissionsAndPreservesOtherProviders() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-goose-config-\(UUID().uuidString)")
        let providersDir = tmp.appendingPathComponent("custom_providers", isDirectory: true)
        try FileManager.default.createDirectory(at: providersDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let otherPath = providersDir.appendingPathComponent("other-provider.json")
        let otherOriginal = #"{"name":"other","engine":"openai","base_url":"https://other.example/v1/chat/completions"}"#
        try otherOriginal.write(to: otherPath, atomically: true, encoding: .utf8)

        let goosePath = providersDir.appendingPathComponent("desert-ant.json").path
        try #"{"timeout_seconds":300}"#.write(toFile: goosePath, atomically: true, encoding: .utf8)

        let written = try HarnessConfig.configureGoose(
            baseURL: "http://127.0.0.1:11437/",
            activeModelID: "qwen4-35b-a3b",
            contextWindow: 131_072,
            providerFilePath: goosePath
        )
        XCTAssertEqual(written, goosePath)

        // Sibling provider files must stay untouched.
        XCTAssertEqual(try String(contentsOf: otherPath, encoding: .utf8), otherOriginal)

        let data = try XCTUnwrap(FileManager.default.contents(atPath: goosePath))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["name"] as? String, "desert-ant")
        XCTAssertEqual(root["engine"] as? String, "openai")
        XCTAssertEqual(root["display_name"] as? String, "Desert Ant")
        XCTAssertEqual(root["api_key_env"] as? String, "")
        XCTAssertEqual(root["base_url"] as? String, "http://127.0.0.1:11437/v1/chat/completions")
        XCTAssertEqual(root["requires_auth"] as? Bool, false)
        XCTAssertEqual(root["dynamic_models"] as? Bool, true)
        XCTAssertEqual(root["supports_streaming"] as? Bool, true)
        XCTAssertEqual(root["skip_canonical_filtering"] as? Bool, true)
        XCTAssertEqual(root["timeout_seconds"] as? Int, 300, "Extra user fields in desert-ant.json should be preserved")

        let models = try XCTUnwrap(root["models"] as? [[String: Any]])
        XCTAssertEqual(models.first?["name"] as? String, "qwen4-35b-a3b")
        XCTAssertEqual(models.first?["context_limit"] as? Int, 131_072)

        #if !os(Windows)
        let attrs = try FileManager.default.attributesOfItem(atPath: goosePath)
        let mode = try XCTUnwrap(attrs[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o600)
        #endif
    }

    func testHarnessSyncLoopbackConfigsUpdatesOnlyLoopbackEntries() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-loopback-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let piPath = tmp.appendingPathComponent("models.json").path
        let goosePath = tmp.appendingPathComponent("desert-ant.json").path

        // Missing files are never created by loopback sync.
        XCTAssertEqual(
            HarnessConfig.syncLoopbackConfigs(
                baseURL: "http://127.0.0.1:11438",
                piModelsPath: piPath,
                gooseProviderPath: goosePath
            ),
            []
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: piPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: goosePath))

        // Populate local loopback entries plus another Pi provider and custom Goose field.
        let piInitial = """
        {
          "providers": {
            "other-local": {
              "baseUrl": "http://127.0.0.1:9999/v1",
              "apiKey": "keep"
            },
            "desert-ant": {
              "baseUrl": "http://127.0.0.1:11437/v1",
              "apiKey": "local",
              "api": "openai-completions",
              "models": [{"id": "qwen4-35b-a3b", "contextWindow": 65536}]
            }
          }
        }
        """
        let gooseInitial = """
        {
          "name": "desert-ant",
          "engine": "openai",
          "display_name": "Desert Ant",
          "base_url": "http://localhost:11437/v1/chat/completions",
          "requires_auth": false,
          "dynamic_models": true,
          "supports_streaming": true,
          "timeout_seconds": 180,
          "models": [{"name": "qwen4-35b-a3b", "context_limit": 65536}]
        }
        """
        try piInitial.write(toFile: piPath, atomically: true, encoding: .utf8)
        try gooseInitial.write(toFile: goosePath, atomically: true, encoding: .utf8)

        let updated = HarnessConfig.syncLoopbackConfigs(
            baseURL: "http://127.0.0.1:11438",
            piModelsPath: piPath,
            gooseProviderPath: goosePath,
            isServerAlive: { _ in false }
        )
        XCTAssertEqual(updated, ["Pi", "Goose"])

        let piRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: piPath))) as? [String: Any])
        let piProviders = try XCTUnwrap(piRoot["providers"] as? [String: Any])
        XCTAssertEqual((piProviders["other-local"] as? [String: Any])?["baseUrl"] as? String, "http://127.0.0.1:9999/v1")
        let piDA = try XCTUnwrap(piProviders["desert-ant"] as? [String: Any])
        XCTAssertEqual(piDA["baseUrl"] as? String, "http://127.0.0.1:11438/v1")
        XCTAssertEqual(((piDA["models"] as? [[String: Any]])?.first)?["id"] as? String, "qwen4-35b-a3b")

        let gooseRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: goosePath))) as? [String: Any])
        XCTAssertEqual(gooseRoot["base_url"] as? String, "http://127.0.0.1:11438/v1/chat/completions")
        XCTAssertEqual(gooseRoot["timeout_seconds"] as? Int, 180)
        XCTAssertEqual(((gooseRoot["models"] as? [[String: Any]])?.first)?["context_limit"] as? Int, 65536)

        // Running again on the same port is a no-op.
        XCTAssertEqual(
            HarnessConfig.syncLoopbackConfigs(
                baseURL: "http://127.0.0.1:11438",
                piModelsPath: piPath,
                gooseProviderPath: goosePath
            ),
            []
        )

        // Custom LAN and Tailscale URLs must never be overwritten.
        let piTailscale = """
        {
          "providers": {
            "desert-ant": {
              "baseUrl": "https://studio.tailnet.ts.net/v1",
              "apiKey": "local"
            }
          }
        }
        """
        let gooseLAN = """
        {
          "name": "desert-ant",
          "engine": "openai",
          "base_url": "http://192.168.1.42:11437/v1/chat/completions"
        }
        """
        try piTailscale.write(toFile: piPath, atomically: true, encoding: .utf8)
        try gooseLAN.write(toFile: goosePath, atomically: true, encoding: .utf8)

        XCTAssertEqual(
            HarnessConfig.syncLoopbackConfigs(
                baseURL: "http://127.0.0.1:11439",
                piModelsPath: piPath,
                gooseProviderPath: goosePath
            ),
            []
        )
        let piAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: piPath))) as? [String: Any])
        XCTAssertEqual(((piAfter["providers"] as? [String: Any])?["desert-ant"] as? [String: Any])?["baseUrl"] as? String, "https://studio.tailnet.ts.net/v1")
        let gooseAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: goosePath))) as? [String: Any])
        XCTAssertEqual(gooseAfter["base_url"] as? String, "http://192.168.1.42:11437/v1/chat/completions")

        // Loopback URL validation rejects remote, HTTPS, and lookalike DNS hosts.
        XCTAssertTrue(HarnessConfig.isLoopbackURL("http://127.0.0.1:11437"))
        XCTAssertTrue(HarnessConfig.isLoopbackURL("http://localhost:11437/v1"))
        XCTAssertTrue(HarnessConfig.isLoopbackURL("http://[::1]:11437/v1/chat/completions"))
        XCTAssertFalse(HarnessConfig.isLoopbackURL("https://studio.tailnet.ts.net"))
        XCTAssertFalse(HarnessConfig.isLoopbackURL("http://100.64.0.10:11437"))
        XCTAssertFalse(HarnessConfig.isLoopbackURL("http://192.168.1.42:11437"))
        XCTAssertFalse(HarnessConfig.isLoopbackURL("http://127.0.0.1.nip.io:11437"))
        XCTAssertFalse(HarnessConfig.isLoopbackURL("http://localhost.evil.example:11437"))
    }

    func testHarnessSyncLoopbackGatesAndLiveServerProtection() throws {
        // Auto-sync skips benchmark UI, explicit non-default ports without --configure-*, and non-loopback binds.
        XCTAssertFalse(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: false,
            initialView: "benchmark", portExplicit: false, boundPort: 11438,
            configurePi: false, configureGoose: false
        ))
        XCTAssertFalse(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: false,
            initialView: nil, portExplicit: true, boundPort: 11500,
            configurePi: false, configureGoose: false
        ))
        XCTAssertTrue(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: false,
            initialView: nil, portExplicit: true, boundPort: 11500,
            configurePi: true, configureGoose: false
        ))
        XCTAssertTrue(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: false,
            initialView: nil, portExplicit: true, boundPort: 11500,
            configurePi: false, configureGoose: true
        ))
        XCTAssertTrue(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: false,
            initialView: nil, portExplicit: false, boundPort: 11438,
            configurePi: false, configureGoose: false
        ))
        XCTAssertFalse(Serve.shouldAutoSyncLoopback(
            bindHost: "127.0.0.1", tailscale: false, tailscaleHTTPS: true,
            initialView: nil, portExplicit: false, boundPort: 11437,
            configurePi: false, configureGoose: false
        ))

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-live-sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let piPath = tmp.appendingPathComponent("models.json").path
        let goosePath = tmp.appendingPathComponent("desert-ant.json").path

        // Start a tiny local HTTP responder with X-Desert-Ant-Server: 1 on a free loopback port.
        try ServeSocket.startup()
        defer { ServeSocket.cleanup() }
        var listenerFD: ServeSocket.Handle? = nil
        var livePort: UInt16 = 0
        for candidate in UInt16(49_400)...UInt16(49_500) {
            if let fd = try? ServeSocket.openListening(host: "127.0.0.1", port: candidate) {
                listenerFD = fd
                livePort = candidate
                break
            }
        }
        let serverFD = try XCTUnwrap(listenerFD, "Expected a free loopback port for /health responder")
        let responderDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { responderDone.signal() }
            if let clientFD = ServeSocket.acceptClient(serverFD) {
                var reqBuf = [UInt8](repeating: 0, count: 1024)
                _ = ServeSocket.recvBytes(clientFD, into: &reqBuf)
                let reply = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nX-Desert-Ant-Server: 1\r\nContent-Length: 15\r\nConnection: close\r\n\r\n{\"status\":\"ok\"}".utf8)
                reply.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        _ = ServeSocket.sendBytes(clientFD, base: base, count: raw.count)
                    }
                }
                ServeSocket.close(clientFD)
            }
        }
        var serverClosed = false
        defer {
            if !serverClosed {
                ServeSocket.close(serverFD)
                _ = responderDone.wait(timeout: .now() + 1.0)
            }
        }

        let livePiURL = "http://127.0.0.1:\(livePort)/v1"
        let liveGooseURL = "http://127.0.0.1:\(livePort)/v1/chat/completions"
        try """
        {"providers":{"desert-ant":{"baseUrl":"\(livePiURL)","apiKey":"local"}}}
        """.write(toFile: piPath, atomically: true, encoding: .utf8)
        try """
        {"name":"desert-ant","engine":"openai","base_url":"\(liveGooseURL)"}
        """.write(toFile: goosePath, atomically: true, encoding: .utf8)

        // Because the previous Desert Ant server is still answering /health with X-Desert-Ant-Server: 1,
        // syncLoopbackConfigs must NOT hijack Pi or Goose.
        let skipped = HarnessConfig.syncLoopbackConfigs(
            baseURL: "http://127.0.0.1:\(livePort + 1)",
            piModelsPath: piPath,
            gooseProviderPath: goosePath
        )
        XCTAssertEqual(skipped, [])

        let piUnchanged = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: piPath))) as? [String: Any])
        XCTAssertEqual(((piUnchanged["providers"] as? [String: Any])?["desert-ant"] as? [String: Any])?["baseUrl"] as? String, livePiURL)
        let gooseUnchanged = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: URL(fileURLWithPath: goosePath))) as? [String: Any])
        XCTAssertEqual(gooseUnchanged["base_url"] as? String, liveGooseURL)

        // Once the previous server is dead, syncLoopbackConfigs refreshes both entries cleanly.
        ServeSocket.close(serverFD)
        serverClosed = true
        _ = responderDone.wait(timeout: .now() + 1.0)
        let refreshed = HarnessConfig.syncLoopbackConfigs(
            baseURL: "http://127.0.0.1:\(livePort + 1)",
            piModelsPath: piPath,
            gooseProviderPath: goosePath
        )
        XCTAssertEqual(refreshed, ["Pi", "Goose"])
    }

    func testWritePrivateAtomicallyAndSyncPreserveSymlinksAndSkipReadOnlyTargets() throws {
        #if !os(Windows)
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("da-symlink-test-\(UUID().uuidString)")
        let dotfilesDir = tmp.appendingPathComponent("dotfiles", isDirectory: true)
        let configDir = tmp.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: dotfilesDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }

        let realTarget = dotfilesDir.appendingPathComponent("desert-ant.json")
        try Data(#"{"name":"desert-ant","engine":"openai","base_url":"http://127.0.0.1:11437/v1/chat/completions"}"#.utf8)
            .write(to: realTarget)
        let symlinkURL = configDir.appendingPathComponent("desert-ant.json")
        try fm.createSymbolicLink(at: symlinkURL, withDestinationURL: realTarget)

        // Direct writePrivateAtomically must update the target with 0o600 and preserve the symlink.
        let payload = Data(#"{"name":"desert-ant","engine":"openai","base_url":"http://127.0.0.1:11438/v1/chat/completions"}"#.utf8)
        try HarnessConfig.writePrivateAtomically(payload, to: symlinkURL)

        let linkDest = try fm.destinationOfSymbolicLink(atPath: symlinkURL.path)
        XCTAssertEqual(URL(fileURLWithPath: linkDest).resolvingSymlinksInPath().path, realTarget.resolvingSymlinksInPath().path)
        XCTAssertEqual(try Data(contentsOf: realTarget), payload)
        let attrs = try fm.attributesOfItem(atPath: realTarget.path)
        let perms = try XCTUnwrap(attrs[.posixPermissions] as? Int)
        XCTAssertEqual(perms & 0o777, 0o600)

        // Auto-sync via symlink must also preserve the symlink for both Pi and Goose.
        let realPi = dotfilesDir.appendingPathComponent("models.json")
        try Data(#"{"providers":{"desert-ant":{"baseUrl":"http://127.0.0.1:11438/v1","apiKey":"local"}}}"#.utf8)
            .write(to: realPi)
        let piLink = configDir.appendingPathComponent("models.json")
        try fm.createSymbolicLink(at: piLink, withDestinationURL: realPi)

        let synced = HarnessConfig.syncLoopbackConfigs(
            baseURL: "http://127.0.0.1:11439",
            piModelsPath: piLink.path,
            gooseProviderPath: symlinkURL.path,
            isServerAlive: { _ in false }
        )
        XCTAssertEqual(synced, ["Pi", "Goose"])
        XCTAssertNoThrow(try fm.destinationOfSymbolicLink(atPath: piLink.path))
        XCTAssertNoThrow(try fm.destinationOfSymbolicLink(atPath: symlinkURL.path))
        let piAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: realPi)) as? [String: Any])
        XCTAssertEqual(((piAfter["providers"] as? [String: Any])?["desert-ant"] as? [String: Any])?["baseUrl"] as? String, "http://127.0.0.1:11439/v1")
        let gooseAfter = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: realTarget)) as? [String: Any])
        XCTAssertEqual(gooseAfter["base_url"] as? String, "http://127.0.0.1:11439/v1/chat/completions")

        // Read-only resolved target (e.g. Nix store) must be skipped quietly during auto-sync.
        // Root can write to any file, and the Linux build container runs as root.
        guard geteuid() != 0 else { return }
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: realTarget.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: realTarget.path) }
        let roSynced = HarnessConfig.syncLoopbackConfigs(
            baseURL: "http://127.0.0.1:11440",
            syncPi: false,
            syncGoose: true,
            gooseProviderPath: symlinkURL.path,
            isServerAlive: { _ in false }
        )
        XCTAssertEqual(roSynced, [])
        let gooseStill = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: realTarget)) as? [String: Any])
        XCTAssertEqual(gooseStill["base_url"] as? String, "http://127.0.0.1:11439/v1/chat/completions")
        #endif
    }

    func testBindWithFallbackFailsClosedWhenExplicitPortIsBusy() throws {
        try ServeSocket.startup()
        defer { ServeSocket.cleanup() }

        // Find two adjacent free loopback ports so the test does not depend on 11437 being free.
        var occupiedFD: ServeSocket.Handle? = nil
        var occupiedPort: UInt16 = 0
        for candidate in UInt16(49_200)...UInt16(49_300) {
            if let fd1 = try? ServeSocket.openListening(host: "127.0.0.1", port: candidate) {
                if let fd2 = try? ServeSocket.openListening(host: "127.0.0.1", port: candidate + 1) {
                    ServeSocket.close(fd2)
                    occupiedFD = fd1
                    occupiedPort = candidate
                    break
                }
                ServeSocket.close(fd1)
            }
        }
        let heldFD = try XCTUnwrap(occupiedFD, "Expected two adjacent free loopback test ports")
        defer { ServeSocket.close(heldFD) }

        let palette = Palette(enabled: false)
        // Explicit --port (allowFallback: false) must fail closed instead of moving ports.
        XCTAssertThrowsError(
            try Serve.bindWithFallback(
                host: "127.0.0.1",
                preferredPort: occupiedPort,
                allowFallback: false,
                quiet: true,
                palette: palette
            )
        ) { error in
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("\(occupiedPort)"), msg)
            XCTAssertTrue(msg.contains("pass another --port"), msg)
        }

        // Default port mode (allowFallback: true) moves cleanly to the next free port.
        let (fallbackFD, boundPort) = try Serve.bindWithFallback(
            host: "127.0.0.1",
            preferredPort: occupiedPort,
            allowFallback: true,
            quiet: true,
            palette: palette
        )
        defer { ServeSocket.close(fallbackFD) }
        XCTAssertEqual(boundPort, occupiedPort + 1)
    }

    func testInlineImageProtocolDetectionAndFormatting() {
        XCTAssertEqual(InlineImage.detectProtocol(env: ["TERM_PROGRAM": "ghostty"]), .kitty)
        XCTAssertEqual(InlineImage.detectProtocol(env: ["KITTY_WINDOW_ID": "1"]), .kitty)
        XCTAssertEqual(InlineImage.detectProtocol(env: ["TERM_PROGRAM": "iTerm.app"]), .iterm2)
        XCTAssertEqual(InlineImage.detectProtocol(env: ["TERM_PROGRAM": "WezTerm"]), .iterm2)
        XCTAssertEqual(InlineImage.detectProtocol(env: ["TERM_PROGRAM": "ghostty", "TMUX": "/tmp/tmux"]), .none)
        XCTAssertEqual(InlineImage.detectProtocol(env: ["TERM": "xterm-256color"]), .none)

        let kitty = InlineImage.formatKittyPayload(base64PNG: "AAAA", columns: 60)
        XCTAssertTrue(kitty.hasPrefix("\u{1B}_Ga=T,f=100,c=60,m=0;AAAA\u{1B}\\"))
        let iterm = InlineImage.formatITerm2Payload(base64PNG: "AAAA", byteCount: 3, columns: 60)
        XCTAssertTrue(iterm.hasPrefix("\u{1B}]1337;File=inline=1;size=3;width=60;preserveAspectRatio=1:AAAA\u{07}"))
    }

    func testMultiModelScorecardRendering() throws {
        let specs = LLMSystemSpecs.current()
        let r1 = Bench.Report(
            model: "qwen4-35b-a3b", displayName: "Qwen4 35B-A3B", edition: "Desert Ant Silver",
            backend: "Metal", hardware: "Apple M4 · 32GB", system: specs,
            weightPath: "/tmp/qwen4.antk", weightFileBytes: 15 * 1_073_741_824,
            promptTokens: 512, genTokens: 128, runs: 1, speculative: true,
            ppTokPerSec: 1200.0, tgTokPerSec: 145.5, ttftMs: 420.0,
            peakDirtyMemoryBytes: 512 * 1_048_576,
            tokensPerForward: nil, denoisingSteps: nil, canvasesCompleted: nil,
            samples: []
        )
        let r2 = Bench.Report(
            model: "gemma-4-e4b", displayName: "Gemma 4 E4B", edition: "Desert Ant Silver",
            backend: "Metal", hardware: "Apple M4 · 32GB", system: specs,
            weightPath: "/tmp/gemma4.antk", weightFileBytes: 4 * 1_073_741_824,
            promptTokens: 512, genTokens: 128, runs: 1, speculative: true,
            ppTokPerSec: 1850.0, tgTokPerSec: 112.0, ttftMs: 270.0,
            peakDirtyMemoryBytes: 380 * 1_048_576,
            tokensPerForward: nil, denoisingSteps: nil, canvasesCompleted: nil,
            samples: []
        )

        let svg = LLMBenchShare.renderMultiSVG(reports: [r1, r2])
        XCTAssertTrue(svg.contains("<svg"))
        XCTAssertTrue(svg.contains("Qwen4 35B-A3B"))
        XCTAssertTrue(svg.contains("Gemma 4 E4B"))
        XCTAssertTrue(svg.contains("145.5 tok/s"))

        let md = LLMBenchShare.renderMultiMarkdown(reports: [r1, r2], reproduceCmd: "da bench --all --share")
        XCTAssertTrue(md.contains("| **Qwen4 35B-A3B** |"))
        XCTAssertTrue(md.contains("| **Gemma 4 E4B** |"))

        #if os(macOS)
        let png = try LLMBenchShare.renderMultiPNG(reports: [r1, r2])
        XCTAssertGreaterThan(png.count, 10_000)
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        #endif
    }

    func testNewCLIFlagsParseCleanly() throws {
        let runCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["run", "qwen4", "Review", "-f", "a.swift", "-f", "b.md", "--no-live-canvas"]) as? Run
        )
        XCTAssertEqual(runCmd.file, ["a.swift", "b.md"])
        XCTAssertTrue(runCmd.noLiveCanvas)
        XCTAssertNil(runCmd.maxTokens)

        let chatCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["chat", "-f", "a.swift", "--no-live-canvas"]) as? Chat
        )
        XCTAssertEqual(chatCmd.file, ["a.swift"])
        XCTAssertTrue(chatCmd.noLiveCanvas)
        XCTAssertNil(chatCmd.maxTokens)

        let serveCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["serve", "--no-ui", "--configure-pi", "--configure-goose"]) as? Serve
        )
        XCTAssertNil(serveCmd.model)
        XCTAssertTrue(serveCmd.noUI)
        XCTAssertTrue(serveCmd.configurePi)
        XCTAssertTrue(serveCmd.configureGoose)

        let pullCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["pull"]) as? Pull
        )
        XCTAssertNil(pullCmd.model)

        let benchCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["bench", "--all", "--share"]) as? Bench
        )
        XCTAssertTrue(benchCmd.all)
        XCTAssertTrue(benchCmd.share)

        let mcpCmd = try XCTUnwrap(try DesertAnt.parseAsRoot(["mcp", "--model", "qwen4"]) as? MCPCommand)
        XCTAssertEqual(mcpCmd.model, "qwen4")

        let codeCmd = try XCTUnwrap(try DesertAnt.parseAsRoot(["code", "diffusion-gemma", "--lang", "swift", "--copy"]) as? CodeCommand)
        XCTAssertEqual(codeCmd.model, "diffusion-gemma")
        XCTAssertEqual(codeCmd.lang, .swift)
        XCTAssertTrue(codeCmd.copy)

        let demoCmd = try XCTUnwrap(try DesertAnt.parseAsRoot(["demo", "agent", "--model", "qwen3.5-4b"]) as? DemoCommand)
        XCTAssertEqual(demoCmd.kind, .agent)
        XCTAssertEqual(demoCmd.model, "qwen3.5-4b")

        let chatToolsCmd = try XCTUnwrap(try DesertAnt.parseAsRoot(["chat", "--tools", "--continue"]) as? Chat)
        XCTAssertTrue(chatToolsCmd.tools)
        XCTAssertTrue(chatToolsCmd.continueLatest)

        let runToolsCmd = try XCTUnwrap(try DesertAnt.parseAsRoot(["run", "qwen4", "hi", "--tools", "--json-schema", #"{"type":"object"}"#]) as? Run)
        XCTAssertTrue(runToolsCmd.tools)
        XCTAssertEqual(runToolsCmd.jsonSchema, #"{"type":"object"}"#)

        let skillsMCP = try XCTUnwrap(try DesertAnt.parseAsRoot(["skills", "claude", "--mcp"]) as? Skills)
        XCTAssertTrue(skillsMCP.mcp)
    }

    func testSpecialistToolRegistryDefinitionsAndResolution() {
        let defs = SpecialistToolRegistry.definitions()
        XCTAssertGreaterThanOrEqual(defs.count, 10)
        XCTAssertTrue(defs.contains { $0.name == "desertant_redact" })
        XCTAssertTrue(defs.contains { $0.name == "desertant_emo" })
        XCTAssertEqual(SpecialistToolRegistry.resolveSpecialistID(from: "desertant_redact"), "redact")
        XCTAssertEqual(SpecialistToolRegistry.resolveSpecialistID(from: "redact"), "redact")
        XCTAssertNil(SpecialistToolRegistry.resolveSpecialistID(from: "nonexistent_tool"))
    }

    func testMCPProtocolHandlerInitializeListAndModelsTool() async throws {
        let handler = MCPProtocolHandler()

        let rawInit = await handler.handle(line: #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        let initResp = try XCTUnwrap(rawInit)
        XCTAssertTrue(initResp.contains(MCPProtocolHandler.protocolVersion))
        XCTAssertTrue(initResp.contains("desert-ant"))

        let notifResp = await handler.handle(line: #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(notifResp)

        let rawList = await handler.handle(line: #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let listResp = try XCTUnwrap(rawList)
        XCTAssertTrue(listResp.contains("desertant_redact"))
        XCTAssertTrue(listResp.contains("desertant_models"))
        XCTAssertTrue(listResp.contains("desertant_llm"))

        let rawCall = await handler.handle(line: #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desertant_models","arguments":{}}}"#)
        let callResp = try XCTUnwrap(rawCall)
        XCTAssertTrue(callResp.contains("qwen4-35b-a3b"))
        XCTAssertTrue(callResp.contains("diffusion-gemma-26b"))
    }

    func testDiffusionCanvasMultiLineFormattingAndPresets() {
        XCTAssertEqual(DiffusionPreset.fast.canvasLength, 256)
        XCTAssertEqual(DiffusionPreset.balanced.canvasLength, 128)
        XCTAssertEqual(DiffusionPreset.quality.canvasLength, 64)

        let renderer = DiffusionCanvasRenderer(palette: Palette(enabled: false), maxWidth: 80, maxPreviewLines: 4)
        let ev1 = LLMDiffusionEvent(
            canvasIndex: 0, step: 3, maxSteps: 48,
            committedTokens: [1, 2, 3], committedText: "func binarySearch",
            draftTokens: [1, 2, 3, 4, 5], draftText: "func binarySearch<T: Comparable>(_ a: [T])",
            acceptedMask: [true, true, true, false, false],
            meanEntropy: 0.082, tokensAcceptedThisStep: 3, isFinalStep: false
        )
        let block = renderer.formatBlock(for: ev1)
        XCTAssertGreaterThanOrEqual(block.count, 2)
        XCTAssertTrue(block[0].contains("canvas 1"))
        XCTAssertTrue(block[0].contains("step 3/48"))
        XCTAssertTrue(block[0].contains("3/5 tok"))
        XCTAssertTrue(block.joined(separator: "\n").contains("func binarySearch"))

        // Leading Gemma 4 / DiffusionGemma thinking markers must be stripped from canvas 0.
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("thought\n| Feature | SQLite |", canvasIndex: 0),
            "| Feature | SQLite |"
        )
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("thought", canvasIndex: 0),
            ""
        )
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("<|channel>thought\nplan<channel|>\n| A | B |", canvasIndex: 0),
            "| A | B |"
        )
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("<|channel>thought\nstill drafting", canvasIndex: 0),
            ""
        )
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("<think>reasoning</think>\nAnswer", canvasIndex: 0),
            "Answer"
        )
        // Later canvases keep literal "thought\n" text untouched.
        XCTAssertEqual(
            DiffusionCanvasText.stripThinkingMarkers("thought\nmore text", canvasIndex: 1),
            "thought\nmore text"
        )
    }

    func testChatSessionStoreSaveListAndLatest() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-sessions-test-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: tmp) }

        let s1 = SavedChatSession(
            id: "sess1", modelID: "qwen4-35b-a3b", edition: "Desert Ant Silver",
            systemPrompt: "Be concise.",
            turns: [SavedChatTurn(user: "Hello", assistant: "Hi there.")],
            updatedAt: 1000
        )
        let s2 = SavedChatSession(
            id: "sess2", modelID: "diffusion-gemma-26b", edition: "Desert Ant Silver",
            systemPrompt: nil,
            turns: [SavedChatTurn(user: "Write quicksort", assistant: "func qs() {}")],
            updatedAt: 2000
        )
        ChatSessionStore.save(s1, directory: tmp)
        ChatSessionStore.save(s2, directory: tmp)

        let listed = ChatSessionStore.list(directory: tmp)
        XCTAssertEqual(listed.map(\.id), ["sess2", "sess1"])
        XCTAssertEqual(ChatSessionStore.latest(directory: tmp)?.id, "sess2")
        XCTAssertEqual(ChatSessionStore.latest(forModel: "qwen4-35b-a3b", directory: tmp)?.id, "sess1")
    }

    func testSDKCodeGeneratorForDiffusionAndSpecialists() throws {
        let diff = try XCTUnwrap(LLMCatalog.resolve("diffusion-gemma-26b"))
        let swiftDiff = SDKCodeGenerator.generateForLLM(entry: diff, language: .swift)
        XCTAssertTrue(swiftDiff.code.contains("LLMDiffusionOptions"))
        XCTAssertTrue(swiftDiff.code.contains("onDiffusionStep"))
        XCTAssertFalse(swiftDiff.code.contains(".."))

        let pyDiff = SDKCodeGenerator.generateForLLM(entry: diff, language: .python)
        XCTAssertTrue(pyDiff.code.contains("include_diffusion_steps"))

        // desert-ant-core 7.0.1: the plain preset loads Silver, `<name>Standard` the Standard file.
        XCTAssertTrue(swiftDiff.code.contains("LLM.load(.diffusionGemma26B)"))
        for entry in LLMCatalog.all {
            let symbol = try XCTUnwrap(entry.swiftDescriptorSymbol, entry.id)
            let silver = SDKCodeGenerator.generateForLLM(entry: entry, language: .swift)
            XCTAssertTrue(silver.code.contains("LLM.load(\(symbol))"), entry.id)
            let standard = SDKCodeGenerator.generateForLLM(entry: entry, edition: .desertAnt, language: .swift)
            XCTAssertTrue(standard.code.contains("LLM.load(\(symbol)Standard)"), entry.id)
            let curl = SDKCodeGenerator.generateForLLM(entry: entry, edition: .desertAnt, language: .curl)
            XCTAssertTrue(curl.install.contains("da serve \(entry.id) --standard"), entry.id)
        }
        let code = try XCTUnwrap(DesertAnt.parseAsRoot(["code", "qwen3.5-4b", "--standard"]) as? CodeCommand)
        XCTAssertTrue(code.standard)
        let codeEdition = try XCTUnwrap(DesertAnt.parseAsRoot(["code", "qwen3.5-4b", "--edition", "standard"]) as? CodeCommand)
        XCTAssertEqual(codeEdition.edition, .standard)
        let info = try XCTUnwrap(DesertAnt.parseAsRoot(["info", "qwen3.5-4b", "--standard"]) as? Info)
        XCTAssertTrue(info.standard)

        let redact = try XCTUnwrap(Manifest.shared.model("redact"))
        let swiftRedact = try SDKCodeGenerator.generateForSpecialist(meta: redact, language: .swift)
        XCTAssertTrue(swiftRedact.code.contains("Redact"))
    }

    func testSkillsRegisterMCPPreservesExistingServers() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-mcp-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mcpPath = tmp.appendingPathComponent(".mcp.json").path
        try #"{"mcpServers":{"other":{"command":"echo","args":["hi"]}}}"#.write(toFile: mcpPath, atomically: true, encoding: .utf8)

        let written = try Skills.registerMCPServer(global: false, customPath: mcpPath)
        XCTAssertEqual(written, mcpPath)
        let data = try XCTUnwrap(FileManager.default.contents(atPath: mcpPath))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let servers = try XCTUnwrap(root["mcpServers"] as? [String: Any])
        XCTAssertNotNil(servers["other"])
        let da = try XCTUnwrap(servers["desert-ant"] as? [String: Any])
        XCTAssertEqual(da["args"] as? [String], ["mcp"])
    }

    func testServeResponseFormatAndDiffusionRequestParsing() throws {
        let payload = """
        {
          "model": "diffusion-gemma-26b",
          "stream": true,
          "include_diffusion_steps": true,
          "diffusion": {"canvas_length": 128, "entropy_bound": 0.15, "max_steps": 32},
          "response_format": {"type": "json_object"},
          "messages": [{"role": "user", "content": "Return JSON"}]
        }
        """.data(using: .utf8)!
        let req = try OpenAIFormat.parseChatRequest(payload)
        XCTAssertEqual(req.includeDiffusionSteps, true)
        XCTAssertEqual(req.diffusion?.canvasLength, 128)
        XCTAssertEqual(req.diffusion?.maxSteps, 32)
        XCTAssertEqual(req.responseFormat?.type, "json_object")

        let msgs = OpenAIFormat.toLLMMessages(req.messages, responseFormat: req.responseFormat)
        XCTAssertEqual(msgs.first?.role, .system)
        XCTAssertTrue(msgs.first?.content.contains("valid JSON") == true)
    }

    func testResolveLocalModelFileAndDirectory() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-local-antk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let stdFile = tmp.appendingPathComponent("inkling-nl4.antk")
        let silverFile = tmp.appendingPathComponent("inkling-silver.antk")
        try Data("a".utf8).write(to: stdFile)
        try Data("b".utf8).write(to: silverFile)

        XCTAssertEqual(LLMRuntime.resolveLocalPath(stdFile.path), stdFile.path)
        XCTAssertEqual(LLMRuntime.resolveLocalPath(tmp.path), silverFile.path)
        XCTAssertTrue(LLMRun.shouldHandle(model: tmp.path, modelPath: nil))
    }

    func testTailscaleStatusParsingAndServeFlags() throws {
        let runningJSON = """
        {
          "BackendState": "Running",
          "TailscaleIPs": ["100.64.0.10", "fd7a:115c:a1e0::1"],
          "Self": {
            "HostName": "workstation",
            "DNSName": "workstation.tailnet.ts.net."
          }
        }
        """.data(using: .utf8)!
        let node = try TailscaleSupport.parseStatusJSON(runningJSON)
        XCTAssertEqual(node.ipv4, "100.64.0.10")
        XCTAssertEqual(node.dnsName, "workstation.tailnet.ts.net")
        XCTAssertEqual(node.preferredHost, "workstation.tailnet.ts.net")

        let stoppedJSON = #"{"BackendState":"Stopped","TailscaleIPs":[]}"#.data(using: .utf8)!
        XCTAssertThrowsError(try TailscaleSupport.parseStatusJSON(stoppedJSON))

        let serveTS = try XCTUnwrap(try DesertAnt.parseAsRoot(["serve", "qwen4", "--tailscale"]) as? Serve)
        XCTAssertTrue(serveTS.tailscale)
        XCTAssertFalse(serveTS.tailscaleHTTPS)

        let serveTSHTTPS = try XCTUnwrap(try DesertAnt.parseAsRoot(["serve", "qwen4", "--tailscale-https"]) as? Serve)
        XCTAssertTrue(serveTSHTTPS.tailscaleHTTPS)

        // Interactive Tailscale probe and SSH-aware exposure defaults
        let immediateProbe = TailscaleProbe(resolved: node)
        XCTAssertEqual(immediateProbe.result(maxWaitSeconds: 0), node)

        let asyncProbe = TailscaleProbe { node }
        XCTAssertEqual(asyncProbe.result(maxWaitSeconds: 1.0), node)

        let slowProbe = TailscaleProbe {
            Thread.sleep(forTimeInterval: 0.25)
            return node
        }
        XCTAssertNil(slowProbe.result(maxWaitSeconds: 0.02))

        // Local desk session defaults to loopback first; SSH session defaults to Tailscale HTTPS first.
        let localPlan = TailscaleSupport.exposureChoices(for: node, isSSH: false)
        XCTAssertEqual(localPlan.defaultIndex, 0)
        XCTAssertEqual(localPlan.choices.map(\.value), [.localOnly, .tailscaleHTTPS])

        let sshPlan = TailscaleSupport.exposureChoices(for: node, isSSH: true)
        XCTAssertEqual(sshPlan.defaultIndex, 0)
        XCTAssertEqual(sshPlan.choices.map(\.value), [.tailscaleHTTPS, .localOnly])

        // Without MagicDNS, Tailscale option falls back cleanly to plain tailnet HTTP (--tailscale).
        let ipOnlyNode = TailscaleNode(ipv4: "100.64.0.10", dnsName: nil, hostName: "workstation")
        let ipOnlyPlan = TailscaleSupport.exposureChoices(for: ipOnlyNode, isSSH: true)
        XCTAssertEqual(ipOnlyPlan.choices.map(\.value), [.tailscaleHTTP, .localOnly])
        XCTAssertEqual(ipOnlyNode.preferredAccessLabel, "http://100.64.0.10")

        XCTAssertFalse(TailscaleSupport.isSSHSession(environment: [:]))
        XCTAssertTrue(TailscaleSupport.isSSHSession(environment: ["SSH_CONNECTION": "1.2.3.4 5 6.7.8.9 22"]))
        XCTAssertTrue(TailscaleSupport.isSSHSession(environment: ["SSH_TTY": "/dev/ttys001"]))

        // Already configured or absent Tailscale skips prompting and returns .localOnly.
        let palette = Palette(enabled: false)
        XCTAssertEqual(
            TailscaleSupport.promptInteractiveExposure(probe: immediateProbe, alreadyConfigured: true, palette: palette),
            .localOnly
        )
        XCTAssertEqual(
            TailscaleSupport.promptInteractiveExposure(probe: TailscaleProbe(resolved: nil), alreadyConfigured: false, palette: palette),
            .localOnly
        )
    }

    func testInterruptExitTrackerDoubleCtrlCBehavior() {
        var tracker = LineEditor.InterruptExitTracker(windowSeconds: 2.0)

        // Ctrl-C on non-empty input clears the line without arming exit.
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: false, now: 10.0))
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: true, now: 10.5))

        // Second Ctrl-C on empty prompt within window exits cleanly.
        XCTAssertTrue(tracker.recordInterrupt(wasEmpty: true, now: 11.5))

        // Expired window requires another double press.
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: true, now: 20.0))
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: true, now: 23.0))
        XCTAssertTrue(tracker.recordInterrupt(wasEmpty: true, now: 24.0))

        // Submitting a line resets an armed interrupt.
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: true, now: 30.0))
        tracker.reset()
        XCTAssertFalse(tracker.recordInterrupt(wasEmpty: true, now: 30.5))
    }

    func testUnclosedThinkingAndToolCallReasoning() throws {
        // Non-streamed reply cut off mid-thinking still returns reasoning_content.
        let cutOff = "<|message_model|><|content_thinking|>Let me work through step 1 and step 2"
        let split = OpenAIFormat.splitReasoningAndAnswer(cutOff)
        XCTAssertEqual(split.reasoning, "Let me work through step 1 and step 2")
        XCTAssertEqual(split.answer, "")

        let cutOffThinkTag = "<think>Still thinking when max_tokens hit"
        let splitThink = OpenAIFormat.splitReasoningAndAnswer(cutOffThinkTag)
        XCTAssertEqual(splitThink.reasoning, "Still thinking when max_tokens hit")
        XCTAssertEqual(splitThink.answer, "")
    }

    func testInklingToolCallPrefixRecoveryAndLeakStripping() throws {
        // Inkling sometimes emits the offered tool name before the marker and an arg name in JSON "name".
        let raw = #"<|message_model|><|content_thinking|>Need missions.<|end_message|><|message_model|>game_missions_list<|content_invoke_tool_json|>{"name":"game","args":{"game":"Fortnite"}}<|end_message|>"#
        let parsed = ServeToolCodec.parseToolCalls(from: raw, allowedToolNames: ["game_missions_list"])
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls[0].name, "game_missions_list")
        XCTAssertEqual(parsed.toolCalls[0].argumentsJSONString, #"{"game":"Fortnite"}"#)
        XCTAssertEqual(parsed.content, "")

        // Doubled prefix name such as get_current_dateget_current_date recovers cleanly.
        let doubled = #"Checking date.get_current_dateget_current_date<|content_invoke_tool_json|>{"name":"get_current_date","args":{}}"#
        let parsedDoubled = ServeToolCodec.parseToolCalls(from: doubled, allowedToolNames: ["get_current_date"])
        XCTAssertEqual(parsedDoubled.toolCalls.count, 1)
        XCTAssertEqual(parsedDoubled.toolCalls[0].name, "get_current_date")
        XCTAssertEqual(parsedDoubled.content, "Checking date.")

        // Rejected unoffered native tool call strips the raw control token instead of leaking it into prose.
        let unoffered = #"todo_list<|content_invoke_tool_json|>{"name":"todo_list","args":{}}"#
        let parsedUnoffered = ServeToolCodec.parseToolCalls(from: unoffered, allowedToolNames: ["get_weather"])
        XCTAssertTrue(parsedUnoffered.toolCalls.isEmpty)
        XCTAssertFalse(parsedUnoffered.content.contains("<|content_invoke_tool_json|>"))
    }

    func testReasoningEffortParsingAndInklingRender() throws {
        let lowReq = try OpenAIFormat.parseChatRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"reasoning_effort":"low"}"#.utf8))
        XCTAssertEqual(lowReq.reasoningEffort, "0.2")
        let renderedLow = ServeToolCodec.renderInklingPrompt(messages: [.user("Hi")], reasoningEffort: lowReq.reasoningEffort)
        XCTAssertTrue(renderedLow.contains("Thinking effort level: 0.2<|end_message|>"))

        let numReq = try OpenAIFormat.parseChatRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"reasoning_effort":0.5}"#.utf8))
        XCTAssertEqual(numReq.reasoningEffort, "0.5")

        let zeroReq = try OpenAIFormat.parseChatRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"reasoning_effort":0.0}"#.utf8))
        XCTAssertEqual(zeroReq.reasoningEffort, "0")

        XCTAssertThrowsError(try OpenAIFormat.parseChatRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"reasoning_effort":"bogus"}"#.utf8)))
        XCTAssertThrowsError(try OpenAIFormat.parseChatRequest(Data(#"{"messages":[{"role":"user","content":"Hi"}],"reasoning_effort":1.5}"#.utf8)))
    }

    func testToolSchemaPreservesFloatLiterals() throws {
        let payload = """
        {
          "messages": [{"role": "user", "content": "Hi"}],
          "tools": [{
            "type": "function",
            "function": {
              "name": "scale",
              "description": "Scale a value",
              "parameters": {
                "type": "object",
                "properties": {
                  "factor": {"type": "number", "default": 1.0, "minimum": 0.0, "maxItems": 3}
                }
              }
            }
          }]
        }
        """.data(using: .utf8)!
        let req = try OpenAIFormat.parseChatRequest(payload)
        let defs = try XCTUnwrap(req.tools).map {
            ServeToolDefinition(name: $0.function.name, description: $0.function.description, parameters: $0.function.parameters)
        }
        let prompt = ServeToolCodec.renderInklingPrompt(messages: [.user("Hi")], tools: defs)
        XCTAssertTrue(prompt.contains(#""default":1.0"#), "expected 1.0 preserved in \(prompt)")
        XCTAssertTrue(prompt.contains(#""minimum":0.0"#), "expected 0.0 preserved in \(prompt)")
        XCTAssertTrue(prompt.contains(#""maxItems":3"#), "expected integer 3 preserved in \(prompt)")
    }

    func testNoSpecSetsSpeculativeFalseOnGreedyOptions() {
        let opts = LLMRuntime.makeOptions(maxTokens: 128, temperature: 0, seed: 0, noSpec: true, stopTokens: nil)
        XCTAssertFalse(opts.speculative)
        XCTAssertEqual(opts.sampling, .greedy)
    }

    func testQwen4XMLToolCallParsingAndStreaming() throws {
        // 1. Standard Qwen4 XML tool call with typed values, multi-line indented text, and nested JSON.
        let xmlCall = """
        <think>Need to update the record and run a calculation.</think>
        Checking now.
        <tool_call>
        <function=update_record>
        <parameter=zip>
        02138
        </parameter>
        <parameter=count>
        42
        </parameter>
        <parameter=ratio>
        1.0
        </parameter>
        <parameter=active>
        true
        </parameter>
        <parameter=note>
          line 1
            indented line 2

          line 4
        </parameter>
        <parameter=tags>
        ["alpha", "beta"]
        </parameter>
        <parameter=meta>
        {"retries": 2, "dry_run": false}
        </parameter>
        </function>
        </tool_call>
        """
        let parsed = ServeToolCodec.parseToolCalls(from: xmlCall, allowedToolNames: ["update_record"])
        XCTAssertEqual(parsed.content, "Checking now.")
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls[0].name, "update_record")
        XCTAssertEqual(
            parsed.toolCalls[0].argumentsJSONString,
            #"{"zip":"02138","count":42,"ratio":1.0,"active":true,"note":"  line 1\n    indented line 2\n\n  line 4","tags":["alpha","beta"],"meta":{"dry_run":false,"retries":2}}"#
        )

        // 2. Schema-guided string parameter stays a string even when the text looks numeric.
        let stringSchemaTool = ServeToolDefinition(
            name: "lookup_zip",
            description: "Look up a postal code",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "zip_code": .object(["type": .string("string")]),
                    "limit": .object(["type": .string("integer")]),
                ]),
            ])
        )
        let numericStringXML = """
        <tool_call>
        <function=lookup_zip>
        <parameter=zip_code>
        90210
        </parameter>
        <parameter=limit>
        5
        </parameter>
        </function>
        </tool_call>
        """
        let schemaParsed = ServeToolCodec.parseToolCalls(
            from: numericStringXML,
            allowedToolNames: ["lookup_zip"],
            toolDefinitions: [stringSchemaTool]
        )
        XCTAssertEqual(schemaParsed.toolCalls.count, 1)
        XCTAssertEqual(schemaParsed.toolCalls[0].argumentsJSONString, #"{"zip_code":"90210","limit":5}"#)

        // 3. Multiple parallel calls (across multiple <tool_call> blocks and multiple <function> blocks),
        // zero-argument calls, and unclosed </tool_call>.
        let multiXML = """
        <tool_call>
        <function=get_time>
        </function>
        <function=get_weather>
        <parameter=city>
        Paris
        </parameter>
        </function>
        </tool_call>
        <tool_call>
        <function=get_weather>
        <parameter=city>
        Tokyo
        </parameter>
        </function>
        """
        let parsedMulti = ServeToolCodec.parseToolCalls(from: multiXML, allowedToolNames: ["get_time", "get_weather"])
        XCTAssertEqual(parsedMulti.content, "")
        XCTAssertEqual(parsedMulti.toolCalls.count, 3)
        XCTAssertEqual(parsedMulti.toolCalls[0].name, "get_time")
        XCTAssertEqual(parsedMulti.toolCalls[0].argumentsJSONString, "{}")
        XCTAssertEqual(parsedMulti.toolCalls[1].name, "get_weather")
        XCTAssertEqual(parsedMulti.toolCalls[1].argumentsJSONString, #"{"city":"Paris"}"#)
        XCTAssertEqual(parsedMulti.toolCalls[2].name, "get_weather")
        XCTAssertEqual(parsedMulti.toolCalls[2].argumentsJSONString, #"{"city":"Tokyo"}"#)

        // 4. Unparseable or disallowed XML stays in content instead of vanishing into an empty reply.
        let malformedXML = "<tool_call>\n<function=get_weather>\n<parameter=city>\nParis\n</function>\n</tool_call>"
        let parsedMalformed = ServeToolCodec.parseToolCalls(from: malformedXML, allowedToolNames: ["get_weather"])
        XCTAssertTrue(parsedMalformed.toolCalls.isEmpty)
        XCTAssertEqual(parsedMalformed.content, malformedXML)

        let disallowedXML = "<tool_call>\n<function=drop_db>\n<parameter=all>\ntrue\n</parameter>\n</function>\n</tool_call>"
        let parsedDisallowed = ServeToolCodec.parseToolCalls(from: disallowedXML, allowedToolNames: ["get_weather"])
        XCTAssertTrue(parsedDisallowed.toolCalls.isEmpty)
        XCTAssertEqual(parsedDisallowed.content, disallowedXML)

        // 5. Streaming gate holds back Qwen4 XML tool calls while streaming thinking live,
        // and flushes held text if the XML turns out unparseable.
        var xmlGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var splitter = OpenAIFormat.ReasoningStreamSplitter()
        let streamPayload = "<think>Check weather.</think>\n<tool_call>\n<function=get_weather>\n<parameter=city>\nAmsterdam\n</parameter>\n</function>\n</tool_call><|im_end|>"
        var streamedReasoning = ""
        var streamedContent = ""
        var idx = streamPayload.startIndex
        while idx < streamPayload.endIndex {
            let next = streamPayload.index(idx, offsetBy: 5, limitedBy: streamPayload.endIndex) ?? streamPayload.endIndex
            let ready = xmlGate.push(String(streamPayload[idx..<next]))
            for seg in splitter.push(ready) {
                if let r = seg.reasoning { streamedReasoning += r }
                if let c = seg.content { streamedContent += c }
            }
            idx = next
        }
        let parsedStream = ServeToolCodec.parseToolCalls(from: streamPayload, allowedToolNames: ["get_weather"])
        XCTAssertEqual(parsedStream.toolCalls.count, 1)
        XCTAssertEqual(parsedStream.toolCalls[0].argumentsJSONString, #"{"city":"Amsterdam"}"#)
        XCTAssertTrue(xmlGate.sawToolCallPrefix)
        XCTAssertEqual(xmlGate.finish(suppressFlush: true), "")
        for seg in splitter.finish() {
            if let r = seg.reasoning { streamedReasoning += r }
            if let c = seg.content { streamedContent += c }
        }
        XCTAssertEqual(streamedReasoning, "Check weather.")
        XCTAssertEqual(streamedContent, "")

        var unparsedGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        let heldOut = unparsedGate.push(malformedXML)
        XCTAssertEqual(heldOut, "")
        XCTAssertEqual(unparsedGate.finish(suppressFlush: false), malformedXML)
    }

    func testGemma4NativeToolDeclarationsAndCallParsing() throws {
        XCTAssertTrue(ServeToolCodec.usesNativeToolTemplate(for: .gemma4))

        let tools = [
            ServeToolDefinition(
                name: "get_weather",
                description: "Get weather for a city",
                parameters: .object([
                    "properties": .object([
                        "city": .object(["type": .string("string"), "description": .string("City name")]),
                        "unit": .object(["type": .array([.string("string"), .string("null")]), "enum": .array([.string("c"), .string("f")])]),
                    ]),
                    "required": .array([.string("city")]),
                ])
            ),
            ServeToolDefinition(
                name: "get_time",
                description: "Return current UTC time",
                parameters: .object([:])
            ),
        ]

        // 1. Gemma 4 / DiffusionGemma renders native <|tool>declaration:...<tool|> without generic <tool_call> JSON instructions.
        let rendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .gemma4,
            messages: [.user("Weather in Paris?")],
            tools: tools,
            toolChoice: "auto"
        )
        XCTAssertTrue(rendered.contains("<|tool>declaration:get_weather{"), rendered)
        XCTAssertTrue(rendered.contains(#"type:<|"|>STRING<|"|>"#), rendered)
        XCTAssertTrue(rendered.contains("nullable:true"), rendered)
        XCTAssertTrue(rendered.contains(#"type:<|"|>OBJECT<|"|>}}<tool|>"#), rendered)
        XCTAssertTrue(rendered.contains("<|tool>declaration:get_time{description:<|\"|>Return current UTC time<|\"|>}<tool|>"), rendered)
        XCTAssertFalse(rendered.contains("# Tools\n\nYou have access to the following tools"))

        // tool_choice: "none" omits native tool declarations.
        let noToolsRendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .gemma4,
            messages: [.user("Hi")],
            tools: tools,
            toolChoice: "none"
        )
        XCTAssertFalse(noToolsRendered.contains("<|tool>declaration:"))

        // tool_choice: "required" adds directive in system turn alongside native declarations.
        let requiredRendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .gemma4,
            messages: [.user("Check weather")],
            tools: tools,
            toolChoice: "required"
        )
        XCTAssertTrue(requiredRendered.contains("You MUST call at least one tool"))
        XCTAssertTrue(requiredRendered.contains("<|tool>declaration:get_weather{"))

        // 2. Multi-turn Gemma 4 history renders native <|tool_call> and <|tool_response> blocks.
        let historyChat: [OpenAIFormat.ChatMessage] = [
            .init(role: "user", content: "Weather in Paris?"),
            .init(
                role: "assistant",
                content: "",
                toolCalls: [
                    .init(id: "call_w1", type: "function", function: .init(name: "get_weather", arguments: #"{"city":"Paris"}"#)),
                ]
            ),
            .init(role: "tool", content: "Sunny, 21C", toolCallId: "call_w1", name: nil),
        ]
        let historyMsgs = OpenAIFormat.toLLMMessages(historyChat, tools: nil, injectSystemTools: false)
        let multiRendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .gemma4,
            messages: historyMsgs,
            tools: tools,
            thinking: true
        )
        XCTAssertTrue(multiRendered.contains(#"<|tool_call>call:get_weather{city:<|"|>Paris<|"|>}<tool_call|>"#), multiRendered)
        XCTAssertTrue(multiRendered.contains(#"<|tool_response>response:get_weather{value:<|"|>Sunny, 21C<|"|>}<tool_response|>"#), multiRendered)
        XCTAssertEqual(ThinkStreamFilter.prefilledThinkOpenTag(multiRendered), "<|channel>thought")

        // 3. Gemma 4 call parsing: nested dicts/lists, floats (1.0), booleans, null, default_api: prefix, trailing comma.
        let gemmaComplex = """
        <|channel>thought
        Call both tools.
        <channel|><|tool_call>call:default_api:search{filters:{active:true,min_score:1.0,note:null,tags:[<|"|>a<|"|>,<|"|>b<|"|>,]},limit:10,query:<|"|>hello "world" {1}<|"|>,}<tool_call|><|tool_call>call:get_time{}<tool_call|><turn|>
        """
        let parsedGemma = ServeToolCodec.parseToolCalls(from: gemmaComplex, allowedToolNames: ["search", "get_time"])
        XCTAssertEqual(parsedGemma.content, "")
        XCTAssertEqual(parsedGemma.toolCalls.count, 2)
        XCTAssertEqual(parsedGemma.toolCalls[0].name, "search")
        XCTAssertEqual(
            parsedGemma.toolCalls[0].argumentsJSONString,
            #"{"filters":{"active":true,"min_score":1.0,"note":null,"tags":["a","b"]},"limit":10,"query":"hello \"world\" {1}"}"#
        )
        XCTAssertEqual(parsedGemma.toolCalls[1].name, "get_time")
        XCTAssertEqual(parsedGemma.toolCalls[1].argumentsJSONString, "{}")

        // 4. Streaming Gemma 4 native thought + tool call holds back the call and streams reasoning cleanly.
        var gemmaGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var gemmaSplitter = OpenAIFormat.ReasoningStreamSplitter()
        var gReasoning = ""
        var gContent = ""
        var pos = gemmaComplex.startIndex
        while pos < gemmaComplex.endIndex {
            let next = gemmaComplex.index(pos, offsetBy: 4, limitedBy: gemmaComplex.endIndex) ?? gemmaComplex.endIndex
            let ready = gemmaGate.push(String(gemmaComplex[pos..<next]))
            for seg in gemmaSplitter.push(ready) {
                if let r = seg.reasoning { gReasoning += r }
                if let c = seg.content { gContent += c }
            }
            pos = next
        }
        XCTAssertTrue(gemmaGate.sawToolCallPrefix)
        XCTAssertEqual(gemmaGate.finish(suppressFlush: true), "")
        for seg in gemmaSplitter.finish() {
            if let r = seg.reasoning { gReasoning += r }
            if let c = seg.content { gContent += c }
        }
        XCTAssertEqual(gReasoning.trimmingCharacters(in: .whitespacesAndNewlines), "Call both tools.")
        XCTAssertEqual(gContent, "")
    }

    func testQwen4AndQwen35NativeToolPromptRendering() throws {
        XCTAssertTrue(ServeToolCodec.usesNativeToolTemplate(for: .qwen4))
        XCTAssertTrue(ServeToolCodec.usesNativeToolTemplate(for: .chatML))

        let tools = [
            ServeToolDefinition(
                name: "get_weather",
                description: "Get weather",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["city": .object(["type": .string("string")])]),
                    "required": .array([.string("city")]),
                ])
            ),
        ]

        // Qwen4 native prompt, effort mapping, multi-turn XML history, and prefix snapshot alignment.
        let qwen4Full = try ServeToolCodec.renderNativePrompt(
            chatFormat: .qwen4,
            messages: [.system("Be concise."), .user("Weather in Paris?")],
            tools: tools,
            reasoningEffort: "0.2"
        )
        XCTAssertTrue(qwen4Full.contains("Reasoning effort is set to low."), qwen4Full)
        XCTAssertTrue(qwen4Full.contains("<tools>"), qwen4Full)
        XCTAssertTrue(qwen4Full.contains("<function={function-name}>"), qwen4Full)

        let qwen4Prefix = try ServeToolCodec.renderNativePrompt(
            chatFormat: .qwen4,
            messages: [.system("Be concise."), .user("Weather in Paris?")],
            tools: tools,
            reasoningEffort: "0.2",
            addGenerationPrompt: false,
            systemPrefixOnly: true
        )
        XCTAssertFalse(qwen4Prefix.isEmpty)
        XCTAssertTrue(qwen4Full.hasPrefix(qwen4Prefix))

        let qwen4Off = try ServeToolCodec.renderNativePrompt(
            chatFormat: .qwen4,
            messages: [.user("Hi")],
            tools: tools,
            reasoningEffort: "0"
        )
        XCTAssertTrue(qwen4Off.contains("Reasoning effort is set to off."), qwen4Off)
        XCTAssertTrue(qwen4Off.hasSuffix("<think></think>"))

        // Qwen3.5 (chatML) native prompt and prefix snapshot alignment.
        let qwen35Full = try ServeToolCodec.renderNativePrompt(
            chatFormat: .chatML,
            messages: [.system("Be concise."), .user("Weather in Paris?")],
            tools: tools
        )
        XCTAssertTrue(qwen35Full.contains("<tools>"), qwen35Full)
        XCTAssertTrue(qwen35Full.contains("<function=example_function_name>"), qwen35Full)

        let qwen35Prefix = try ServeToolCodec.renderNativePrompt(
            chatFormat: .chatML,
            messages: [.system("Be concise."), .user("Weather in Paris?")],
            tools: tools,
            addGenerationPrompt: false,
            systemPrefixOnly: true
        )
        XCTAssertFalse(qwen35Prefix.isEmpty)
        XCTAssertTrue(qwen35Full.hasPrefix(qwen35Prefix))
    }

    func testMinistral3NativeTemplateAndArgsToolCallParsing() throws {
        XCTAssertTrue(ServeToolCodec.usesNativeToolTemplate(for: .mistral))

        let tools = [
            ServeToolDefinition(
                name: "get_weather",
                description: "Get weather",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["city": .object(["type": .string("string")])]),
                    "required": .array([.string("city")]),
                ])
            ),
        ]

        let full = try ServeToolCodec.renderNativePrompt(
            chatFormat: .mistral,
            messages: [
                .system("Be concise."),
                .user("Weather in Paris?"),
                .assistant("<tool_call>\n{\"id\":\"call_1\",\"name\":\"get_weather\",\"arguments\":{\"city\":\"Paris\"}}\n</tool_call>"),
                .user("<tool_response id=\"call_1\" name=\"get_weather\">18C sunny</tool_response>"),
            ],
            tools: tools
        )
        XCTAssertTrue(full.contains("[AVAILABLE_TOOLS]"), full)
        XCTAssertTrue(full.contains("[TOOL_CALLS]get_weather[ARGS]"), full)
        XCTAssertTrue(full.contains("[TOOL_RESULTS]18C sunny[/TOOL_RESULTS]"), full)

        let prefix = try ServeToolCodec.renderNativePrompt(
            chatFormat: .mistral,
            messages: [.system("Be concise."), .user("Weather in Paris?")],
            tools: tools,
            addGenerationPrompt: false,
            systemPrefixOnly: true
        )
        XCTAssertTrue(prefix.contains("[AVAILABLE_TOOLS]"), prefix)
        XCTAssertTrue(full.hasPrefix(prefix), "prefix must align with full rendered prompt")

        // Parallel Ministral 3 `[TOOL_CALLS]name[ARGS]{...}` parsing.
        let parallel = "Checking now.[TOOL_CALLS]get_weather[ARGS]{\"city\":\"Paris\"}[TOOL_CALLS]get_weather[ARGS]{\"city\":\"Amsterdam\"}"
        let parsed = ServeToolCodec.parseToolCalls(from: parallel, allowedToolNames: ["get_weather"])
        XCTAssertEqual(parsed.content, "Checking now.")
        XCTAssertEqual(parsed.toolCalls.count, 2)
        XCTAssertEqual(parsed.toolCalls[0].name, "get_weather")
        XCTAssertEqual(parsed.toolCalls[0].argumentsJSONString, #"{"city":"Paris"}"#)
        XCTAssertEqual(parsed.toolCalls[1].argumentsJSONString, #"{"city":"Amsterdam"}"#)

        // Legacy Mistral `[TOOL_CALLS] [{...}]` JSON array stays supported.
        let legacy = "[TOOL_CALLS] [{\"name\":\"get_weather\",\"arguments\":{\"city\":\"Berlin\"}}]"
        let parsedLegacy = ServeToolCodec.parseToolCalls(from: legacy, allowedToolNames: ["get_weather"])
        XCTAssertEqual(parsedLegacy.content, "")
        XCTAssertEqual(parsedLegacy.toolCalls.count, 1)
        XCTAssertEqual(parsedLegacy.toolCalls[0].argumentsJSONString, #"{"city":"Berlin"}"#)
    }

    func testMuseGlimmerAtemToolCallParsingAndStreamGate() throws {
        XCTAssertTrue(ServeToolCodec.usesNativeToolTemplate(for: .museGlimmer))

        let tools = [
            ServeToolDefinition(
                name: "run_bash",
                description: "Run a shell command",
                parameters: .object([
                    "type": .string("object"),
                    "properties": .object(["cmd": .object(["type": .string("string")])]),
                    "required": .array([.string("cmd")]),
                ])
            ),
        ]

        // 1. Native Muse Glimmer prompt uses temporary fallback template on SDK 7.0.3 and aligns system prefix.
        let rendered = try ServeToolCodec.renderNativePrompt(
            chatFormat: .museGlimmer,
            messages: [.system("Be brief."), .user("List /tmp")],
            tools: tools
        )
        let prefix = try ServeToolCodec.renderNativePrompt(
            chatFormat: .museGlimmer,
            messages: [.system("Be brief."), .user("List /tmp")],
            tools: tools,
            addGenerationPrompt: false,
            systemPrefixOnly: true
        )
        XCTAssertTrue(rendered.hasPrefix("<|begin_of_text|><|start|>system<|message|>"), rendered)
        XCTAssertTrue(rendered.contains("<atem:function_calls>"), rendered)
        XCTAssertTrue(rendered.contains("Reasoning strength: 32."), rendered)
        XCTAssertTrue(rendered.contains("[func_name] (e.g., run_bash)"), rendered)
        XCTAssertTrue(rendered.hasSuffix("<|start|>assistant"), rendered)
        XCTAssertFalse(prefix.isEmpty)
        XCTAssertTrue(rendered.hasPrefix(prefix), "prefix must align with full rendered prompt")

        // 2. Non-streaming parsing strips `to=self` thinking and `to=run_bash<|message|>` header
        // while keeping `to=commentary` text and parsing `<atem:function_calls>` cleanly.
        let raw = """
         to=self<|message|>Need to list /tmp first.<|eom|><|start|>assistant to=commentary<|message|>Checking /tmp.<|eom|><|start|>assistant to=run_bash<|message|><atem:function_calls>
        <atem:invoke name="run_bash">
        <atem:parameter name="cmd">ls -la /tmp
          echo "hi"</atem:parameter>
        <atem:parameter name="timeout">30</atem:parameter>
        <atem:parameter name="env">{"A":1}</atem:parameter>
        </atem:invoke>
        </atem:function_calls><|eot|>
        """
        XCTAssertEqual(ServeToolCodec.extractThinkingText(from: raw), "Need to list /tmp first.")
        let parsed = ServeToolCodec.parseToolCalls(from: raw, allowedToolNames: ["run_bash"])
        XCTAssertEqual(parsed.content, "Checking /tmp.")
        XCTAssertEqual(parsed.toolCalls.count, 1)
        XCTAssertEqual(parsed.toolCalls[0].name, "run_bash")
        XCTAssertEqual(
            parsed.toolCalls[0].argumentsJSONString,
            #"{"cmd":"ls -la /tmp\n  echo \"hi\"","timeout":30,"env":{"A":1}}"#
        )

        // 3. Streaming 4 chars at a time splits `to=self` into reasoning, streams `to=commentary`,
        // and holds back `to=run_bash<|message|><atem:function_calls>` without flashing the header.
        var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var splitter = OpenAIFormat.ReasoningStreamSplitter()
        var reasoning = ""
        var content = ""
        var pos = raw.startIndex
        while pos < raw.endIndex {
            let next = raw.index(pos, offsetBy: 4, limitedBy: raw.endIndex) ?? raw.endIndex
            let ready = gate.push(String(raw[pos..<next]))
            for seg in splitter.push(ready) {
                if let r = seg.reasoning { reasoning += r }
                if let c = seg.content { content += c }
            }
            pos = next
        }
        XCTAssertTrue(gate.sawToolCallPrefix)
        XCTAssertEqual(gate.finish(suppressFlush: true), "")
        for seg in splitter.finish() {
            if let r = seg.reasoning { reasoning += r }
            if let c = seg.content { content += c }
        }
        XCTAssertEqual(reasoning, "Need to list /tmp first.")
        XCTAssertEqual(content, "Checking /tmp.")

        // 4. Plain final answer (`to=self` -> `to=user`) streams cleanly with no framing leaks.
        let plain = " to=self<|message|>Quick check.<|eom|><|start|>assistant to=user<|message|>All set.<|eot|>"
        var plainGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var plainSplitter = OpenAIFormat.ReasoningStreamSplitter()
        var pReasoning = ""
        var pContent = ""
        var pPos = plain.startIndex
        while pPos < plain.endIndex {
            let next = plain.index(pPos, offsetBy: 3, limitedBy: plain.endIndex) ?? plain.endIndex
            for seg in plainSplitter.push(plainGate.push(String(plain[pPos..<next]))) {
                if let r = seg.reasoning { pReasoning += r }
                if let c = seg.content { pContent += c }
            }
            pPos = next
        }
        for seg in plainSplitter.push(plainGate.finish(suppressFlush: false)) + plainSplitter.finish() {
            if let r = seg.reasoning { pReasoning += r }
            if let c = seg.content { pContent += c }
        }
        XCTAssertFalse(plainGate.sawToolCallPrefix)
        XCTAssertEqual(pReasoning, "Quick check.")
        XCTAssertEqual(pContent, "All set.")
    }

    func testAuditRegressionFixes() async throws {
        // 1. UTF-8 tail trimming keeps valid UTF-8 when a fixed byte cap cuts mid-codepoint.
        let utf8 = Data("hello café 🌍".utf8)
        let cutMidEmoji = utf8.prefix(utf8.count - 2)
        let trimmed = WorkspaceScope.trimIncompleteUTF8Tail(cutMidEmoji)
        XCTAssertEqual(String(data: trimmed, encoding: .utf8), "hello café ")

        // 2. SpecialistToolRegistry.scoped rejects `output: "-"` even with a writable workspace.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-audit-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ws = try WorkspaceScope(directory: tmp.path, writable: true)
        let dashOut = ParsedToolCall(
            id: "c1",
            name: "desertant_redact",
            arguments: .object(["text": .string("hi"), "output": .string("-")])
        )
        XCTAssertThrowsError(try SpecialistToolRegistry.scoped(call: dashOut, workspace: ws, uploadsDir: tmp))

        // 3. truncate(_:to:) never traps on zero or negative widths.
        XCTAssertEqual(truncate("hello", to: 0), "")
        XCTAssertEqual(truncate("hello", to: -3), "")
        XCTAssertEqual(truncate("hello", to: 1), "\u{2026}")

        // 4. Skills.withSection handles reversed markers without crashing.
        let reversed = "\(Skills.markerEnd)\nbody\n\(Skills.markerStart)"
        XCTAssertTrue(Skills.withSection(reversed, body: "fresh").contains("fresh"))

        // 5. MCPProtocolHandler stays silent on notifications without `id`.
        let handler = MCPProtocolHandler()
        let notifReply = await handler.handle(line: #"{"jsonrpc":"2.0","method":"initialized"}"#)
        XCTAssertNil(notifReply)
    }

    func testSessionPrefixCacheAndLongRecipientStreamGate() throws {
        // 1. SessionPrefixCache tracks prompt+generated tokens, truncates on rewind, and resets cleanly.
        let cache = SessionPrefixCache()
        cache.record(promptTokens: [1, 2, 3], generatedTokens: [4, 5], reusedPrefix: 0)
        XCTAssertEqual(cache.cachedTokens, [1, 2, 3, 4, 5])
        XCTAssertEqual(cache.lastReusedPrefixTokens, 0)

        cache.record(promptTokens: [1, 2, 3, 4, 5, 6, 7], generatedTokens: [8], reusedPrefix: 5)
        XCTAssertEqual(cache.cachedTokens, [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(cache.lastReusedPrefixTokens, 5)

        cache.truncate(to: 3)
        XCTAssertEqual(cache.cachedTokens, [1, 2, 3])
        cache.reset()
        XCTAssertTrue(cache.cachedTokens.isEmpty)

        // 2. ToolCallStreamGate holds back long (>96 char) direct `to=<namespace.fn><|message|>` headers.
        let longName = String(repeating: "a", count: 70) + "." + String(repeating: "b", count: 60)
        let raw = " to=\(longName)<|message|><atem:function_calls><atem:invoke name=\"\(longName)\"></atem:invoke></atem:function_calls>"
        var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var visible = ""
        var pos = raw.startIndex
        while pos < raw.endIndex {
            let next = raw.index(pos, offsetBy: 5, limitedBy: raw.endIndex) ?? raw.endIndex
            visible += gate.push(String(raw[pos..<next]))
            pos = next
        }
        visible += gate.finish(suppressFlush: true)
        XCTAssertTrue(gate.sawToolCallPrefix)
        XCTAssertEqual(visible, "")

        // 3. Embedded web chat defaults to unlimited tool rounds (0) with final synthesis support,
        // and the Benchmark tab ships the standard pp512/tg128, Coding, Prose, and 4-Prompt workloads.
        let appJS = try XCTUnwrap(Embedded.webTextAssets["js/app.js"])
        XCTAssertTrue(appJS.contains("const MAX_TOOL_ROUNDS = 0;"))
        XCTAssertTrue(appJS.contains("isFinalSynthesisRound"))
        let benchJS = try XCTUnwrap(Embedded.webTextAssets["js/benchmark.js"])
        XCTAssertTrue(benchJS.contains(#"id: "pp512""#))
        XCTAssertTrue(benchJS.contains(#"label: "4-Prompt""#))
        let indexHTML = try XCTUnwrap(Embedded.webTextAssets["index.html"])
        XCTAssertTrue(indexHTML.contains(#"data-bench-preset="pp512""#))
        XCTAssertTrue(indexHTML.contains(#"data-bench-preset="suite""#))
    }
}
