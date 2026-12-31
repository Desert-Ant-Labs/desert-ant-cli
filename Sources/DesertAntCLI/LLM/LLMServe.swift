import ArgumentParser
import DesertAntDocuments
import Foundation
import LLM
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

// MARK: - OpenAI Protocol Models & Formatters (testable without sockets)

enum OpenAIFormat {
    struct ToolFunction: Decodable, Equatable {
        let name: String
        let description: String?
        var parameters: ToolJSONValue?
    }

    struct ToolParam: Decodable, Equatable {
        let type: String?
        var function: ToolFunction
    }

    struct ToolCallPayload: Codable, Equatable {
        struct FunctionCall: Codable, Equatable {
            let name: String
            let arguments: String
        }
        let id: String
        let type: String
        let function: FunctionCall
    }

    struct ChatMessage: Decodable, Equatable {
        let role: String
        let content: String
        let reasoningContent: String?
        let toolCallId: String?
        let name: String?
        let toolCalls: [ToolCallPayload]?
        let imageURLs: [String]

        private enum CodingKeys: String, CodingKey {
            case role
            case content
            case reasoningContent = "reasoning_content"
            case name
            case toolCallId = "tool_call_id"
            case toolCalls = "tool_calls"
        }

        private struct ImageURLObject: Decodable {
            let url: String?
        }

        private struct ContentPart: Decodable {
            let type: String?
            let text: String?
            let imageURL: String?

            private enum CodingKeys: String, CodingKey {
                case type, text
                case imageURL = "image_url"
            }

            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                type = try c.decodeIfPresent(String.self, forKey: .type)
                text = try c.decodeIfPresent(String.self, forKey: .text)
                if let obj = try? c.decodeIfPresent(ImageURLObject.self, forKey: .imageURL) {
                    imageURL = obj.url
                } else if let str = try? c.decodeIfPresent(String.self, forKey: .imageURL) {
                    imageURL = str
                } else {
                    imageURL = nil
                }
            }
        }

        init(
            role: String,
            content: String,
            reasoningContent: String? = nil,
            toolCallId: String? = nil,
            name: String? = nil,
            toolCalls: [ToolCallPayload]? = nil,
            imageURLs: [String] = []
        ) {
            self.role = role
            self.content = content
            self.reasoningContent = reasoningContent
            self.toolCallId = toolCallId
            self.name = name
            self.toolCalls = toolCalls
            self.imageURLs = imageURLs
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try c.decode(String.self, forKey: .role)
            reasoningContent = try c.decodeIfPresent(String.self, forKey: .reasoningContent)
            toolCallId = try c.decodeIfPresent(String.self, forKey: .toolCallId)
            name = try c.decodeIfPresent(String.self, forKey: .name)
            toolCalls = try c.decodeIfPresent([ToolCallPayload].self, forKey: .toolCalls)
            if let str = try? c.decode(String.self, forKey: .content) {
                content = str
                imageURLs = []
            } else if let parts = try? c.decode([ContentPart].self, forKey: .content) {
                content = parts.compactMap(\.text).joined()
                imageURLs = parts.compactMap { part -> String? in
                    let kind = part.type?.lowercased() ?? ""
                    guard (kind == "image_url" || kind == "input_image"),
                          let url = part.imageURL, !url.isEmpty else { return nil }
                    return url
                }
            } else {
                content = ""
                imageURLs = []
            }
        }
    }

    struct DiffusionParams: Decodable, Equatable {
        let canvasLength: Int?
        let entropyBound: Float?
        let maxSteps: Int?

        private enum CodingKeys: String, CodingKey {
            case canvasLength = "canvas_length"
            case entropyBound = "entropy_bound"
            case maxSteps = "max_steps"
        }
    }

    struct ResponseFormat: Decodable, Equatable {
        struct JSONSchemaSpec: Decodable, Equatable {
            let name: String?
            let schema: ToolJSONValue?
        }
        let type: String?
        let jsonSchema: JSONSchemaSpec?

        private enum CodingKeys: String, CodingKey {
            case type
            case jsonSchema = "json_schema"
        }
    }

    struct ChatCompletionRequest: Decodable {
        let model: String?
        let messages: [ChatMessage]
        let stream: Bool?
        let maxTokens: Int?
        let maxCompletionTokens: Int?
        let minTokens: Int?
        let ignoreEOS: Bool?
        let temperature: Float?
        let seed: UInt64?
        let stop: [String]?
        var tools: [ToolParam]?
        let toolChoice: String?
        let reasoningEffort: String?
        let responseFormat: ResponseFormat?
        let maxReasoningTokens: Int?
        /// From `da chat`: read the conversation, and write nothing.
        let promptOnly: Bool?
        let includeDiffusionSteps: Bool?
        let diffusion: DiffusionParams?

        private enum CodingKeys: String, CodingKey {
            case model, messages, stream, temperature, seed, stop, tools, diffusion
            case maxTokens = "max_tokens"
            case maxCompletionTokens = "max_completion_tokens"
            case minTokens = "min_tokens"
            case ignoreEOS = "ignore_eos"
            case toolChoice = "tool_choice"
            case reasoningEffort = "reasoning_effort"
            case responseFormat = "response_format"
            case maxReasoningTokens = "max_reasoning_tokens"
            case promptOnly = "prompt_only"
            case includeDiffusionSteps = "include_diffusion_steps"
        }

        private struct ToolChoiceObject: Decodable {
            struct Fn: Decodable { let name: String? }
            let type: String?
            let function: Fn?
            let allowed_tools: AllowedTools?

            struct AllowedTools: Decodable {
                struct Tool: Decodable { let function: Fn? }
                let mode: String?
                let tools: [Tool]?
            }

            var resolved: String? {
                guard let allowed = allowed_tools else { return function?.name ?? type }
                let names = (allowed.tools ?? []).compactMap { $0.function?.name }
                // No tool allowed: the reply has to be text, and the prompt keeps its tools so it can be reused.
                if allowed.mode != "required" {
                    if names.isEmpty { return ServeToolCodec.textOnlyChoice }
                    return ServeToolCodec.allowedAutoToolsChoice(names)
                }
                return ServeToolCodec.allowedToolsChoice(names)
            }
        }

        private static let effortMap: [String: String] = [
            "none": "0",
            "minimal": "0.1",
            "low": "0.2",
            "medium": "0.7",
            "high": "0.9",
            "xhigh": "0.99",
            "max": "0.99",
        ]

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            model = try c.decodeIfPresent(String.self, forKey: .model)
            messages = try c.decode([ChatMessage].self, forKey: .messages)
            stream = try c.decodeIfPresent(Bool.self, forKey: .stream)
            maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
            maxCompletionTokens = try c.decodeIfPresent(Int.self, forKey: .maxCompletionTokens)
            minTokens = try c.decodeIfPresent(Int.self, forKey: .minTokens)
            ignoreEOS = try c.decodeIfPresent(Bool.self, forKey: .ignoreEOS)
            temperature = try c.decodeIfPresent(Float.self, forKey: .temperature)
            seed = try c.decodeIfPresent(UInt64.self, forKey: .seed)
            tools = try c.decodeIfPresent([ToolParam].self, forKey: .tools)
            responseFormat = try c.decodeIfPresent(ResponseFormat.self, forKey: .responseFormat)
            maxReasoningTokens = try c.decodeIfPresent(Int.self, forKey: .maxReasoningTokens)
            promptOnly = try c.decodeIfPresent(Bool.self, forKey: .promptOnly)
            includeDiffusionSteps = try c.decodeIfPresent(Bool.self, forKey: .includeDiffusionSteps)
            diffusion = try c.decodeIfPresent(DiffusionParams.self, forKey: .diffusion)
            if c.contains(.reasoningEffort), !(try c.decodeNil(forKey: .reasoningEffort)) {
                if let effStr = try? c.decode(String.self, forKey: .reasoningEffort) {
                    let key = effStr.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard let mapped = Self.effortMap[key] else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .reasoningEffort,
                            in: c,
                            debugDescription: "Unknown reasoning_effort: \(effStr)"
                        )
                    }
                    reasoningEffort = mapped
                } else if let effNum = try? c.decode(Double.self, forKey: .reasoningEffort) {
                    guard effNum >= 0.0 && effNum <= 0.99 else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .reasoningEffort,
                            in: c,
                            debugDescription: "reasoning_effort must be in [0.0, 0.99]"
                        )
                    }
                    reasoningEffort = effNum == 0.0 ? "0" : String(effNum)
                } else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .reasoningEffort,
                        in: c,
                        debugDescription: "reasoning_effort must be a string or number in [0.0, 0.99]"
                    )
                }
            } else {
                reasoningEffort = nil
            }
            if let single = try? c.decodeIfPresent(String.self, forKey: .stop) {
                stop = [single]
            } else {
                stop = try c.decodeIfPresent([String].self, forKey: .stop)
            }
            if let tcStr = try? c.decodeIfPresent(String.self, forKey: .toolChoice) {
                toolChoice = tcStr
            } else if let tcObj = try? c.decodeIfPresent(ToolChoiceObject.self, forKey: .toolChoice) {
                toolChoice = tcObj.resolved
            } else {
                toolChoice = nil
            }
        }

        var requestedMaxTokens: Int? {
            maxCompletionTokens ?? maxTokens
        }

        func effectiveMaxTokens(contextWindow: Int, promptTokens: Int = 0) -> Int {
            LLMRuntime.effectiveMaxTokens(
                requested: requestedMaxTokens,
                sessionContextLength: contextWindow,
                promptTokens: promptTokens
            )
        }
    }

    struct Usage: Encodable, Equatable {
        struct PromptTokensDetails: Encodable, Equatable {
            let cached_tokens: Int
        }
        let prompt_tokens: Int
        let completion_tokens: Int
        let total_tokens: Int
        let prompt_tokens_details: PromptTokensDetails?

        init(
            prompt_tokens: Int,
            completion_tokens: Int,
            total_tokens: Int,
            cached_tokens: Int? = nil
        ) {
            self.prompt_tokens = prompt_tokens
            self.completion_tokens = completion_tokens
            self.total_tokens = total_tokens
            self.prompt_tokens_details = cached_tokens.map { PromptTokensDetails(cached_tokens: $0) }
        }
    }

    struct Timings: Encodable, Equatable {
        let tok_per_sec: Double
        let prompt_tok_per_sec: Double
        let ttft_ms: Double
        let dirty_memory_bytes: UInt64
        let rss_memory_bytes: UInt64?
        let draft_n: Int?
        let draft_n_accepted: Int?

        init(
            tok_per_sec: Double,
            prompt_tok_per_sec: Double,
            ttft_ms: Double,
            dirty_memory_bytes: UInt64,
            rss_memory_bytes: UInt64? = nil,
            draft_n: Int? = nil,
            draft_n_accepted: Int? = nil
        ) {
            self.tok_per_sec = tok_per_sec
            self.prompt_tok_per_sec = prompt_tok_per_sec
            self.ttft_ms = ttft_ms
            self.dirty_memory_bytes = dirty_memory_bytes
            self.rss_memory_bytes = rss_memory_bytes
            self.draft_n = draft_n
            self.draft_n_accepted = draft_n_accepted
        }
    }

    struct CompletionChoice: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String?
            let reasoning_content: String?
            let tool_calls: [ToolCallPayload]?
        }
        let index: Int
        let message: Message
        let finish_reason: String
    }

    struct ChatCompletionResponse: Encodable {
        let id: String
        let object: String
        let created: Int
        let model: String
        let choices: [CompletionChoice]
        let usage: Usage
        let timings: Timings
    }

    struct StreamToolCallDelta: Encodable {
        struct FunctionDelta: Encodable {
            let name: String?
            let arguments: String?
        }
        let index: Int
        let id: String?
        let type: String?
        let function: FunctionDelta
    }

    struct StreamDiffusionDelta: Encodable {
        let canvas_index: Int
        let step: Int
        let max_steps: Int
        let committed_text: String
        let draft_text: String
        let locked_tokens: Int
        let total_tokens: Int
        let accepted_this_step: Int
        let mean_entropy: Float
        let is_final: Bool
    }

    struct StreamDelta: Encodable {
        let role: String?
        let content: String?
        let reasoning_content: String?
        let tool_calls: [StreamToolCallDelta]?
        let diffusion: StreamDiffusionDelta?
    }

    struct StreamChoice: Encodable {
        let index: Int
        let delta: StreamDelta
        let finish_reason: String?
    }

    struct ChatCompletionChunk: Encodable {
        let id: String
        let object: String
        let created: Int
        let model: String
        let choices: [StreamChoice]
        let usage: Usage?
        let timings: Timings?
    }

    struct ModelEntry: Encodable {
        struct Meta: Encodable {
            let n_ctx: Int
        }
        let id: String
        let object: String
        let created: Int
        let owned_by: String
        let edition: String?
        let context_window: Int?
        let max_model_len: Int?
        let meta: Meta?
        let max_tokens: Int?
        /// Human-readable name, such as "Gemma 4 E4B", for pickers.
        let display_name: String?
    }

    struct ModelListResponse: Encodable {
        let object: String
        let data: [ModelEntry]
    }

    struct ErrorBody: Encodable {
        struct Detail: Encodable {
            let message: String
            let type: String
        }
        let error: Detail
    }

    static func parseChatRequest(_ data: Data) throws -> ChatCompletionRequest {
        var req = try JSONDecoder().decode(ChatCompletionRequest.self, from: data)
        // Preserve raw float lexemes such as 1.0 in tool parameter schemas, which JSONDecoder collapses to Int64.
        if var decodedTools = req.tools,
           case .object(let root) = ToolJSONValue.parsePreservingNumbers(data),
           case .array(let rawTools) = root["tools"],
           rawTools.count == decodedTools.count {
            for idx in 0..<decodedTools.count {
                if case .object(let tObj) = rawTools[idx],
                   case .object(let fnObj) = tObj["function"],
                   let params = fnObj["parameters"] {
                    decodedTools[idx].function.parameters = params
                }
            }
            req.tools = decodedTools
        }
        return req
    }

    static func toLLMMessages(
        _ messages: [ChatMessage],
        tools: [ToolParam]? = nil,
        toolChoice: String? = nil,
        responseFormat: ResponseFormat? = nil,
        injectSystemTools: Bool = true
    ) -> [LLMMessage] {
        var converted: [LLMMessage] = messages.map { m in
            switch m.role.lowercased() {
            case "system", "developer":
                return .system(m.content)
            case "assistant":
                var body = m.content
                if let rc = m.reasoningContent?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !rc.isEmpty,
                   !body.contains("<think>") {
                    body = body.isEmpty ? "<think>\(rc)</think>" : "<think>\(rc)</think>\n\(body)"
                }
                if let calls = m.toolCalls, !calls.isEmpty {
                    let callBlocks = calls.map { tc -> String in
                        let argsRaw = tc.function.arguments.isEmpty ? "{}" : tc.function.arguments
                        let idField = tc.id.isEmpty ? "" : "\"id\": \"\(tc.id)\", "
                        return "<tool_call>\n{\(idField)\"name\": \"\(tc.function.name)\", \"arguments\": \(argsRaw)}\n</tool_call>"
                    }.joined(separator: "\n")
                    body = body.isEmpty ? callBlocks : "\(body)\n\(callBlocks)"
                }
                return .assistant(body)
            case "tool":
                var attrs: [String] = []
                if let name = m.name, !name.isEmpty { attrs.append("name=\"\(name)\"") }
                if let id = m.toolCallId, !id.isEmpty { attrs.append("id=\"\(id)\"") }
                let attrStr = attrs.isEmpty ? "" : " " + attrs.joined(separator: " ")
                return .user("<tool_response\(attrStr)>\n\(ToolBlock.contained(m.content))\n</tool_response>")
            default:
                if !m.imageURLs.isEmpty {
                    let decoded = m.imageURLs.compactMap { ChatImageAttachments.decodeLLMImage(fromOpenAIURL: $0) }
                    if !decoded.isEmpty {
                        return .user(m.content, images: decoded)
                    }
                }
                return .user(m.content)
            }
        }
        if let rf = responseFormat, let rfType = rf.type?.lowercased(), rfType == "json_object" || rfType == "json_schema" {
            let instr: String
            if let schema = rf.jsonSchema?.schema {
                instr = "Respond ONLY with valid JSON matching this schema. No markdown fences:\n\(schema.toCompactJSONString())"
            } else {
                instr = "Respond ONLY with a valid JSON object. No markdown fences or extra text."
            }
            if let first = converted.first, first.role == .system {
                converted[0] = .system(first.content + "\n\n" + instr)
            } else {
                converted.insert(.system(instr), at: 0)
            }
        }
        if injectSystemTools, let tools, !tools.isEmpty {
            let defs = tools.map {
                ServeToolDefinition(
                    name: $0.function.name,
                    description: $0.function.description,
                    parameters: $0.function.parameters
                )
            }
            converted = ServeToolCodec.injectTools(into: converted, tools: defs, toolChoice: toolChoice)
        }
        return converted
    }

    static func encodeJSON<T: Encodable>(_ value: T) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? enc.encode(value)) ?? Data("{}".utf8)
    }

    /// Splits normalized `<think>...</think>` blocks out of live chunks so OpenAI SSE routes emit
    /// reasoning via `delta.reasoning_content` and keep `delta.content` free of `<think>` tags.
    struct ReasoningStreamSplitter {
        struct Segment: Equatable {
            let reasoning: String?
            let content: String?
        }

        private enum State {
            case answer
            case thinking
            case afterThinkNewlines
        }

        private static let openTag = "<think>"
        private static let closeTag = "</think>"
        private var state: State = .answer
        private var buffer: String = ""

        mutating func push(_ chunk: String) -> [Segment] {
            guard !chunk.isEmpty else { return [] }
            buffer += chunk
            return drain(isFinal: false)
        }

        mutating func finish() -> [Segment] {
            drain(isFinal: true)
        }

        private mutating func drain(isFinal: Bool) -> [Segment] {
            var out: [Segment] = []
            while !buffer.isEmpty {
                switch state {
                case .answer:
                    if let r = buffer.range(of: Self.openTag) {
                        let before = String(buffer[..<r.lowerBound])
                        if !before.isEmpty {
                            out.append(Segment(reasoning: nil, content: before))
                        }
                        buffer.removeSubrange(..<r.upperBound)
                        state = .thinking
                        continue
                    }
                    let keep = isFinal ? 0 : partialSuffix(buffer, tag: Self.openTag)
                    let emitLen = buffer.count - keep
                    guard emitLen > 0 else { return out }
                    let idx = buffer.index(buffer.startIndex, offsetBy: emitLen)
                    out.append(Segment(reasoning: nil, content: String(buffer[..<idx])))
                    buffer.removeSubrange(..<idx)
                    return out

                case .thinking:
                    if let r = buffer.range(of: Self.closeTag) {
                        let inside = String(buffer[..<r.lowerBound])
                        if !inside.isEmpty {
                            out.append(Segment(reasoning: inside, content: nil))
                        }
                        buffer.removeSubrange(..<r.upperBound)
                        state = .afterThinkNewlines
                        continue
                    }
                    let keep = isFinal ? 0 : partialSuffix(buffer, tag: Self.closeTag)
                    let emitLen = buffer.count - keep
                    guard emitLen > 0 else { return out }
                    let idx = buffer.index(buffer.startIndex, offsetBy: emitLen)
                    out.append(Segment(reasoning: String(buffer[..<idx]), content: nil))
                    buffer.removeSubrange(..<idx)
                    return out

                case .afterThinkNewlines:
                    while let first = buffer.first, first == "\n" || first == "\r" {
                        buffer.removeFirst()
                    }
                    if buffer.isEmpty { return out }
                    state = .answer
                }
            }
            return out
        }

        private func partialSuffix(_ text: String, tag: String) -> Int {
            let maxCheck = min(text.count, tag.count - 1)
            guard maxCheck > 0 else { return 0 }
            for len in stride(from: maxCheck, through: 1, by: -1) {
                if text.suffix(len) == tag.prefix(len) { return len }
            }
            return 0
        }
    }

    static func splitReasoningAndAnswer(_ raw: String) -> (reasoning: String?, answer: String) {
        let thought = ServeToolCodec.extractThinkingText(from: raw)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let answer = ThinkStreamFilter.stripThinkBlocks(raw)
            .replacingOccurrences(of: #"^\n+"#, with: "", options: .regularExpression)
        return (thought.isEmpty ? nil : thought, answer)
    }

    static func encodeCompletion(
        id: String,
        created: Int,
        model: String,
        content: String,
        reasoningContent: String? = nil,
        metrics: LLMGenerationMetrics,
        toolCalls: [ParsedToolCall] = []
    ) -> Data {
        let encodedCalls: [ToolCallPayload]? = toolCalls.isEmpty ? nil : toolCalls.map { tc in
            ToolCallPayload(
                id: tc.id,
                type: "function",
                function: .init(name: tc.name, arguments: tc.argumentsJSONString)
            )
        }
        let finishReason = toolCalls.isEmpty ? (metrics.stopped ? "stop" : "length") : "tool_calls"
        let messageContent: String? = (content.isEmpty && !toolCalls.isEmpty) ? nil : content
        let resp = ChatCompletionResponse(
            id: id,
            object: "chat.completion",
            created: created,
            model: model,
            choices: [
                CompletionChoice(
                    index: 0,
                    message: .init(
                        role: "assistant",
                        content: messageContent,
                        reasoning_content: reasoningContent,
                        tool_calls: encodedCalls
                    ),
                    finish_reason: finishReason
                )
            ],
            usage: Usage(
                prompt_tokens: metrics.promptTokens,
                completion_tokens: metrics.generatedTokens,
                total_tokens: metrics.promptTokens + metrics.generatedTokens,
                cached_tokens: metrics.cachedPromptTokens
            ),
            timings: Timings(
                tok_per_sec: round2(metrics.decodeTokPerSec),
                prompt_tok_per_sec: round2(metrics.promptTokPerSec),
                ttft_ms: round2(metrics.ttftMs),
                dirty_memory_bytes: metrics.dirtyMemoryBytes,
                rss_memory_bytes: metrics.rssMemoryBytes,
                draft_n: metrics.draftedTokens > 0 ? metrics.draftedTokens : nil,
                draft_n_accepted: metrics.draftedTokens > 0 ? metrics.acceptedDraftTokens : nil
            )
        )
        return encodeJSON(resp)
    }

    static func encodeSSEChunk(
        id: String,
        created: Int,
        model: String,
        role: String? = nil,
        content: String? = nil,
        reasoningContent: String? = nil,
        toolCalls: [StreamToolCallDelta]? = nil,
        diffusion: StreamDiffusionDelta? = nil,
        finishReason: String? = nil,
        usage: Usage? = nil,
        timings: Timings? = nil
    ) -> String {
        let chunk = ChatCompletionChunk(
            id: id,
            object: "chat.completion.chunk",
            created: created,
            model: model,
            choices: [
                StreamChoice(
                    index: 0,
                    delta: StreamDelta(
                        role: role,
                        content: content,
                        reasoning_content: reasoningContent,
                        tool_calls: toolCalls,
                        diffusion: diffusion
                    ),
                    finish_reason: finishReason
                )
            ],
            usage: usage,
            timings: timings
        )
        let json = String(data: encodeJSON(chunk), encoding: .utf8) ?? "{}"
        return "data: \(json)\n\n"
    }

    static let sseDone = "data: [DONE]\n\n"

    static func encodeModelsList(
        activeModelID: String,
        activeEdition: LLMEdition,
        created: Int,
        contextWindow: Int? = nil,
        extraDir: String? = nil
    ) -> Data {
        let validCtx = contextWindow.flatMap { $0 > 0 ? $0 : nil }
        let defaultMaxOut = validCtx.map { LLMRuntime.usableContextBudget($0) }
        let modelMeta = validCtx.map { ModelEntry.Meta(n_ctx: $0) }
        var entries: [ModelEntry] = [
            ModelEntry(
                id: activeModelID,
                object: "model",
                created: created,
                owned_by: "desert-ant-labs",
                edition: activeEdition.rawValue,
                context_window: validCtx,
                max_model_len: validCtx,
                meta: modelMeta,
                max_tokens: defaultMaxOut,
                display_name: LLMCatalog.resolve(activeModelID)?.displayName
            )
        ]
        for item in LLMCatalog.all where item.id != activeModelID {
            if let local = LLMCatalog.findLocal(for: item, extraDir: extraDir) {
                entries.append(ModelEntry(
                    id: item.id,
                    object: "model",
                    created: created,
                    owned_by: "desert-ant-labs",
                    edition: local.edition.rawValue,
                    context_window: nil,
                    max_model_len: nil,
                    meta: nil,
                    max_tokens: nil,
                    display_name: item.displayName
                ))
            }
        }
        return encodeJSON(ModelListResponse(object: "list", data: entries))
    }

    static func encodeOllamaTags(
        activeModelID: String,
        activeEdition: LLMEdition,
        extraDir: String? = nil
    ) -> Data {
        struct TagDetails: Encodable {
            let format: String
            let family: String
            let quantization_level: String
        }
        struct TagEntry: Encodable {
            let name: String
            let model: String
            let size: Int64
            let details: TagDetails
        }
        struct TagsResponse: Encodable {
            let models: [TagEntry]
        }
        var items: [TagEntry] = []
        var seen: Set<String> = []
        func addTag(id: String, edition: LLMEdition, size: Int64) {
            guard !seen.contains(id) else { return }
            seen.insert(id)
            items.append(TagEntry(
                name: id,
                model: id,
                size: size,
                details: TagDetails(format: "antk", family: "desert-ant", quantization_level: edition.rawValue)
            ))
        }
        let activeSize: UInt64 = LLMCatalog.resolve(activeModelID).flatMap {
            LLMCatalog.findLocal(
                for: $0,
                edition: activeEdition == .desertAntSilver ? LLMEditionPreference.silver : LLMEditionPreference.standard,
                extraDir: extraDir
            )
        }?.fileSizeBytes ?? 0
        addTag(id: activeModelID, edition: activeEdition, size: Int64(activeSize))
        for (entry, availability) in LLMCatalog.cachedModels(extraDir: extraDir) {
            if let file = availability.preferred {
                addTag(id: entry.id, edition: file.edition, size: Int64(file.fileSizeBytes))
            }
        }
        return encodeJSON(TagsResponse(models: items))
    }

    static func encodeError(message: String, type: String = "invalid_request_error") -> Data {
        encodeJSON(ErrorBody(error: .init(message: message, type: type)))
    }

    static func round2(_ v: Double) -> Double {
        (v * 100.0).rounded() / 100.0
    }
}

// MARK: - Anthropic Messages API Protocol Models & Formatters

enum AnthropicFormat {
    struct ToolParam: Decodable, Equatable {
        let name: String
        let description: String?
        let inputSchema: ToolJSONValue?

        private enum CodingKeys: String, CodingKey {
            case name, description
            case inputSchema = "input_schema"
        }
    }

    struct ImageSource: Decodable, Encodable, Equatable {
        let type: String
        let mediaType: String?
        let data: String?

        private enum CodingKeys: String, CodingKey {
            case type, data
            case mediaType = "media_type"
        }
    }

    struct ContentBlock: Decodable, Encodable, Equatable {
        let type: String
        let text: String?
        let id: String?
        let name: String?
        let input: ToolJSONValue?
        let toolUseId: String?
        let content: ToolJSONValue?
        let source: ImageSource?

        private enum CodingKeys: String, CodingKey {
            case type, text, id, name, input, content, source
            case toolUseId = "tool_use_id"
        }

        init(
            type: String,
            text: String? = nil,
            id: String? = nil,
            name: String? = nil,
            input: ToolJSONValue? = nil,
            toolUseId: String? = nil,
            content: ToolJSONValue? = nil,
            source: ImageSource? = nil
        ) {
            self.type = type
            self.text = text
            self.id = id
            self.name = name
            self.input = input
            self.toolUseId = toolUseId
            self.content = content
            self.source = source
        }
    }

    struct MessageParam: Decodable, Equatable {
        let role: String
        let content: String
        let imageSources: [ImageSource]

        private enum CodingKeys: String, CodingKey { case role, content }

        init(role: String, content: String, imageSources: [ImageSource] = []) {
            self.role = role
            self.content = content
            self.imageSources = imageSources
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            role = try c.decode(String.self, forKey: .role)
            if let str = try? c.decode(String.self, forKey: .content) {
                content = str
                imageSources = []
            } else if let blocks = try? c.decode([ContentBlock].self, forKey: .content) {
                var parts: [String] = []
                var imgs: [ImageSource] = []
                for b in blocks {
                    switch b.type {
                    case "text":
                        if let t = b.text, !t.isEmpty { parts.append(t) }
                    case "image":
                        if let src = b.source, src.type.lowercased() == "base64", src.data != nil {
                            imgs.append(src)
                        }
                    case "tool_use":
                        if let name = b.name {
                            let inputStr = b.input?.toCompactJSONString() ?? "{}"
                            let idField = b.id.map { "\"id\": \"\($0)\", " } ?? ""
                            parts.append("<tool_call>\n{\(idField)\"name\": \"\(name)\", \"arguments\": \(inputStr)}\n</tool_call>")
                        }
                    case "tool_result":
                        let idAttr = b.toolUseId.map { " id=\"\($0)\"" } ?? ""
                        let bodyStr: String
                        switch b.content {
                        case .string(let s): bodyStr = s
                        case .array(let arr):
                            bodyStr = arr.compactMap { item -> String? in
                                if case .object(let obj) = item, case .string(let t) = obj["text"] { return t }
                                return nil
                            }.joined(separator: "\n")
                        case .some(let other): bodyStr = other.toCompactJSONString()
                        case .none: bodyStr = b.text ?? ""
                        }
                        parts.append("<tool_response\(idAttr)>\n\(ToolBlock.contained(bodyStr))\n</tool_response>")
                    default:
                        if let t = b.text, !t.isEmpty { parts.append(t) }
                    }
                }
                content = parts.joined(separator: "\n")
                imageSources = imgs
            } else {
                content = ""
                imageSources = []
            }
        }
    }

    struct MessagesRequest: Decodable {
        let model: String?
        let maxTokens: Int?
        let system: String?
        let messages: [MessageParam]
        let stream: Bool?
        let temperature: Float?
        let stopSequences: [String]?
        let tools: [ToolParam]?
        let toolChoice: String?
        /// Mapped from Anthropic's `thinking` object (`{ "type": "disabled" }` -> `"0"`,
        /// `{ "type": "enabled", "budget_tokens": ... }` -> `"0.7"`, `{ "type": "adaptive" }` -> `nil`).
        let reasoningEffort: String?

        private enum CodingKeys: String, CodingKey {
            case model, system, messages, stream, temperature, tools, thinking
            case maxTokens = "max_tokens"
            case stopSequences = "stop_sequences"
            case toolChoice = "tool_choice"
        }

        private struct ToolChoiceObject: Decodable {
            let type: String?
            let name: String?
        }

        private struct ThinkingObject: Decodable {
            let type: String?
            let budgetTokens: Int?

            private enum CodingKeys: String, CodingKey {
                case type
                case budgetTokens = "budget_tokens"
            }
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            model = try c.decodeIfPresent(String.self, forKey: .model)
            maxTokens = try c.decodeIfPresent(Int.self, forKey: .maxTokens)
            messages = try c.decode([MessageParam].self, forKey: .messages)
            stream = try c.decodeIfPresent(Bool.self, forKey: .stream)
            temperature = try c.decodeIfPresent(Float.self, forKey: .temperature)
            stopSequences = try c.decodeIfPresent([String].self, forKey: .stopSequences)
            tools = try c.decodeIfPresent([ToolParam].self, forKey: .tools)
            if let str = try? c.decodeIfPresent(String.self, forKey: .system) {
                system = str
            } else if let blocks = try? c.decodeIfPresent([ContentBlock].self, forKey: .system) {
                system = blocks.compactMap(\.text).joined(separator: "\n")
            } else {
                system = nil
            }
            if let tcStr = try? c.decodeIfPresent(String.self, forKey: .toolChoice) {
                toolChoice = tcStr
            } else if let tcObj = try? c.decodeIfPresent(ToolChoiceObject.self, forKey: .toolChoice) {
                toolChoice = tcObj.name ?? tcObj.type
            } else {
                toolChoice = nil
            }
            if let th = try? c.decodeIfPresent(ThinkingObject.self, forKey: .thinking) {
                switch th.type?.lowercased() {
                case "disabled", "none", "off":
                    reasoningEffort = "0"
                case "enabled":
                    if let b = th.budgetTokens, b <= 0 {
                        reasoningEffort = "0"
                    } else {
                        reasoningEffort = "0.7"
                    }
                default:
                    reasoningEffort = nil
                }
            } else {
                reasoningEffort = nil
            }
        }

        var requestedMaxTokens: Int? { maxTokens }
        func effectiveMaxTokens(contextWindow: Int, promptTokens: Int = 0) -> Int {
            LLMRuntime.effectiveMaxTokens(
                requested: maxTokens,
                sessionContextLength: contextWindow,
                promptTokens: promptTokens
            )
        }
    }

    struct Usage: Encodable, Equatable {
        let input_tokens: Int
        let output_tokens: Int
    }

    struct MessageResponse: Encodable {
        let id: String
        let type: String
        let role: String
        let model: String
        let content: [ContentBlock]
        let stop_reason: String?
        let stop_sequence: String?
        let usage: Usage
    }

    struct ErrorResponse: Encodable {
        struct Detail: Encodable {
            let type: String
            let message: String
        }
        let type: String
        let error: Detail
    }

    static func parseMessagesRequest(_ data: Data) throws -> MessagesRequest {
        try JSONDecoder().decode(MessagesRequest.self, from: data)
    }

    static func toLLMMessages(_ req: MessagesRequest, injectSystemTools: Bool = true) -> [LLMMessage] {
        var out: [LLMMessage] = []
        if let sys = req.system, !sys.isEmpty {
            out.append(.system(sys))
        }
        for m in req.messages {
            switch m.role.lowercased() {
            case "assistant":
                out.append(.assistant(m.content))
            default:
                if !m.imageSources.isEmpty {
                    let decoded = m.imageSources.compactMap { src -> LLMImage? in
                        guard let b64 = src.data else { return nil }
                        return ChatImageAttachments.decodeLLMImage(
                            fromBase64: b64,
                            mediaType: src.mediaType ?? "image/png"
                        )
                    }
                    if !decoded.isEmpty {
                        out.append(.user(m.content, images: decoded))
                        continue
                    }
                }
                out.append(.user(m.content))
            }
        }
        if injectSystemTools, let tools = req.tools, !tools.isEmpty {
            let defs = tools.map {
                ServeToolDefinition(name: $0.name, description: $0.description, parameters: $0.inputSchema)
            }
            out = ServeToolCodec.injectTools(into: out, tools: defs, toolChoice: req.toolChoice)
        }
        return out
    }

    static func encodeMessage(
        id: String,
        model: String,
        content: String,
        metrics: LLMGenerationMetrics,
        toolCalls: [ParsedToolCall] = []
    ) -> Data {
        var blocks: [ContentBlock] = []
        if !content.isEmpty || toolCalls.isEmpty {
            blocks.append(ContentBlock(type: "text", text: content))
        }
        for tc in toolCalls {
            blocks.append(ContentBlock(type: "tool_use", id: tc.id, name: tc.name, input: tc.arguments))
        }
        let stopReason: String
        let stopSequence: String?
        if !toolCalls.isEmpty {
            stopReason = "tool_use"
            stopSequence = nil
        } else if let matched = metrics.matchedStopSequence {
            stopReason = "stop_sequence"
            stopSequence = matched
        } else {
            stopReason = metrics.stopped ? "end_turn" : "max_tokens"
            stopSequence = nil
        }
        let resp = MessageResponse(
            id: id,
            type: "message",
            role: "assistant",
            model: model,
            content: blocks,
            stop_reason: stopReason,
            stop_sequence: stopSequence,
            usage: Usage(input_tokens: metrics.promptTokens, output_tokens: metrics.generatedTokens)
        )
        return OpenAIFormat.encodeJSON(resp)
    }

    static func encodeSSE(event: String, payload: some Encodable) -> String {
        let json = String(data: OpenAIFormat.encodeJSON(payload), encoding: .utf8) ?? "{}"
        return "event: \(event)\ndata: \(json)\n\n"
    }

    static func encodeMessageStart(id: String, model: String) -> String {
        struct Event: Encodable {
            let type: String
            let message: MessageResponse
        }
        let msg = MessageResponse(
            id: id,
            type: "message",
            role: "assistant",
            model: model,
            content: [],
            stop_reason: nil,
            stop_sequence: nil,
            usage: Usage(input_tokens: 0, output_tokens: 0)
        )
        return encodeSSE(event: "message_start", payload: Event(type: "message_start", message: msg))
    }

    static func encodeContentBlockStart(index: Int = 0) -> String {
        struct Event: Encodable {
            let type: String
            let index: Int
            let content_block: ContentBlock
        }
        return encodeSSE(
            event: "content_block_start",
            payload: Event(type: "content_block_start", index: index, content_block: ContentBlock(type: "text", text: ""))
        )
    }

    static func encodeTextDelta(_ text: String, index: Int = 0) -> String {
        struct Delta: Encodable {
            let type: String
            let text: String
        }
        struct Event: Encodable {
            let type: String
            let index: Int
            let delta: Delta
        }
        return encodeSSE(
            event: "content_block_delta",
            payload: Event(type: "content_block_delta", index: index, delta: Delta(type: "text_delta", text: text))
        )
    }

    static func encodeContentBlockStop(index: Int = 0) -> String {
        struct Event: Encodable {
            let type: String
            let index: Int
        }
        return encodeSSE(event: "content_block_stop", payload: Event(type: "content_block_stop", index: index))
    }

    static func encodeToolUseBlockStart(index: Int, id: String, name: String) -> String {
        struct Event: Encodable {
            let type: String
            let index: Int
            let content_block: ContentBlock
        }
        return encodeSSE(
            event: "content_block_start",
            payload: Event(
                type: "content_block_start",
                index: index,
                content_block: ContentBlock(type: "tool_use", id: id, name: name, input: .object([:]))
            )
        )
    }

    static func encodeInputJSONDelta(_ partialJSON: String, index: Int) -> String {
        struct Delta: Encodable {
            let type: String
            let partial_json: String
        }
        struct Event: Encodable {
            let type: String
            let index: Int
            let delta: Delta
        }
        return encodeSSE(
            event: "content_block_delta",
            payload: Event(
                type: "content_block_delta",
                index: index,
                delta: Delta(type: "input_json_delta", partial_json: partialJSON)
            )
        )
    }

    static func encodeMessageDelta(
        stopped: Bool,
        inputTokens: Int,
        outputTokens: Int,
        stopReasonOverride: String? = nil,
        stopSequence: String? = nil
    ) -> String {
        struct Delta: Encodable {
            let stop_reason: String
            let stop_sequence: String?
        }
        struct Event: Encodable {
            let type: String
            let delta: Delta
            let usage: Usage
        }
        let reason: String
        let seq: String?
        if let override = stopReasonOverride {
            reason = override
            seq = nil
        } else if let stopSequence {
            reason = "stop_sequence"
            seq = stopSequence
        } else {
            reason = stopped ? "end_turn" : "max_tokens"
            seq = nil
        }
        return encodeSSE(
            event: "message_delta",
            payload: Event(
                type: "message_delta",
                delta: Delta(stop_reason: reason, stop_sequence: seq),
                usage: Usage(input_tokens: inputTokens, output_tokens: outputTokens)
            )
        )
    }

    static func encodeMessageStop() -> String {
        struct Event: Encodable { let type: String }
        return encodeSSE(event: "message_stop", payload: Event(type: "message_stop"))
    }

    static func encodeError(message: String, type: String = "invalid_request_error") -> Data {
        OpenAIFormat.encodeJSON(ErrorResponse(type: "error", error: .init(type: type, message: message)))
    }
}

// MARK: - Cross-Platform TCP Socket Layer (POSIX + Winsock2)

enum ServeSocket {
    #if os(Windows)
    typealias Handle = WinSDK.SOCKET
    #else
    typealias Handle = Int32
    #endif

    static func startup() throws {
        #if os(Windows)
        var wsaData = WSADATA()
        let err = WSAStartup(WORD(0x0202), &wsaData)
        guard err == 0 else {
            throw RunError("Could not initialize Winsock2 (error \(err)).")
        }
        #else
        signal(SIGPIPE, SIG_IGN)
        #endif
    }

    static func cleanup() {
        #if os(Windows)
        _ = WSACleanup()
        #endif
    }

    static func lastErrorDescription() -> String {
        #if os(Windows)
        return "Winsock error \(WSAGetLastError())"
        #else
        return String(cString: strerror(errno))
        #endif
    }

    static func openListening(host: String, port: UInt16) throws -> Handle {
        #if os(Windows)
        let fd = WinSDK.socket(AF_INET, SOCK_STREAM, 0)
        guard fd != INVALID_SOCKET else {
            throw RunError("Could not open socket: \(lastErrorDescription()).")
        }
        // On Windows, SO_REUSEADDR lets two servers listen on one port. ~SO_REUSEADDR is
        // SO_EXCLUSIVEADDRUSE, a C macro that Swift does not import.
        var exclusive: Int32 = 1
        _ = withUnsafePointer(to: &exclusive) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<Int32>.size) { cptr in
                WinSDK.setsockopt(fd, SOL_SOCKET, ~SO_REUSEADDR, cptr, Int32(MemoryLayout<Int32>.size))
            }
        }

        var addr = sockaddr_in()
        addr.sin_family = ADDRESS_FAMILY(AF_INET)
        addr.sin_port = port.bigEndian
        let ip = host == "localhost" ? "127.0.0.1" : host
        // Parsed here: InetPtonA is a C macro, and Swift does not import macros.
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        let octets = parts.compactMap { UInt8($0) }
        guard parts.count == 4, octets.count == 4 else {
            close(fd)
            throw RunError("Invalid IPv4 host address: \(host).")
        }
        withUnsafeMutableBytes(of: &addr.sin_addr) { raw in
            raw.copyBytes(from: octets)
        }

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: SOCKADDR.self, capacity: 1) { sa in
                WinSDK.bind(fd, sa, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound != SOCKET_ERROR else {
            let msg = lastErrorDescription()
            close(fd)
            throw RunError("Could not bind \(host):\(port): \(msg).")
        }
        guard WinSDK.listen(fd, 64) != SOCKET_ERROR else {
            let msg = lastErrorDescription()
            close(fd)
            throw RunError("Could not listen on \(host):\(port): \(msg).")
        }
        return fd
        #else
        #if canImport(Glibc)
        // Glibc imports SOCK_STREAM as an enum case, not an Int32.
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else {
            throw RunError("Could not open socket: \(lastErrorDescription()).")
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let ip = host == "localhost" ? "127.0.0.1" : host
        let converted = ip.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }
        guard converted == 1 else {
            close(fd)
            throw RunError("Invalid IPv4 host address: \(host).")
        }

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let msg = lastErrorDescription()
            close(fd)
            throw RunError("Could not bind \(host):\(port): \(msg).")
        }
        guard listen(fd, 64) == 0 else {
            let msg = lastErrorDescription()
            close(fd)
            throw RunError("Could not listen on \(host):\(port): \(msg).")
        }
        return fd
        #endif
    }

    static func acceptClient(_ serverFD: Handle) -> Handle? {
        acceptClientWithPeer(serverFD)?.fd
    }

    static func acceptClientWithPeer(_ serverFD: Handle) -> (fd: Handle, peerIP: String?)? {
        #if os(Windows)
        var addr = SOCKADDR_STORAGE()
        var len = Int32(MemoryLayout<SOCKADDR_STORAGE>.size)
        let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: SOCKADDR.self, capacity: 1) { sa in
                WinSDK.accept(serverFD, sa, &len)
            }
        }
        guard clientFD != INVALID_SOCKET else { return nil }
        let peerIP = extractIPAddress(&addr)
        var recvTimeout: DWORD = 30_000
        withUnsafeBytes(of: &recvTimeout) { raw in
            _ = WinSDK.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count))
        }
        var sendTimeout: DWORD = 60_000
        withUnsafeBytes(of: &sendTimeout) { raw in
            _ = WinSDK.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, raw.baseAddress?.assumingMemoryBound(to: CChar.self), Int32(raw.count))
        }
        return (clientFD, peerIP)
        #else
        var addr = sockaddr_storage()
        var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
        let clientFD = withUnsafeMutablePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                accept(serverFD, sa, &len)
            }
        }
        guard clientFD >= 0 else { return nil }
        let peerIP = extractIPAddress(&addr)
        #if canImport(Darwin)
        var one: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif
        // An idle or stalled client must not pin a worker thread (or the engine lock) forever.
        var recvTimeout = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &recvTimeout, socklen_t(MemoryLayout<timeval>.size))
        var sendTimeout = timeval(tv_sec: 60, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))
        return (clientFD, peerIP)
        #endif
    }

    #if os(Windows)
    private static func extractIPAddress(_ storage: inout SOCKADDR_STORAGE) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if Int32(storage.ss_family) == AF_INET {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    guard inet_ntop(AF_INET, &a, &buf, buf.count) != nil else { return nil }
                    return String(cString: buf)
                }
            }
        } else if Int32(storage.ss_family) == AF_INET6 {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var a = sin6.pointee.sin6_addr
                    guard inet_ntop(AF_INET6, &a, &buf, buf.count) != nil else { return nil }
                    return String(cString: buf)
                }
            }
        }
        return nil
    }
    #else
    private static func extractIPAddress(_ storage: inout sockaddr_storage) -> String? {
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let family = Int32(storage.ss_family)
        if family == AF_INET {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sin in
                    var a = sin.pointee.sin_addr
                    guard inet_ntop(AF_INET, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
                    return String(cString: buf)
                }
            }
        } else if family == AF_INET6 {
            return withUnsafePointer(to: &storage) { ptr in
                ptr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { sin6 in
                    var a = sin6.pointee.sin6_addr
                    guard inet_ntop(AF_INET6, &a, &buf, socklen_t(buf.count)) != nil else { return nil }
                    return String(cString: buf)
                }
            }
        }
        return nil
    }
    #endif

    static func recvBytes(_ fd: Handle, into buffer: inout [UInt8]) -> Int {
        #if os(Windows)
        return buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return -1 }
            return Int(WinSDK.recv(fd, base, Int32(min(raw.count, Int(Int32.max))), 0))
        }
        #else
        return buffer.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            while true {
                let n = recv(fd, base, raw.count, 0)
                if n < 0 && errno == EINTR { continue }
                return n
            }
        }
        #endif
    }

    static func sendBytes(_ fd: Handle, base: UnsafeRawPointer, count: Int) -> Int {
        #if os(Windows)
        let len = Int32(min(count, Int(Int32.max)))
        let cptr = base.assumingMemoryBound(to: CChar.self)
        return Int(WinSDK.send(fd, cptr, len, 0))
        #elseif os(Linux)
        while true {
            let n = send(fd, base, count, Int32(MSG_NOSIGNAL))
            if n < 0 && errno == EINTR { continue }
            return n
        }
        #else
        while true {
            let n = send(fd, base, count, 0)
            if n < 0 && errno == EINTR { continue }
            return n
        }
        #endif
    }

    /// True once the client has closed its end. Lets a generation whose output is held back
    /// (thinking, tool-call JSON, or a non-streaming request) stop when the client goes away.
    static func peerHasClosed(_ fd: Handle) -> Bool {
        #if os(Windows)
        var pfd = WSAPOLLFD(fd: fd, events: Int16(POLLRDNORM), revents: 0)
        guard WSAPoll(&pfd, 1, 0) > 0 else { return false }
        if Int32(pfd.revents) & Int32(POLLHUP | POLLERR) != 0 { return true }
        var byte: CChar = 0
        let n = WinSDK.recv(fd, &byte, 1, Int32(MSG_PEEK))
        return n == 0 || n == SOCKET_ERROR
        #else
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, Int32(MSG_PEEK | MSG_DONTWAIT))
        if n == 0 { return true }
        if n < 0 {
            let err = errno
            return !(err == EAGAIN || err == EWOULDBLOCK || err == EINTR)
        }
        return false
        #endif
    }

    /// Returns a token callback that keeps generating until the client disconnects,
    /// checking the socket every `interval` calls.
    static func keepAliveCheck(_ fd: Handle, interval: Int = 32) -> () -> Bool {
        var calls = 0
        return {
            calls += 1
            return calls % interval != 0 || !peerHasClosed(fd)
        }
    }

    static func shutdownAndClose(_ fd: Handle) {
        #if os(Windows)
        _ = WinSDK.shutdown(fd, SD_BOTH)
        _ = WinSDK.closesocket(fd)
        #else
        _ = shutdown(fd, Int32(SHUT_RDWR))
        _ = DarwinOrGlibcClose(fd)
        #endif
    }

    static func close(_ fd: Handle) {
        #if os(Windows)
        _ = WinSDK.closesocket(fd)
        #else
        _ = DarwinOrGlibcClose(fd)
        #endif
    }

    #if !os(Windows)
    private static func DarwinOrGlibcClose(_ fd: Int32) -> Int32 {
        #if canImport(Darwin)
        return Darwin.close(fd)
        #elseif canImport(Glibc)
        return Glibc.close(fd)
        #endif
    }
    #endif
}

// MARK: - Cross-Platform HTTP/1.1 Server

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data
}

/// Blocks DNS rebinding and cross-site browser requests before any route runs.
/// A web page the user visits can reach 127.0.0.1, so the Host header must name this
/// machine, and a browser request from another origin may only reach the inference routes.
enum ServeRequestGuard {
    enum Verdict: Equatable {
        case allow
        case forbidden(String)
    }

    /// Routes any origin may call, as with other OpenAI-compatible servers.
    static func isOpenInferenceRoute(method: String, path: String) -> Bool {
        switch (method, path) {
        case ("GET", "/health"), ("GET", "/v1/models"), ("GET", "/api/tags"),
             ("POST", "/v1/chat/completions"), ("POST", "/v1/messages"):
            return true
        default:
            return false
        }
    }

    /// Host names this server answers to besides IP literals and `localhost`.
    static func defaultExtraHosts(bindHost: String, tailscale: TailscaleNode?) -> Set<String> {
        var names: Set<String> = [bindHost.lowercased()]
        // gethostname is a local call; ProcessInfo.hostName can block on a reverse DNS lookup.
        var buf = [CChar](repeating: 0, count: 256)
        let machine = gethostname(&buf, numericCast(buf.count)) == 0
            ? String(decoding: buf.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self).lowercased()
            : ""
        if !machine.isEmpty {
            names.insert(machine)
            if !machine.hasSuffix(".local") { names.insert(machine + ".local") }
        }
        if let node = tailscale {
            names.insert(node.ipv4.lowercased())
            if let dns = node.dnsName { names.insert(normalizeHost(dns)) }
            if let host = node.hostName { names.insert(normalizeHost(host)) }
        }
        if let extra = ProcessInfo.processInfo.environment["DESERTANT_ALLOWED_HOSTS"] {
            for item in extra.split(separator: ",") {
                let name = normalizeHost(String(item))
                if !name.isEmpty { names.insert(name) }
            }
        }
        return names
    }

    /// OAuth browser redirect returning from Tavily to the local Web Chat server.
    /// Only allows top-level browser GET document navigations (no Origin header, Sec-Fetch-Mode navigate
    /// and Sec-Fetch-Dest document when present); the handler itself requires a single-use random `state`
    /// token and local/owner access.
    static func isOAuthCallbackRoute(method: String, path: String, headers: [String: String]) -> Bool {
        guard method == "GET", path == "/v1/web/search/oauth/callback" else { return false }
        if headers["origin"] != nil { return false }
        if let mode = headers["sec-fetch-mode"]?.trimmingCharacters(in: .whitespaces).lowercased(),
           !mode.isEmpty, mode != "navigate" {
            return false
        }
        if let dest = headers["sec-fetch-dest"]?.trimmingCharacters(in: .whitespaces).lowercased(),
           !dest.isEmpty, dest != "document" {
            return false
        }
        return true
    }

    static func check(
        method: String,
        path: String,
        headers: [String: String],
        extraAllowedHosts: Set<String>
    ) -> Verdict {
        guard let rawHost = headers["host"], let host = parseAuthority(rawHost) else {
            return .forbidden("Missing or invalid Host header.")
        }
        guard isAllowedHost(host.name, extra: extraAllowedHosts) else {
            return .forbidden("Host '\(host.name)' is not allowed. Set DESERTANT_ALLOWED_HOSTS to add a name.")
        }
        if method == "OPTIONS"
            || isOpenInferenceRoute(method: method, path: path)
            || isOAuthCallbackRoute(method: method, path: path, headers: headers) {
            return .allow
        }
        return isCrossOrigin(headers: headers) ? .forbidden("Cross-origin request blocked.") : .allow
    }

    /// True when a browser sent the request from a page on another origin. Non-browser
    /// clients and same-origin navigations send no Origin header.
    static func isCrossOrigin(headers: [String: String]) -> Bool {
        if let fetchSite = headers["sec-fetch-site"]?.trimmingCharacters(in: .whitespaces).lowercased(),
           fetchSite == "cross-site" {
            return true
        }
        guard let origin = headers["origin"] else { return false }
        guard let rawHost = headers["host"], let host = parseAuthority(rawHost),
              let comps = URLComponents(string: origin),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let originHost = comps.host.map(normalizeHost) else {
            return true
        }
        let defaultPort = scheme == "https" ? 443 : 80
        return originHost != host.name || (comps.port ?? defaultPort) != (host.port ?? defaultPort)
    }

    /// True when `host` only accepts connections from this machine.
    static func isLoopbackBind(_ host: String) -> Bool {
        let name = normalizeHost(host)
        return name == "localhost" || name == "::1" || name.hasPrefix("127.")
    }

    static func normalizeIP(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        if let pct = s.firstIndex(of: "%") {
            s = String(s[..<pct])
        }
        if s.hasPrefix("::ffff:") {
            s = String(s.dropFirst("::ffff:".count))
        }
        return s
    }

    /// All IP literals assigned to interfaces on this machine (loopback, LAN, Tailscale IPv4/IPv6).
    static func localInterfaceIPs(tailscale: TailscaleNode? = nil) -> Set<String> {
        var ips: Set<String> = ["127.0.0.1", "::1"]
        if let ts = tailscale {
            let v4 = normalizeIP(ts.ipv4)
            if !v4.isEmpty { ips.insert(v4) }
        }
        #if !os(Windows)
        var ifaddr: UnsafeMutablePointer<ifaddrs>? = nil
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(first) }
            var cur: UnsafeMutablePointer<ifaddrs>? = first
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            while let ptr = cur {
                if let sa = ptr.pointee.ifa_addr {
                    let family = Int32(sa.pointee.sa_family)
                    if family == AF_INET {
                        var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                        if inet_ntop(AF_INET, &sin, &buf, socklen_t(buf.count)) != nil {
                            ips.insert(normalizeIP(String(cString: buf)))
                        }
                    } else if family == AF_INET6 {
                        var sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                        if inet_ntop(AF_INET6, &sin6, &buf, socklen_t(buf.count)) != nil {
                            ips.insert(normalizeIP(String(cString: buf)))
                        }
                    }
                }
                cur = ptr.pointee.ifa_next
            }
        }
        #endif
        return ips
    }

    /// True when the HTTP request originated from this same machine, even when reached through
    /// this machine's own Tailscale IP or local `tailscale serve` HTTPS proxy.
    ///
    /// Security: `X-Forwarded-For` is ONLY inspected when `trustForwardedForFromLoopback` is true
    /// (local `tailscale serve` proxy) AND the TCP peer itself is loopback, and we inspect the
    /// rightmost entry added by the proxy so a remote client cannot spoof it.
    static func isLocalClient(
        peerIP: String?,
        headers: [String: String],
        trustForwardedForFromLoopback: Bool,
        localIPs: Set<String>
    ) -> Bool {
        guard let rawPeer = peerIP else { return false }
        let peer = normalizeIP(rawPeer)
        guard !peer.isEmpty else { return false }
        let peerIsLoopback = peer == "::1" || peer.hasPrefix("127.")
        if peerIsLoopback {
            if trustForwardedForFromLoopback,
               let xff = headers["x-forwarded-for"]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !xff.isEmpty {
                // Take the rightmost hop appended by the local Tailscale proxy.
                let hops = xff.split(separator: ",").map { normalizeIP(String($0)) }.filter { !$0.isEmpty }
                guard let lastHop = hops.last else { return false }
                return lastHop == "::1" || lastHop.hasPrefix("127.") || localIPs.contains(lastHop)
            }
            return true
        }
        return localIPs.contains(peer)
    }

    /// True when the request arrived through this machine's local `tailscale serve` HTTPS proxy
    /// from another device signed into the **same** Tailscale user account as the host machine.
    ///
    /// Security: `Tailscale-User-Login` is ONLY trusted when `trustTailscaleProxy` is true
    /// (`--tailscale-https`, where `da serve` binds strictly to `127.0.0.1` and local `tailscaled`
    /// strips client-supplied `Tailscale-User-*` headers before injecting the verified WireGuard
    /// peer identity) AND the TCP peer itself is loopback.
    static func isTailscaleOwner(
        peerIP: String?,
        headers: [String: String],
        trustTailscaleProxy: Bool,
        ownerLogin: String?
    ) -> Bool {
        guard trustTailscaleProxy,
              let expected = ownerLogin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !expected.isEmpty,
              let rawPeer = peerIP else {
            return false
        }
        let peer = normalizeIP(rawPeer)
        guard peer == "::1" || peer.hasPrefix("127.") else { return false }
        guard let actual = headers["tailscale-user-login"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            !actual.isEmpty else {
            return false
        }
        return actual == expected
    }

    /// Enforces single-user Tailscale access by default on `--tailscale-https`:
    /// only this host machine (`isLocalClient`) or another device signed into the same Tailscale
    /// user account (`isTailscaleOwner`) may access the server unless `--public` is enabled.
    static func checkTailscaleAccess(
        restrictToOwner: Bool,
        isLocalClient: Bool,
        isTailscaleOwner: Bool
    ) -> Verdict {
        guard restrictToOwner else { return .allow }
        if isLocalClient || isTailscaleOwner { return .allow }
        return .forbidden("Access restricted to this machine's Tailscale account. Restart with `da serve --tailscale-https --public` to allow other users on your tailnet.")
    }

    static func normalizeHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if s.hasPrefix("[") && s.hasSuffix("]") {
            s = String(s.dropFirst().dropLast())
        }
        while s.hasSuffix(".") { s.removeLast() }
        return s
    }

    static func parseAuthority(_ raw: String) -> (name: String, port: Int?)? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !value.contains("/"), !value.contains("@") else { return nil }
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]") else { return nil }
            let name = normalizeHost(String(value[...close]))
            let rest = value[value.index(after: close)...]
            if rest.isEmpty { return (name, nil) }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return nil }
            return (name, port)
        }
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            return (normalizeHost(value), nil)
        case 2:
            guard let port = Int(parts[1]), (1...65535).contains(port) else { return nil }
            return (normalizeHost(String(parts[0])), port)
        default:
            return nil
        }
    }

    static func isAllowedHost(_ name: String, extra: Set<String>) -> Bool {
        if name.isEmpty { return false }
        if name == "localhost" || extra.contains(name) { return true }
        // DNS rebinding always arrives under a DNS name, so a valid IPv4/IPv6 literal is safe.
        if name.contains(":") {
            var addr6 = in6_addr()
            return name.withCString { inet_pton(AF_INET6, $0, &addr6) == 1 }
        }
        let octets = name.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.allSatisfy { o in
            !o.isEmpty && o.count <= 3 && o.allSatisfy(\.isNumber) && (Int(o) ?? 256) <= 255
        }
    }
}

final class ServeEngine: @unchecked Sendable {
    private(set) var loaded: LoadedLLM
    private(set) var session: LLMSession
    let noSpec: Bool
    let startedAt: Int
    private var _contextOption: LLMContextOption?
    let backend: LLMBackendPreference
    let modelDir: String?
    private var _editionPreference: LLMEditionPreference?
    let checkHardware: Bool
    private let lock = NSLock()
    /// Guards `snapshot`, `loading`, `warming`, `activePhase`, `_contextOption`, and `_editionPreference` so
    /// health checks and page loads never wait on a running generation or a model load.
    private let snapshotLock = NSLock()
    private var snapshot: (loaded: LoadedLLM, backendName: String, contextLength: Int)
    private var loading: ModelLoad?
    private var warming: WeightWarmer.Progress?
    private var activePhase: String?
    private var activeGenerations: Int = 0
    private var warmGeneration: UInt64 = 0
    private var lastActivityAt = Date()
    private var warmed = false
    private let warmQueue = DispatchQueue(label: "com.desertant.serve.weightwarmer", qos: .utility)
    private var onModelSwap: ((_ modelID: String, _ edition: LLMEdition, _ contextLength: Int) -> Void)?

    func setModelSwapHandler(_ handler: ((_ modelID: String, _ edition: LLMEdition, _ contextLength: Int) -> Void)?) {
        snapshotLock.lock()
        onModelSwap = handler
        snapshotLock.unlock()
    }

    var editionPreference: LLMEditionPreference? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _editionPreference
    }

    var contextOption: LLMContextOption? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _contextOption
    }

    var contextMode: String {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _contextOption?.wireString ?? "auto"
    }

    func setEditionPreference(_ pref: LLMEditionPreference?) {
        snapshotLock.lock()
        _editionPreference = pref
        snapshotLock.unlock()
    }

    struct ModelLoad {
        let modelID: String
        let displayName: String
        let startedAt: Date
    }
    private var cachedTokens: [Int] = []
    private var restorePoints = RestorePoints<LLMSession.PrefixSnapshot>()
    private(set) var lastReusedPrefixTokens: Int = 0

    init(
        loaded: LoadedLLM,
        context: LLMContextOption?,
        noSpec: Bool,
        backend: LLMBackendPreference = .auto,
        modelDir: String? = nil,
        editionPreference: LLMEditionPreference? = nil,
        checkHardware: Bool = true
    ) throws {
        self.loaded = loaded
        let resolvedCtx = loaded.requestedContext ?? context?.resolve(maxPositions: loaded.llm.info.maxPositions)
        let session = try LLMRuntime.openSession(loaded.llm, context: resolvedCtx, backend: backend)
        Self.warmUp(loaded.llm, session: session)
        self.session = session
        self.snapshot = (loaded, session.backend.displayName, session.contextLength)
        self.noSpec = noSpec
        self.startedAt = Int(Date().timeIntervalSince1970)
        self._contextOption = context
        self.backend = backend
        self.modelDir = modelDir
        self._editionPreference = editionPreference
        self.checkHardware = checkHardware
    }

    func currentSnapshot() -> (loaded: LoadedLLM, backendName: String, contextLength: Int) {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return snapshot
    }

    /// Runs one token through a freshly loaded model. The weights are memory-mapped and the GPU
    /// kernels are built on first use, so without this the first request after a load waits
    /// several more seconds while the status already reads as thinking.
    static func warmUp(_ llm: LLM, session: LLMSession) {
        guard !llm.info.isDiffusion, let tokenizer = llm.tokenizer else { return }
        let tokens = tokenizer.encode("Hi")
        guard !tokens.isEmpty else { return }
        _ = try? session.generate(prompt: tokens, options: LLMOptions(maxTokens: 1))
        session.reset()
    }

    /// True once initial startup/swap warm-up (or a real turn) has finished and no load/warm is active.
    struct ClientCancelledError: Error {}

    struct HealthSnapshot: Sendable {
        let loaded: LoadedLLM
        let backendName: String
        let contextLength: Int
        let warmed: Bool
        let phase: String?
        let loading: ModelLoad?
        let warming: WeightWarmer.Progress?
    }

    private var isBusyLocked: Bool {
        activeGenerations > 0 || loading != nil || warming != nil
    }

    var isWarmed: Bool {
        snapshotLock.withLock { warmed && loading == nil && warming == nil }
    }

    var isBusy: Bool {
        snapshotLock.withLock { isBusyLocked }
    }

    func healthSnapshot() -> HealthSnapshot {
        snapshotLock.withLock {
            let activeWarming = activeGenerations == 0 ? warming : nil
            return HealthSnapshot(
                loaded: snapshot.loaded,
                backendName: snapshot.backendName,
                contextLength: snapshot.contextLength,
                warmed: warmed && loading == nil && activeWarming == nil,
                phase: activePhase,
                loading: loading,
                warming: activeWarming
            )
        }
    }

    func currentWarming() -> WeightWarmer.Progress? {
        snapshotLock.withLock { warming }
    }

    func currentPhase() -> String? {
        snapshotLock.withLock { activePhase }
    }

    private func setActivePhase(_ phase: String?) {
        snapshotLock.withLock { activePhase = phase }
    }

    /// Runs a single background sequential page-in of the active `.antk` weight file right after
    /// startup (or model hot-swap), capped to safe RAM headroom so tight-RAM machines never swap.
    /// Pauses automatically while a live generation runs and never re-triggers between tool rounds.
    func startBackgroundWarmUp(reason: String = "startup") {
        let startedAt = Date()
        let prep: (gen: UInt64, snap: LoadedLLM, targetBytes: UInt64)? = snapshotLock.withLock {
            warmGeneration &+= 1
            let gen = warmGeneration
            let snap = snapshot.loaded
            guard !snap.weightPath.isEmpty else {
                warmed = true
                warming = nil
                return nil
            }
            let fileBytes = snap.fileSizeBytes > 0 ? snap.fileSizeBytes : LLMCatalog.fileSize(snap.weightPath)
            let targetBytes = WeightWarmer.safeBackgroundWarmBytes(fileSizeBytes: fileBytes)
            guard targetBytes > 0 else {
                warmed = true
                warming = nil
                return nil
            }
            warming = WeightWarmer.Progress(
                modelID: snap.modelID,
                displayName: snap.displayName,
                bytesWarmed: 0,
                bytesTotal: targetBytes,
                startedAt: startedAt,
                reason: reason
            )
            return (gen, snap, targetBytes)
        }
        guard let prep else { return }

        let (gen, snap, targetBytes) = prep
        warmQueue.async { [weak self] in
            guard let self else { return }

            let finished = WeightWarmer.warmFile(
                at: snap.weightPath,
                maxBytes: targetBytes,
                shouldCancel: { [weak self] in
                    guard let self else { return true }
                    return self.snapshotLock.withLock { self.warmGeneration != gen }
                },
                shouldPause: { [weak self] in
                    guard let self else { return false }
                    return self.snapshotLock.withLock { self.activeGenerations > 0 }
                },
                onProgress: { [weak self] bytesWarmed, bytesTotal in
                    guard let self else { return }
                    self.snapshotLock.withLock {
                        guard self.warmGeneration == gen else { return }
                        self.warming = WeightWarmer.Progress(
                            modelID: snap.modelID,
                            displayName: snap.displayName,
                            bytesWarmed: bytesWarmed,
                            bytesTotal: bytesTotal,
                            startedAt: startedAt,
                            reason: reason
                        )
                    }
                }
            )

            self.snapshotLock.withLock {
                guard self.warmGeneration == gen else { return }
                self.warming = nil
                if finished {
                    self.warmed = true
                    self.lastActivityAt = Date()
                }
            }
        }
    }

    func stopBackgroundWarmUp() {
        snapshotLock.withLock {
            warmGeneration &+= 1
            warming = nil
        }
    }

    /// Lightweight 1-token forward touch used by `--keep-warm` after system wake or long idle.
    /// Non-blocking (`lock.try()`): skips immediately if a real request is active.
    @discardableResult
    func keepWarmTouch(minIdleSeconds: TimeInterval) -> Bool {
        let idleEnough = snapshotLock.withLock {
            !isBusyLocked && Date().timeIntervalSince(lastActivityAt) >= minIdleSeconds
        }
        guard idleEnough, lock.try() else { return false }
        defer { lock.unlock() }
        let stillIdle = snapshotLock.withLock {
            !isBusyLocked && Date().timeIntervalSince(lastActivityAt) >= minIdleSeconds
        }
        guard stillIdle, !loaded.llm.info.isDiffusion else { return false }
        Self.warmUp(loaded.llm, session: session)
        cachedTokens = []
        restorePoints.clear()
        lastReusedPrefixTokens = 0
        snapshotLock.withLock {
            warmed = true
            lastActivityAt = Date()
        }
        return true
    }

    private func markGenerationCompleted() {
        let now = Date()
        snapshotLock.withLock {
            // Once a live generation finishes, active weights are already paged in.
            // Stop any leftover background file warm-up so it never wakes up after a reply
            // to saturate disk and unified memory bandwidth on laptops.
            warmGeneration &+= 1
            warming = nil
            warmed = true
            lastActivityAt = now
        }
    }

    /// The model being loaded right now, if a request asked for one that is not loaded.
    func currentLoad() -> ModelLoad? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return loading
    }

    private func setLoading(_ load: ModelLoad?) {
        snapshotLock.lock()
        loading = load
        snapshotLock.unlock()
    }

    /// Hot-swaps to another locally cached curated model (or edition via `:silver` / `:standard`) if `requestedID` resolves to one.
    /// External aliases like `claude-sonnet-4-5` or `gpt-4o` silently reuse the active loaded model.
    func ensureModel(requestedID: String?, quiet: Bool, palette: Palette, log: Serve.ServeLog? = nil) throws {
        guard let raw = requestedID?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return
        }
        let (baseQuery, suffixEdition) = LLMCatalog.parseModelSpec(raw)
        guard let target = LLMCatalog.resolve(baseQuery) else {
            return
        }
        let targetEdition = suffixEdition ?? editionPreference ?? target.defaultEdition
        lock.lock()
        defer { lock.unlock() }
        if target.id == loaded.modelID && targetEdition.edition == loaded.edition {
            return
        }
        // Only swap to files already on disk in the requested edition; the other edition does not stand in for it.
        guard let local = LLMCatalog.findLocal(
            for: target,
            edition: targetEdition,
            extraDir: modelDir
        ) else {
            if suffixEdition != nil {
                throw RunError("\(target.displayName) (\(targetEdition.edition.shortLabel)) is not downloaded yet.")
            }
            return
        }
        let started = Date()
        stopBackgroundWarmUp()
        setLoading(ModelLoad(modelID: target.id, displayName: target.displayName, startedAt: started))
        defer { setLoading(nil) }
        if !quiet {
            if let log {
                log.logModelLoading(displayName: target.displayName, edition: local.edition.rawValue)
            } else {
                Terminal.writeError("  \(palette.accent("⇄")) Loading \(palette.model(target.displayName)) (\(local.edition.rawValue))\n")
            }
        }
        let targetContext = LLMRuntime.resolveContext(contextOption, entry: target, edition: local.edition)
        let llm = try LLM.load(
            path: local.weightPath,
            tokenizerPath: local.tokenizerPath,
            chatFormat: target.chatFormat,
            context: targetContext,
            backend: backend,
            checkHardware: checkHardware
        )
        let newSession = try LLMRuntime.openSession(llm, context: targetContext, backend: backend)
        Self.warmUp(llm, session: newSession)
        self.loaded = LoadedLLM(
            modelID: target.id,
            displayName: target.displayName,
            edition: local.edition,
            weightPath: local.weightPath,
            tokenizerPath: local.tokenizerPath,
            fileSizeBytes: local.fileSizeBytes,
            requestedContext: targetContext,
            llm: llm
        )
        self.session = newSession
        snapshotLock.lock()
        snapshot = (self.loaded, newSession.backend.displayName, newSession.contextLength)
        warmed = false
        lastActivityAt = Date()
        let swapHandler = onModelSwap
        snapshotLock.unlock()
        swapHandler?(self.loaded.modelID, self.loaded.edition, newSession.contextLength)
        startBackgroundWarmUp(reason: "swap")
        self.cachedTokens = []
        self.restorePoints.clear()
        self.lastReusedPrefixTokens = 0
        if !quiet {
            let seconds = Date().timeIntervalSince(started)
            if let log {
                log.logModelSwitch(displayName: target.displayName, edition: local.edition.rawValue, seconds: seconds)
            } else {
                Terminal.writeError("  \(palette.accent("⇄")) Switched to \(palette.model(target.displayName)) in \(String(format: "%.1fs", seconds))\n")
            }
        }
    }

    struct ContextUpdateResult: Encodable, Sendable {
        let context_window: Int
        let max_context_window: Int?
        let context_note: String?
        let context_mode: String
        let changed: Bool
        let reloaded: Bool
    }

    struct ContextEngineStats: Sendable {
        let modelID: String
        let displayName: String
        let contextWindow: Int
        let maxContextWindow: Int?
        let contextMode: String
        let contextNote: String?
        let kvCachedTokens: Int
        let kvPrefixTokens: Int
    }

    func contextEngineStats() -> ContextEngineStats {
        let snap = currentSnapshot()
        let maxPos = snap.loaded.llm.info.maxPositions
        let mode = snapshotLock.withLock { (_contextOption ?? .auto).wireString }
        let (reused, prefixLen): (Int, Int) = {
            if lock.try() {
                defer { lock.unlock() }
                return (lastReusedPrefixTokens, cachedTokens.count)
            }
            return (0, 0)
        }()
        return ContextEngineStats(
            modelID: snap.loaded.modelID,
            displayName: snap.loaded.displayName,
            contextWindow: snap.contextLength,
            maxContextWindow: maxPos > 0 ? maxPos : nil,
            contextMode: mode,
            contextNote: ChatChrome.formatContextNote(snap.loaded.llm.defaultContextNote),
            kvCachedTokens: reused,
            kvPrefixTokens: prefixLen
        )
    }

    /// Reloads the active model with a new context window preference (`auto`, `max`, or explicit token count).
    /// Leaves the existing loaded model and session untouched if loading fails.
    func setContext(
        _ option: LLMContextOption,
        quiet: Bool,
        palette: Palette,
        log: Serve.ServeLog? = nil
    ) throws -> ContextUpdateResult {
        lock.lock()
        defer { lock.unlock() }

        let currentMax = loaded.llm.info.maxPositions
        let normalizedOption: LLMContextOption = (option == .auto) ? .auto : option
        let previousOption = snapshotLock.withLock { _contextOption ?? .auto }
        let targetCtx = normalizedOption.resolve(maxPositions: currentMax > 0 ? currentMax : nil)

        let matchesEffectiveWindow: Bool = {
            if normalizedOption == previousOption {
                return targetCtx == nil || session.contextLength == targetCtx || (currentMax > 0 && session.contextLength == min(targetCtx!, currentMax))
            }
            switch normalizedOption {
            case .exact(let n):
                if currentMax > 0 && n > currentMax { return false }
                return session.contextLength == n
            case .max:
                return currentMax > 0 && session.contextLength == currentMax
            case .auto:
                return false
            }
        }()

        if matchesEffectiveWindow {
            snapshotLock.withLock { _contextOption = normalizedOption }
            return ContextUpdateResult(
                context_window: session.contextLength,
                max_context_window: currentMax > 0 ? currentMax : nil,
                context_note: ChatChrome.formatContextNote(loaded.llm.defaultContextNote),
                context_mode: normalizedOption.wireString,
                changed: false,
                reloaded: false
            )
        }

        let started = Date()
        stopBackgroundWarmUp()
        setLoading(ModelLoad(modelID: loaded.modelID, displayName: loaded.displayName, startedAt: started))
        defer { setLoading(nil) }

        let llm = try LLM.load(
            path: loaded.weightPath,
            tokenizerPath: loaded.tokenizerPath,
            chatFormat: loaded.llm.chatFormat,
            context: targetCtx,
            backend: backend,
            checkHardware: checkHardware
        )
        let newSession = try LLMRuntime.openSession(llm, context: targetCtx, backend: backend)
        Self.warmUp(llm, session: newSession)

        self.loaded = LoadedLLM(
            modelID: loaded.modelID,
            displayName: loaded.displayName,
            edition: loaded.edition,
            weightPath: loaded.weightPath,
            tokenizerPath: loaded.tokenizerPath,
            fileSizeBytes: loaded.fileSizeBytes,
            requestedContext: targetCtx,
            llm: llm
        )
        self.session = newSession
        snapshotLock.lock()
        self._contextOption = normalizedOption
        self.snapshot = (self.loaded, newSession.backend.displayName, newSession.contextLength)
        self.warmed = false
        self.lastActivityAt = Date()
        let swapHandler = onModelSwap
        snapshotLock.unlock()

        swapHandler?(self.loaded.modelID, self.loaded.edition, newSession.contextLength)
        startBackgroundWarmUp(reason: "context")
        self.cachedTokens = []
        self.restorePoints.clear()
        self.lastReusedPrefixTokens = 0

        if !quiet {
            let seconds = Date().timeIntervalSince(started)
            let label = LLMContextOption.formatTokens(newSession.contextLength)
            if let log {
                log.logEvent(route: "POST /v1/context", status: 200, detail: "\(label) ctx (\(normalizedOption.wireString))", elapsedMs: seconds * 1000)
            } else {
                Terminal.writeError("  \(palette.accent("⇄")) Context set to \(label) in \(String(format: "%.1fs", seconds))\n")
            }
        }

        let newMax = llm.info.maxPositions
        return ContextUpdateResult(
            context_window: newSession.contextLength,
            max_context_window: newMax > 0 ? newMax : nil,
            context_note: ChatChrome.formatContextNote(llm.defaultContextNote),
            context_mode: normalizedOption.wireString,
            changed: true,
            reloaded: true
        )
    }

    /// Returns true when a generated token should terminate decoding in the token callback
    /// because `min_tokens` forced EOS tokens out of the engine's stop set during the prefix.
    /// Returns what comes after the text the server already holds, when the prompt continues it. The
    /// tokens can differ for the same text, and a tool call can come back with its keys in another order.
    static func sameTextSuffix(cached: ArraySlice<Int>, prompt: ArraySlice<Int>, tokenizer: LLMTokenizer) -> [Int]? {
        func text(_ tokens: ArraySlice<Int>) -> String {
            var decoder = tokenizer.makeStreamDecoder(skipSpecialTokens: false)
            return tokens.map { decoder.push($0) }.joined() + decoder.flush()
        }
        let held = text(cached), wanted = text(prompt)
        if let rest = PromptContinuation.rest(of: wanted, after: held), !rest.isEmpty { return tokenizer.encode(rest) }
        return nil
    }

    static func shouldStopOnNativeToken(
        token: Int,
        emittedCount: Int,
        nativeStops: Set<Int>,
        ignoreEOS: Bool,
        minTokens: Int
    ) -> Bool {
        guard !ignoreEOS, minTokens > 0, emittedCount > minTokens else { return false }
        return nativeStops.contains(token)
    }

    /// Computes prompt prefill speed in tok/s, combining optional system-prefix prefill with
    /// suffix prefill (falling back to first-token latency when a backend leaves `genPrefillSeconds` at 0).
    static func effectivePromptTokPerSec(
        evaluatedPromptTokens: Int,
        systemPrefillSeconds: Double = 0,
        genPrefillSeconds: Double,
        firstTokenSeconds: Double?
    ) -> (totalPrefillSeconds: Double, promptTokPerSec: Double) {
        let genSec = genPrefillSeconds > 0 ? genPrefillSeconds : (firstTokenSeconds ?? 0)
        let total = max(0, systemPrefillSeconds) + max(0, genSec)
        guard total >= 0.0001, evaluatedPromptTokens >= 4 else { return (total, 0) }
        return (total, Double(evaluatedPromptTokens) / total)
    }

    func generate(
        messages: [LLMMessage],
        maxTokens: Int?,
        temperature: Float,
        seed: UInt64,
        extraStops: [String],
        ignoreEOS: Bool = false,
        minTokens: Int? = nil,
        tools: [ServeToolDefinition] = [],
        toolChoice: String? = nil,
        reasoningEffort: String? = nil,
        promptOnly: Bool = false,
        diffusionOptions: LLMDiffusionOptions? = nil,
        onDiffusionStep: ((LLMDiffusionEvent) -> Bool)? = nil,
        isCancelled: (() -> Bool)? = nil,
        onPhase: ((String) -> Void)? = nil,
        onChunk: @escaping (String) -> Bool
    ) throws -> LLMStreamResult {
        snapshotLock.withLock { activeGenerations += 1 }
        defer {
            snapshotLock.withLock {
                activeGenerations = max(0, activeGenerations - 1)
            }
        }
        lock.lock()
        defer { lock.unlock() }
        defer { setActivePhase(nil) }

        if isCancelled?() == true {
            throw ClientCancelledError()
        }

        let isColdFirstTurn = snapshotLock.withLock { !warmed }
        let initialPhase = isColdFirstTurn ? "warming_model" : "reading_prompt"
        setActivePhase(initialPhase)
        onPhase?(initialPhase)
        var clearedPhase = false
        let trackedOnChunk: (String) -> Bool = { chunk in
            if !clearedPhase {
                clearedPhase = true
                self.snapshotLock.withLock {
                    self.activePhase = nil
                    self.warmed = true
                }
            }
            return onChunk(chunk)
        }
        // Keep model-native EOS / turn-end stop tokens in the sampler unless `ignore_eos` or
        // `min_tokens` is set; user-supplied `extraStops` match on decoded text so both single-
        // and multi-token stop sequences stop cleanly and never leak into streams.
        let nativeStops = LLMRuntime.stopTokens(for: loaded.llm)
        let effectiveMinTokens = max(0, minTokens ?? 0)
        let suppressNativeStopsInEngine = ignoreEOS || effectiveMinTokens > 0
        let stops = suppressNativeStopsInEngine ? Set<Int>() : nativeStops
        var stopFilter = StopSequenceFilter(sequences: extraStops)
        let speculative = !noSpec && temperature <= 0

        let requestedThinking: Bool? = {
            guard let effort = reasoningEffort else { return nil }
            return effort == "0" ? false : true
        }()
        if loaded.llm.info.isDiffusion || messages.contains(where: { $0.hasMultimodalParts }) {
            let resolvedMax = LLMRuntime.effectiveMaxTokens(
                requested: maxTokens,
                sessionContextLength: session.contextLength,
                promptTokens: 0
            )
            var resolvedDiffOpts: LLMDiffusionOptions? = loaded.llm.info.isDiffusion ? (diffusionOptions ?? .default) : nil
            if suppressNativeStopsInEngine {
                resolvedDiffOpts?.earlyEosStop = false
            }
            let opts = LLMRuntime.makeOptions(
                maxTokens: resolvedMax,
                temperature: temperature,
                seed: seed,
                noSpec: noSpec,
                stopTokens: stops,
                diffusion: resolvedDiffOpts,
                thinking: requestedThinking
            )
            cachedTokens = []
            restorePoints.clear()
            lastReusedPrefixTokens = 0
            if isCancelled?() == true {
                throw ClientCancelledError()
            }
            let tokenizer = loaded.llm.tokenizer
            let sanitizedOnDiffusionStep: ((LLMDiffusionEvent) -> Bool)? = loaded.llm.info.isDiffusion ? onDiffusionStep.map { cb in
                { ev in
                    let cleanCommitted = DiffusionCanvasText.clean(
                        tokens: ev.committedTokens,
                        fallbackText: ev.committedText,
                        tokenizer: tokenizer,
                        canvasIndex: ev.canvasIndex
                    )
                    let cleanDraft = DiffusionCanvasText.clean(
                        tokens: ev.draftTokens,
                        fallbackText: ev.draftText,
                        tokenizer: tokenizer,
                        canvasIndex: ev.canvasIndex
                    )
                    let cleaned = LLMDiffusionEvent(
                        canvasIndex: ev.canvasIndex,
                        step: ev.step,
                        maxSteps: ev.maxSteps,
                        committedTokens: ev.committedTokens,
                        committedText: cleanCommitted,
                        draftTokens: ev.draftTokens,
                        draftText: cleanDraft,
                        acceptedMask: ev.acceptedMask,
                        meanEntropy: ev.meanEntropy,
                        tokensAcceptedThisStep: ev.tokensAcceptedThisStep,
                        isFinalStep: ev.isFinalStep
                    )
                    return cb(cleaned)
                }
            } : nil
            var diffText = ""
            var diffEmittedChunks = 0
            let diffRes = try LLMRuntime.streamTurn(
                session: session,
                llm: loaded.llm,
                messages: messages,
                options: opts,
                speculative: speculative,
                tools: tools,
                toolChoice: toolChoice,
                reasoningEffort: reasoningEffort,
                ignoreEOS: ignoreEOS,
                minTokens: effectiveMinTokens,
                nativeStopTokens: nativeStops,
                onDiffusionStep: sanitizedOnDiffusionStep
            ) { chunk in
                diffEmittedChunks += 1
                if effectiveMinTokens > 0 && diffEmittedChunks <= effectiveMinTokens {
                    diffText += chunk
                    return trackedOnChunk(chunk)
                }
                let step = stopFilter.push(chunk)
                if !step.emit.isEmpty {
                    diffText += step.emit
                    if !trackedOnChunk(step.emit) { return false }
                }
                return step.matched == nil
            }
            let tail = stopFilter.finish()
            if !tail.isEmpty {
                diffText += tail
                _ = trackedOnChunk(tail)
            }
            guard stopFilter.isEnabled else {
                markGenerationCompleted()
                return diffRes
            }
            let matched = stopFilter.matchedSequence
            let m = diffRes.metrics
            let updatedMetrics = LLMGenerationMetrics(
                promptTokens: m.promptTokens,
                generatedTokens: m.generatedTokens,
                prefillSeconds: m.prefillSeconds,
                decodeSeconds: m.decodeSeconds,
                ttftMs: m.ttftMs,
                promptTokPerSec: m.promptTokPerSec,
                decodeTokPerSec: m.decodeTokPerSec,
                dirtyMemoryBytes: m.dirtyMemoryBytes,
                rssMemoryBytes: m.rssMemoryBytes,
                cachedPromptTokens: m.cachedPromptTokens,
                draftedTokens: m.draftedTokens,
                acceptedDraftTokens: m.acceptedDraftTokens,
                stopped: m.stopped || matched != nil,
                matchedStopSequence: matched,
                speculative: m.speculative,
                backend: m.backend,
                tokensPerForward: m.tokensPerForward,
                denoisingSteps: m.denoisingSteps,
                canvasesCompleted: m.canvasesCompleted
            )
            markGenerationCompleted()
            return LLMStreamResult(text: diffText, metrics: updatedMetrics)
        }

        guard let tokenizer = loaded.llm.tokenizer else {
            throw RunError("Model has no tokenizer loaded.")
        }
        let usesNativeTools = ServeToolCodec.usesNativeToolTemplate(for: loaded.llm.chatFormat)
        let renderForMessages: ([LLMMessage]) throws -> String = { msgs in
            var s: String
            if usesNativeTools && (self.loaded.llm.chatFormat == .inkling || !tools.isEmpty || reasoningEffort != nil) {
                s = try ServeToolCodec.renderNativePrompt(
                    chatFormat: self.loaded.llm.chatFormat,
                    template: self.loaded.llm.chatTemplate,
                    messages: msgs,
                    tools: tools,
                    toolChoice: toolChoice,
                    thinking: requestedThinking,
                    reasoningEffort: reasoningEffort
                )
            } else {
                do {
                    s = try self.loaded.llm.formatPrompt(messages: msgs, addGenerationPrompt: true, thinking: requestedThinking)
                } catch {
                    throw LLMRuntime.formatError(error)
                }
            }
            if self.loaded.llm.chatFormat == .inkling && s.hasSuffix("<|end_message|>\n") {
                s.removeLast()
            }
            return s
        }

        var activeMessages = messages
        var rendered = try renderForMessages(activeMessages)
        var fullTokens = tokenizer.encode(rendered)
        guard !fullTokens.isEmpty else {
            throw RunError("Prompt encoded to zero tokens.")
        }

        let usableContext = LLMRuntime.usableContextBudget(session.contextLength)
        let maxPromptBudget = max(32, usableContext - min(128, max(16, usableContext / 4)))
        if session.contextLength > 0 && fullTokens.count > maxPromptBudget {
            let fitted = LLMRuntime.fitMessagesToPromptBudget(
                messages: activeMessages,
                maxPromptTokens: maxPromptBudget
            ) { candidate in
                guard let str = try? renderForMessages(candidate) else { return [] }
                return tokenizer.encode(str)
            }
            activeMessages = fitted.messages
            fullTokens = fitted.tokens
            if let rerendered = try? renderForMessages(activeMessages) {
                rendered = rerendered
            }
        }

        let resolvedMax = LLMRuntime.effectiveMaxTokens(
            requested: maxTokens,
            sessionContextLength: session.contextLength,
            promptTokens: fullTokens.count
        )
        var opts = LLMRuntime.makeOptions(
            maxTokens: resolvedMax,
            temperature: temperature,
            seed: seed,
            noSpec: noSpec,
            stopTokens: stops,
            thinking: requestedThinking
        )

        let same = zip(cachedTokens, fullTokens).prefix(while: ==).count
        var usedSameTextSuffix = false
        if same > 0, same < cachedTokens.count,
           let rest = Self.sameTextSuffix(cached: cachedTokens[...], prompt: fullTokens[...], tokenizer: tokenizer),
           session.contextLength <= 0 || cachedTokens.count + rest.count <= maxPromptBudget {
            fullTokens = cachedTokens + rest
            usedSameTextSuffix = true
        }
        let tokensUpTo = { (place: PromptPlace?) in
            LLMRuntime.tokens(
                upTo: place, of: activeMessages, llm: self.loaded.llm, tools: tools, toolChoice: toolChoice,
                thinking: requestedThinking, reasoningEffort: reasoningEffort
            )
        }
        let reuse = PromptReuse.prepare(
            session, cached: cachedTokens, prompt: fullTokens, points: &restorePoints,
            limit: session.contextLength > 0 ? usableContext : .max, tokensUpTo: tokensUpTo
        )
        let resetCache = reuse.held == 0
        let suffix = Array(fullTokens.dropFirst(reuse.held))
        let reusedPrefix = reuse.reused
        // Keep `cachedTokens` aligned with the live session even if this request is cancelled before generate/prefill.
        cachedTokens = reuse.held > 0 ? Array(fullTokens.prefix(reuse.held)) : []
        lastReusedPrefixTokens = 0

        if promptOnly {
            // The next message goes behind the conversation, so stop before the start of a reply. One token stays
            // behind, because a request has to have something to read.
            let read = fullTokens.count - suffix.count
            let end = tokensUpTo(nil)
            let endMatch = zip(end ?? fullTokens, fullTokens).prefix(while: ==).count
            let targetEnd = (usedSameTextSuffix && endMatch <= read) ? max(read, fullTokens.count - 1) : endMatch
            let count = max(read, min(targetEnd, fullTokens.count - 1))
            let start = Date().timeIntervalSinceReferenceDate
            if isCancelled?() == true { throw ClientCancelledError() }
            if count > read {
                do {
                    try session.prefill(tokens: Array(fullTokens[read..<count]), resetCache: resetCache)
                } catch {
                    restorePoints.clear()
                    (cachedTokens, lastReusedPrefixTokens) = ([], 0)
                    throw LLMRuntime.formatError(error)
                }
            }
            (cachedTokens, lastReusedPrefixTokens) = (Array(fullTokens.prefix(count)), reusedPrefix)
            let seconds = reuse.seconds + max(0, Date().timeIntervalSinceReferenceDate - start)
            let memory = LLMMemory.currentMemorySnapshot()
            markGenerationCompleted()
            return LLMStreamResult(text: "", metrics: LLMGenerationMetrics(
                promptTokens: count, generatedTokens: 0, prefillSeconds: seconds, decodeSeconds: 0, ttftMs: seconds * 1000,
                promptTokPerSec: seconds > 0 ? Double(count - reusedPrefix) / seconds : 0, decodeTokPerSec: 0,
                dirtyMemoryBytes: memory.dirtyBytes, rssMemoryBytes: memory.rssBytes, cachedPromptTokens: reusedPrefix,
                stopped: false, speculative: false, backend: session.backend.displayName
            ))
        }

        if session.contextLength > 0 {
            let basePos = resetCache ? 0 : session.position
            let exactRemaining = max(1, usableContext - (basePos + suffix.count))
            if opts.maxTokens > exactRemaining {
                opts.maxTokens = exactRemaining
            }
        }

        var decoder = tokenizer.makeStreamDecoder(skipSpecialTokens: false)
        let prefilledThinkTag = ServeToolCodec.startedReply(in: rendered, chatFormat: loaded.llm.chatFormat)
        var emittedThinkPrefix = false
        var fullText = ""
        let start = Date().timeIntervalSinceReferenceDate
        var firstTokenSeconds: Double? = nil
        var emittedTokens = 0
        var stoppedByNativeEOS = false

        let callback: (Int) -> Bool = { tok in
            if firstTokenSeconds == nil {
                firstTokenSeconds = Date().timeIntervalSinceReferenceDate - start
            }
            emittedTokens += 1
            if Self.shouldStopOnNativeToken(
                token: tok,
                emittedCount: emittedTokens,
                nativeStops: nativeStops,
                ignoreEOS: ignoreEOS,
                minTokens: effectiveMinTokens
            ) {
                stoppedByNativeEOS = true
                return false
            }
            let piece = decoder.push(tok)
            if !piece.isEmpty {
                let chunk: String
                if let thinkTag = prefilledThinkTag, !emittedThinkPrefix {
                    emittedThinkPrefix = true
                    chunk = thinkTag + piece
                } else {
                    chunk = piece
                }
                if effectiveMinTokens > 0 && emittedTokens <= effectiveMinTokens {
                    fullText += chunk
                    if !trackedOnChunk(chunk) {
                        return false
                    }
                } else {
                    let step = stopFilter.push(chunk)
                    if !step.emit.isEmpty {
                        fullText += step.emit
                        if !trackedOnChunk(step.emit) {
                            return false
                        }
                    }
                    if step.matched != nil {
                        return false
                    }
                }
            }
            return true
        }

        if isCancelled?() == true {
            throw ClientCancelledError()
        }

        let gen = try {
            do {
                return resetCache
                    ? try session.generate(prompt: suffix, options: opts, onToken: callback)
                    : try session.send(tokens: suffix, options: opts, onToken: callback)
            } catch {
                cachedTokens = []
                restorePoints.clear()
                lastReusedPrefixTokens = 0
                throw LLMRuntime.formatError(error)
            }
        }()

        if !stopFilter.didMatch {
            let decoderTail = decoder.flush()
            if !decoderTail.isEmpty {
                let chunk = (prefilledThinkTag != nil && !emittedThinkPrefix) ? (prefilledThinkTag! + decoderTail) : decoderTail
                emittedThinkPrefix = true
                let step = stopFilter.push(chunk)
                if !step.emit.isEmpty {
                    fullText += step.emit
                    _ = trackedOnChunk(step.emit)
                }
            }
        }

        let allGenTokens = gen.tokens
        let totalDecodeSeconds = gen.decodeSeconds
        let genStopped = gen.stopped
        let genPromptTokens = gen.promptTokens

        if !stopFilter.didMatch {
            let stopTail = stopFilter.finish()
            if !stopTail.isEmpty {
                fullText += stopTail
                _ = trackedOnChunk(stopTail)
            }
        }

        let matchedStop = stopFilter.matchedSequence
        if matchedStop != nil || stoppedByNativeEOS {
            // The last generated token(s) contained the trimmed stop sequence or callback EOS, so
            // do not assume KV cache matches the trimmed assistant text on a follow-up request.
            cachedTokens = []
        } else {
            cachedTokens = fullTokens + allGenTokens
        }
        lastReusedPrefixTokens = reusedPrefix

        let evaluatedPromptTokens = reuse.held - reuse.reused + max(genPromptTokens, suffix.count)
        let prefillTiming = Self.effectivePromptTokPerSec(
            evaluatedPromptTokens: evaluatedPromptTokens,
            systemPrefillSeconds: reuse.seconds,
            genPrefillSeconds: gen.prefillSeconds,
            firstTokenSeconds: firstTokenSeconds
        )
        let totalPrefillSec = prefillTiming.totalPrefillSeconds
        let ttftSec = totalPrefillSec
        let promptTps = prefillTiming.promptTokPerSec
        let decodeCount = max(0, allGenTokens.count - (stoppedByNativeEOS ? 1 : 0))
        let decodeTps = (totalDecodeSeconds > 0 && decodeCount >= 2) ? Double(decodeCount) / totalDecodeSeconds : 0
        let memSnap = LLMMemory.currentMemorySnapshot()
        let genStats = session.lastGenerationStats
        let diff = session.lastDiffusionMetrics
        // If a non-rewinding CPU MTP session silently replayed the full prefix during `send`,
        // `gen.promptTokens` exceeds `suffix.count + 1` (allowing +1 for a single pending token).
        let effectiveCachedPromptTokens = (!resetCache && gen.promptTokens > suffix.count + 1) ? 0 : reusedPrefix

        let metrics = LLMGenerationMetrics(
            promptTokens: fullTokens.count,
            generatedTokens: decodeCount,
            prefillSeconds: totalPrefillSec,
            decodeSeconds: totalDecodeSeconds,
            ttftMs: ttftSec * 1000.0,
            promptTokPerSec: promptTps,
            decodeTokPerSec: decodeTps,
            dirtyMemoryBytes: memSnap.dirtyBytes,
            rssMemoryBytes: memSnap.rssBytes,
            cachedPromptTokens: effectiveCachedPromptTokens,
            draftedTokens: genStats?.draftedTokens ?? 0,
            acceptedDraftTokens: genStats?.acceptedDraftTokens ?? 0,
            stopped: genStopped || matchedStop != nil || stoppedByNativeEOS,
            matchedStopSequence: matchedStop,
            speculative: genStats?.usedSpeculation ?? speculative,
            backend: session.backend.displayName,
            tokensPerForward: diff?.tokensPerForward,
            denoisingSteps: diff?.denoisingSteps,
            canvasesCompleted: diff?.canvasesCompleted
        )
        markGenerationCompleted()
        return LLMStreamResult(text: fullText, metrics: metrics)
    }
}

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "serve",
        abstract: "Start a local server for a language model."
    )

    @Argument(help: "The language model id or alias, such as qwen3.5-4b or gemma4-e2b.")
    var model: String?

    @Option(name: .long, help: "Bind address. Defaults to 127.0.0.1 (or DESERTANT_HOST / config.json).")
    var host: String?

    @Option(name: .long, help: "Port number. Defaults to 11437 (or DESERTANT_PORT / config.json).")
    var port: UInt16?

    @Option(name: .long, help: ArgumentHelp(LLMContextOption.helpText))
    var context: LLMContextOption?

    @Option(name: .long, help: "Edition to serve: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Serve the standard Desert Ant edition instead of Desert Ant Silver.")
    var standard = false

    @Flag(name: .customLong("no-spec"), help: "Disable speculative decoding.")
    var noSpec = false

    @Option(name: .long, help: "Compute backend: auto (default), gpu, metal, cuda, vulkan, or cpu.")
    var backend: LLMBackendPreference?

    @Flag(name: .customLong("no-hardware-check"), help: "Skip memory and hardware preflight checks when loading weights.")
    var noHardwareCheck = false

    @Option(name: .customLong("model-path"), help: "Path to a local .antk model file.")
    var modelPath: String?

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk files.")
    var modelDir: String?

    @Flag(name: .customLong("no-ui"), help: "Disable the local web chat and browser Benchmark UI (API-only mode).")
    var noUI = false

    @Flag(name: .long, help: "Open the web chat in your default browser once the server is ready, even over SSH, in CI, or on a tailnet.")
    var open = false

    @Flag(name: .customLong("no-open"), help: "Leave the browser closed. Set DESERTANT_NO_OPEN=1 to keep it closed every time.")
    var noOpen = false

    @Flag(name: .customLong("configure-pi"), help: "Write or update the local desert-ant provider in ~/.pi/agent/models.json for Pi.")
    var configurePi = false

    @Flag(name: .customLong("configure-goose"), help: "Write or update the local desert-ant provider in ~/.config/goose/custom_providers/desert-ant.json for Goose.")
    var configureGoose = false

    @Flag(name: .long, help: "Serve directly on your private Tailscale tailnet IP (never exposed to local LAN).")
    var tailscale = false

    @Flag(name: .customLong("tailscale-https"), help: "Expose over trusted Tailscale HTTPS via `tailscale serve` (cleans up on exit).")
    var tailscaleHTTPS = false

    @Flag(name: .customLong("public"), help: "Allow other users on your tailnet to access --tailscale-https (default restricts access to your own Tailscale account).")
    var publicAccess = false

    @Flag(name: .customLong("keep-warm"), help: "Run a 1-token touch after idle or system wake to keep model buffers warm.")
    var keepWarm = false

    @Option(name: .long, help: "Working folder path for scoped file tools and specialists (overrides saved folder).")
    var dir: String?

    @Flag(name: .customLong("no-dir"), help: "Disable working folder access for this server session.")
    var noDir = false

    @Flag(name: .customLong("read-only"), help: "Mount the working folder read-only (disables workspace_edit_file and workspace_write_file).")
    var readOnly = false

    @Option(name: .customLong("env-file"), help: "Load DESERTANT_* defaults from an explicit .env file (overridden by shell env and CLI flags).")
    var envFile: String?

    @OptionGroup var global: GlobalOptions

    static func runDirect(
        model: String?,
        open: Bool = false,
        tailscale: Bool = false,
        tailscaleHTTPS: Bool = false,
        global: GlobalOptions
    ) async throws {
        try await direct(
            model: model,
            open: open,
            tailscale: tailscale,
            tailscaleHTTPS: tailscaleHTTPS,
            global: global
        ).run(initialView: nil, allowDefaultPortFallback: nil)
    }

    /// The command `serve` runs for other commands. Parsing gives every option its default:
    /// an unparsed `Serve()` traps on the first option it reads.
    /// Leave `host`, `port`, and `backend` as `nil` so `ServeConfig.resolve()` honors
    /// `~/.config/desertant/config.json` and `DESERTANT_*` overrides before falling back
    /// to built-in defaults (`127.0.0.1`, `11437`, `.auto`).
    static func direct(
        model: String?,
        open: Bool,
        tailscale: Bool = false,
        tailscaleHTTPS: Bool = false,
        global: GlobalOptions
    ) throws -> Serve {
        var cmd = try Serve.parse([])
        cmd.model = model
        cmd.host = nil
        cmd.port = nil
        cmd.backend = nil
        cmd.open = open
        cmd.tailscale = tailscale
        cmd.tailscaleHTTPS = tailscaleHTTPS
        cmd.global = global
        return cmd
    }

    func makeCLILayer() -> ServeConfig.Layer {
        ServeConfig.Layer(
            model: model,
            host: host,
            port: port,
            context: context,
            edition: edition,
            standard: standard ? true : nil,
            noSpec: noSpec ? true : nil,
            backend: backend,
            noHardwareCheck: noHardwareCheck ? true : nil,
            modelPath: modelPath,
            modelDir: modelDir,
            noUI: noUI ? true : nil,
            open: open ? true : nil,
            noOpen: noOpen ? true : nil,
            tailscale: tailscale ? true : nil,
            tailscaleHTTPS: tailscaleHTTPS ? true : nil,
            publicAccess: publicAccess ? true : nil,
            keepWarm: keepWarm ? true : nil,
            dir: dir,
            noDir: noDir ? true : nil,
            readOnly: readOnly ? true : nil
        )
    }

    static func shouldAutoSyncLoopback(
        bindHost: String,
        tailscale: Bool,
        tailscaleHTTPS: Bool,
        initialView: String?,
        portExplicit: Bool,
        boundPort: UInt16,
        configurePi: Bool,
        configureGoose: Bool
    ) -> Bool {
        guard ServeRequestGuard.isLoopbackBind(bindHost), !tailscale, !tailscaleHTTPS else {
            return false
        }
        if initialView == "benchmark" {
            return false
        }
        if portExplicit && boundPort != ServeConfig.defaultPort && !configurePi && !configureGoose {
            return false
        }
        return true
    }

    static func runBenchmarkUI(
        model: String?,
        modelPath: String?,
        modelDir: String?,
        edition: LLMEditionPreference?,
        standard: Bool,
        noSpec: Bool,
        backend: LLMBackendPreference,
        context: LLMContextOption?,
        noHardwareCheck: Bool,
        global: GlobalOptions
    ) async throws {
        var cmd = try direct(model: model, open: true, global: global)
        cmd.modelPath = modelPath
        cmd.modelDir = modelDir
        cmd.edition = edition
        cmd.standard = standard
        cmd.noSpec = noSpec
        cmd.backend = backend
        cmd.context = context
        cmd.noHardwareCheck = noHardwareCheck
        try await cmd.run(initialView: "benchmark", allowDefaultPortFallback: true)
    }

    func run() async throws {
        try await run(initialView: nil, allowDefaultPortFallback: nil)
    }

    private func run(initialView: String?, allowDefaultPortFallback: Bool?) async throws {
        if case .exact(let ctx) = context, ctx < LLMContextOption.minTokens {
            throw RunError("--context must be at least \(LLMContextOption.minTokens).")
        }
        if open && noUI {
            throw RunError("Cannot combine --open with --no-ui.")
        }
        if open && noOpen {
            throw RunError("Cannot combine --open with --no-open.")
        }

        let cliLayer = makeCLILayer()
        let isPrivate = PrivateServer.isCurrentProcess
        // The chat decides everything about its own server. Saved settings of `serve` could give it
        // another model, or put it on the network.
        var cfg = isPrivate
            ? try ServeConfig.resolve(cli: cliLayer, configURL: URL(fileURLWithPath: "/dev/null/none"), processEnvironment: [:])
            : try ServeConfig.resolve(cli: cliLayer, envFilePath: envFile)
        if isPrivate { PrivateServer.stopWithChat() }

        if case .exact(let ctx) = cfg.context, ctx < LLMContextOption.minTokens {
            throw RunError("--context must be at least \(LLMContextOption.minTokens).")
        }
        if cfg.open && cfg.noUI {
            throw RunError("Cannot combine --open with --no-ui.")
        }
        if cfg.open && cfg.noOpen {
            throw RunError("Cannot combine --open with --no-open.")
        }

        let out = Output(options: global)
        let stderrPalette = Palette(
            enabled: !global.noColor && ProcessInfo.processInfo.environment["NO_COLOR"] == nil && Terminal.isTTY(STDERR_FILENO)
        )

        var chosenModel = cfg.model
        if chosenModel == nil && cfg.modelPath == nil {
            if Terminal.isTTY(STDIN_FILENO) && Terminal.isTTY(STDERR_FILENO) && !global.json {
                let exposureAlreadySet = cfg.tailscale || cfg.tailscaleHTTPS || !ServeRequestGuard.isLoopbackBind(cfg.host)
                // Probe Tailscale in the background while the user picks a model.
                let tailscaleProbe = (!exposureAlreadySet && !cfg.noUI)
                    ? TailscaleSupport.startBackgroundProbe()
                    : TailscaleProbe(resolved: nil)
                var lastModelID: String?
                while true {
                    let picked: CuratedLLM
                    switch ModelPicker.pickLLMStep(
                        title: "Choose a language model to serve",
                        extraDir: cfg.modelDir,
                        defaultModelID: lastModelID,
                        allowBack: false,
                        palette: stderrPalette
                    ) {
                    case .selected(let model):
                        picked = model
                        lastModelID = model.id
                    case .back, .cancelled:
                        try TerminalPrompt.throwIfInterrupted()
                        return
                    }
                    chosenModel = picked.id
                    if !exposureAlreadySet && !cfg.noUI {
                        switch TailscaleSupport.promptInteractiveExposureStep(
                            probe: tailscaleProbe,
                            alreadyConfigured: false,
                            allowBack: true,
                            palette: stderrPalette
                        ) {
                        case .selected(let exposure):
                            cfg.tailscale = exposure == .tailscaleHTTP
                            cfg.tailscaleHTTPS = exposure == .tailscaleHTTPS
                            break
                        case .back:
                            TerminalPrompt.erasePreviousSummary(lines: 1)
                            continue
                        case .cancelled:
                            try TerminalPrompt.throwIfInterrupted()
                            return
                        }
                    }
                    break
                }
            } else {
                throw RunError("Specify a language model to serve (for example: `da serve qwen3.5-4b`).")
            }
        }

        let initialWorkspace = try WorkspaceConfig.resolveForSession(explicitDir: cfg.dir, noDir: cfg.noDir, readOnly: cfg.readOnly)
        let workspaceBox = WorkspaceBox(initialWorkspace)
        // Anything that isn't loopback can be reached from other machines, so it gets the
        // same limits as a tailnet.
        let isExposed = cfg.tailscale || cfg.tailscaleHTTPS || !ServeRequestGuard.isLoopbackBind(cfg.host)

        let effectiveEdition: LLMEditionPreference? = cfg.edition
        let quietLoader = out.options.quiet || !Terminal.isTTY(STDERR_FILENO)
        let progress = Progress(palette: out.palette, quiet: quietLoader)
        progress.update(nil, label: "loading \(chosenModel ?? "model")")
        let loaded: LoadedLLM
        let engine: ServeEngine
        do {
            loaded = try await LLMRuntime.load(
                modelQuery: chosenModel,
                modelPath: cfg.modelPath,
                modelDir: cfg.modelDir,
                editionPreference: effectiveEdition,
                contextOption: cfg.context,
                backend: cfg.backend,
                checkHardware: !cfg.noHardwareCheck,
                progress: progress,
                quiet: out.options.quiet,
                palette: out.palette
            )
            engine = try ServeEngine(
                loaded: loaded,
                context: cfg.context,
                noSpec: cfg.noSpec,
                backend: cfg.backend,
                modelDir: cfg.modelDir,
                editionPreference: effectiveEdition,
                checkHardware: !cfg.noHardwareCheck
            )
            progress.finish()
        } catch {
            progress.finish()
            throw error
        }

        var tsInfo: (binary: String, node: TailscaleNode)? = nil
        if cfg.tailscale || cfg.tailscaleHTTPS {
            tsInfo = try TailscaleSupport.detect()
        }
        let bindHost: String
        if cfg.tailscale && !cfg.tailscaleHTTPS, let node = tsInfo?.node {
            bindHost = node.ipv4
        } else {
            bindHost = cfg.host
        }

        try ServeSocket.startup()
        defer { ServeSocket.cleanup() }

        let allowFallback = allowDefaultPortFallback ?? (!cfg.portExplicit && cfg.port == ServeConfig.defaultPort)
        let (serverFD, boundPort) = try Self.bindWithFallback(
            host: bindHost,
            preferredPort: cfg.port,
            allowFallback: allowFallback,
            quiet: out.options.quiet,
            palette: stderrPalette
        )
        var serverOwnedByStopBox = false
        defer { if !serverOwnedByStopBox { ServeSocket.close(serverFD) } }

        var httpsProxy: TailscaleHTTPSProxy? = nil
        if cfg.tailscaleHTTPS, let ts = tsInfo {
            httpsProxy = try TailscaleSupport.startHTTPSProxy(
                binary: ts.binary,
                node: ts.node,
                localPort: boundPort
            )
        }
        defer { httpsProxy?.stop() }

        let baseURL: String
        let tailscaleNote: String?
        if let proxy = httpsProxy, let node = tsInfo?.node {
            baseURL = proxy.publicURL
            if cfg.publicAccess {
                tailscaleNote = "HTTPS, tailnet (public)"
            } else if let owner = node.ownerLogin {
                tailscaleNote = "HTTPS, \(owner) only (--public to share)"
            } else {
                tailscaleNote = "HTTPS, tailnet only"
            }
        } else if cfg.tailscale, let node = tsInfo?.node {
            baseURL = "http://\(node.preferredHost):\(boundPort)"
            tailscaleNote = "plain HTTP, tailnet only; --tailscale-https for HTTPS"
        } else {
            baseURL = "http://\(bindHost):\(boundPort)"
            tailscaleNote = nil
        }

        let serverPID = Int(ProcessInfo.processInfo.processIdentifier)
        let directURL = ServeDiscovery.directLocalURL(bindHost: bindHost, port: boundPort)
        let startedAtISO = ChatTranscript.formatISO8601()
        func writeServerRegistration(modelID: String, edition: LLMEdition, contextWindow: Int) {
            guard !isPrivate else { return }
            ServeDiscovery.register(ServeDiscovery.ServerRecord(
                pid: serverPID,
                url: baseURL,
                directURL: directURL,
                bindHost: bindHost,
                port: boundPort,
                model: modelID,
                edition: edition == .desertAntSilver ? "silver" : "standard",
                contextWindow: contextWindow,
                startedAt: startedAtISO
            ))
        }
        let initialSnap = engine.currentSnapshot()
        writeServerRegistration(
            modelID: initialSnap.loaded.modelID,
            edition: initialSnap.loaded.edition,
            contextWindow: initialSnap.contextLength
        )
        engine.setModelSwapHandler { modelID, edition, contextLength in
            writeServerRegistration(modelID: modelID, edition: edition, contextWindow: contextLength)
        }
        defer {
            engine.setModelSwapHandler(nil)
            ServeDiscovery.unregister(pid: serverPID)
        }

        var piConfigPath: String? = nil
        if configurePi {
            piConfigPath = try HarnessConfig.configurePi(
                baseURL: baseURL,
                activeModelID: loaded.modelID,
                contextWindow: engine.session.contextLength,
                extraDir: cfg.modelDir
            )
        }

        var gooseConfigPath: String? = nil
        if configureGoose {
            gooseConfigPath = try HarnessConfig.configureGoose(
                baseURL: baseURL,
                activeModelID: loaded.modelID,
                contextWindow: engine.session.contextLength,
                extraDir: cfg.modelDir
            )
        }

        let syncedHarnesses: [String]
        if !isPrivate, Self.shouldAutoSyncLoopback(
            bindHost: bindHost,
            tailscale: cfg.tailscale,
            tailscaleHTTPS: cfg.tailscaleHTTPS,
            initialView: initialView,
            portExplicit: cfg.portExplicit,
            boundPort: boundPort,
            configurePi: configurePi,
            configureGoose: configureGoose
        ) {
            syncedHarnesses = HarnessConfig.syncLoopbackConfigs(
                baseURL: baseURL,
                syncPi: !configurePi,
                syncGoose: !configureGoose
            )
        } else {
            syncedHarnesses = []
        }

        let openDecision = ServeBrowserOpen.decide(
            open: cfg.open,
            noOpen: cfg.noOpen,
            uiEnabled: !cfg.noUI,
            isExposed: isExposed,
            stdinIsTTY: Terminal.isTTY(STDIN_FILENO),
            stderrIsTTY: Terminal.isTTY(STDERR_FILENO),
            environment: cfg.envOverrides
        )

        LLMRuntime.warnIfBackendFallback(engine.session, palette: stderrPalette, quiet: out.options.quiet)
        let serveLog = ServeLog(palette: stderrPalette, quiet: out.options.quiet)
        let interactiveKeys: Bool = {
            #if os(Windows)
            return false
            #else
            return !out.options.quiet && !global.json && Terminal.isTTY(STDIN_FILENO) && Terminal.isTTY(STDERR_FILENO)
            #endif
        }()
        let tailscaleOwnerLogin = cfg.tailscaleHTTPS ? tsInfo?.node.ownerLogin : nil
        // Fail closed when --tailscale-https is active without --public, even if ownerLogin is unavailable.
        let restrictToTailscaleOwner = cfg.tailscaleHTTPS && !cfg.publicAccess

        if !out.options.quiet {
            Self.printStartupPanel(
                loaded: loaded,
                backend: engine.session.backend.displayName,
                contextLength: engine.session.contextLength,
                baseURL: baseURL,
                tailscaleNote: tailscaleNote,
                tailscaleOwnerLogin: restrictToTailscaleOwner ? tailscaleOwnerLogin : nil,
                isExposed: isExposed,
                keepWarm: cfg.keepWarm,
                workspace: workspaceBox.current,
                uiEnabled: !cfg.noUI,
                autoOpened: openDecision == .auto,
                piConfigPath: piConfigPath,
                gooseConfigPath: gooseConfigPath,
                syncedHarnesses: syncedHarnesses,
                interactiveKeys: interactiveKeys,
                palette: stderrPalette
            )
        }
        // Page all mapped weight slices into RAM in the background while `/health` and Web Chat already answer.
        engine.startBackgroundWarmUp(reason: "startup")
        defer { engine.stopBackgroundWarmUp() }
        let keepWarmMonitor: KeepWarmMonitor? = cfg.keepWarm ? KeepWarmMonitor(engine: engine) : nil
        keepWarmMonitor?.start()
        defer { keepWarmMonitor?.stop() }
        if openDecision != .none {
            let launchURL = initialView.map { "\(baseURL)/?view=\($0)" } ?? baseURL
            Self.openInBrowser(launchURL)
        }

        let stopBox = StopFlag(serverFD: serverFD)
        serverOwnedByStopBox = true
        DownloadState.ActiveRegistry.shared.setExternalSignalOwner(true)
        defer { DownloadState.ActiveRegistry.shared.setExternalSignalOwner(false) }
        #if os(Windows)
        if !isPrivate {
            Self.installWindowsStopHandler(stopBox)
        }
        defer { if !isPrivate { Self.removeWindowsStopHandler() } }
        #else
        let sigInt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        let sigTerm = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        signal(SIGINT, SIG_IGN)
        signal(SIGTERM, SIG_IGN)
        sigInt.setEventHandler {
            DownloadState.ActiveRegistry.shared.cancelAll()
            stopBox.stop()
        }
        sigTerm.setEventHandler {
            DownloadState.ActiveRegistry.shared.cancelAll()
            stopBox.stop()
        }
        sigInt.resume()
        sigTerm.resume()
        #endif

        let workerQueue = DispatchQueue(label: "desertant.serve.conn", attributes: .concurrent)
        let serveUI = !cfg.noUI
        let allowedHosts: Set<String> = {
            var hosts = ServeRequestGuard.defaultExtraHosts(bindHost: bindHost, tailscale: tsInfo?.node)
            if let extra = cfg.envOverrides["DESERTANT_ALLOWED_HOSTS"] {
                for item in extra.split(separator: ",") {
                    let host = item.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !host.isEmpty { hosts.insert(host) }
                }
            }
            return hosts
        }()
        let localIPs = ServeRequestGuard.localInterfaceIPs(tailscale: tsInfo?.node)
        let trustLoopbackProxy = cfg.tailscaleHTTPS
        let pulls = ServePull.Jobs()
        let tavilyOAuthPending = TavilyOAuth.PendingStore()
        let localServerURL: String = {
            let norm = ServeRequestGuard.normalizeHost(bindHost)
            if norm.isEmpty || norm == "0.0.0.0" || norm == "::" || norm == "localhost" || norm == "127.0.0.1" {
                return "http://127.0.0.1:\(boundPort)"
            }
            if norm == "::1" {
                return "http://[::1]:\(boundPort)"
            }
            return norm.contains(":") ? "http://[\(norm)]:\(boundPort)" : "http://\(norm):\(boundPort)"
        }()
        let cronTicker = CronServeTicker(serverURL: localServerURL)
        if !isPrivate { cronTicker.start() }
        defer { cronTicker.stop() }

        #if !os(Windows)
        if interactiveKeys {
            Self.startTerminalControls(
                stopBox: stopBox,
                engine: engine,
                workspaceBox: workspaceBox,
                baseURL: baseURL,
                uiEnabled: serveUI,
                out: out,
                palette: stderrPalette,
                log: serveLog
            )
        }
        #endif

        let keepWarmEnabled = cfg.keepWarm

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                while !stopBox.isStopped {
                    guard let accepted = ServeSocket.acceptClientWithPeer(serverFD) else {
                        if stopBox.isStopped { break }
                        Thread.sleep(forTimeInterval: 0.05)
                        continue
                    }
                    workerQueue.async {
                        Self.handleClient(
                            fd: accepted.fd,
                            peerIP: accepted.peerIP,
                            engine: engine,
                            boundPort: boundPort,
                            localServerURL: localServerURL,
                            allowedHosts: allowedHosts,
                            localIPs: localIPs,
                            trustLoopbackProxy: trustLoopbackProxy,
                            tailscaleOwnerLogin: tailscaleOwnerLogin,
                            restrictToTailscaleOwner: restrictToTailscaleOwner,
                            keepWarmEnabled: keepWarmEnabled,
                            workspaceBox: workspaceBox,
                            isExposed: isExposed,
                            pulls: pulls,
                            tavilyOAuthPending: tavilyOAuthPending,
                            uiEnabled: serveUI,
                            quiet: out.options.quiet,
                            palette: stderrPalette,
                            log: serveLog
                        )
                    }
                }
                serveLog.printShutdownSummary()
                done.resume()
            }
        }
        // Cancelled here, not in the accept loop: Swift 6 on Linux refuses to send the
        // non-Sendable signal sources into that closure.
        #if !os(Windows)
        sigInt.cancel()
        sigTerm.cancel()
        #endif
    }

    static func bindWithFallback(
        host: String,
        preferredPort: UInt16,
        allowFallback: Bool = false,
        quiet: Bool,
        palette: Palette
    ) throws -> (ServeSocket.Handle, UInt16) {
        do {
            let fd = try ServeSocket.openListening(host: host, port: preferredPort)
            return (fd, preferredPort)
        } catch let firstError {
            guard allowFallback else {
                let desc = String(describing: firstError)
                if desc.contains("Could not bind") {
                    throw RunError("Port \(preferredPort) is already in use on \(host). Stop the process using port \(preferredPort) or pass another --port.")
                }
                throw firstError
            }
            let maxCandidate = min(Int(UInt16.max), Int(preferredPort) + 10)
            if Int(preferredPort) < maxCandidate {
                for rawCandidate in (Int(preferredPort) + 1)...maxCandidate {
                    let candidate = UInt16(rawCandidate)
                    if let fd = try? ServeSocket.openListening(host: host, port: candidate) {
                        if !quiet {
                            Terminal.writeError("  \(palette.warn("Port \(preferredPort) is in use. Serving on \(candidate) instead."))\n")
                        }
                        return (fd, candidate)
                    }
                }
            }
            throw firstError
        }
    }

    #if os(Windows)
    nonisolated(unsafe) private static var activeStopBox: StopFlag?

    private static let windowsCtrlHandler: PHANDLER_ROUTINE = { ctrlType in
        switch ctrlType {
        case DWORD(CTRL_C_EVENT), DWORD(CTRL_BREAK_EVENT), DWORD(CTRL_CLOSE_EVENT):
            Serve.activeStopBox?.stop()
            return true
        default:
            return false
        }
    }

    private static func installWindowsStopHandler(_ stopBox: StopFlag) {
        activeStopBox = stopBox
        _ = SetConsoleCtrlHandler(windowsCtrlHandler, true)
    }

    private static func removeWindowsStopHandler() {
        _ = SetConsoleCtrlHandler(windowsCtrlHandler, false)
        activeStopBox = nil
    }
    #endif

    private static func openInBrowser(_ urlString: String) {
        let proc = Process()
        #if os(macOS)
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [urlString]
        #elseif os(Windows)
        proc.executableURL = URL(fileURLWithPath: "C:\\Windows\\System32\\cmd.exe")
        proc.arguments = ["/c", "start", "", urlString]
        #else
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["xdg-open", urlString]
        #endif
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
    }

    private static func printStartupPanel(
        loaded: LoadedLLM,
        backend: String,
        contextLength: Int,
        baseURL: String,
        tailscaleNote: String?,
        tailscaleOwnerLogin: String? = nil,
        isExposed: Bool,
        keepWarm: Bool = false,
        workspace: WorkspaceScope?,
        uiEnabled: Bool,
        autoOpened: Bool,
        piConfigPath: String?,
        gooseConfigPath: String? = nil,
        syncedHarnesses: [String] = [],
        interactiveKeys: Bool = false,
        palette p: Palette
    ) {
        let width = min(max(66, Terminal.columns - 4), 88)
        let edBadge = loaded.edition == .desertAntSilver
            ? p.silverBadge()
            : p.editionLabel(loaded.edition.shortLabel)
        let cpuSuffix = backend == "CPU" ? " · CPU" : ""
        let machine = LLMMemory.hardwareSummary() + cpuSuffix
        let ctxLabel = ChatChrome.formatContextWindow(contextLength, maxContextLength: loaded.llm.info.maxPositions)
        let mem = LLMMemory.formatBytes(LLMMemory.currentDirtyBytes())
        let toolCount = SpecialistToolRegistry.definitions().count + (workspace.map { $0.writable ? 5 : 3 } ?? 0)
        let clickableURL = p.enabled
            ? "\u{1B}]8;;\(baseURL)\u{1B}\\\(p.bold(p.ok(baseURL)))\u{1B}]8;;\u{1B}\\"
            : baseURL

        Terminal.writeError("\n")
        if p.enabled {
            Terminal.writeError("  \(p.mark(Brand.mark)) \(p.wordmark(Brand.name))  \(p.faint(Brand.line))\n\n")
        }
        Terminal.writeError("  \(p.model(loaded.displayName))  \(edBadge)  \(p.ok("● ready"))\n")
        Terminal.writeError("  \(p.dim("\(machine)  ·  \(ctxLabel)  ·  \(mem)  ·  \(toolCount) local tools"))\n")
        Terminal.writeError("  \(p.rule(width - 2))\n")

        let addrLabel = uiEnabled ? "Web chat" : (tailscaleNote != nil ? "Tailscale" : "Address")
        let tsSuffix = tailscaleNote.map { "  \(p.faint("(\($0))"))" } ?? ""
        Terminal.writeError("  \(p.dim(addrLabel.padding(toLength: 14, withPad: " ", startingAt: 0)))\(clickableURL)\(tsSuffix)\n")
        if autoOpened {
            Terminal.writeError("  \(String(repeating: " ", count: 14))\(p.faint("Opened in your browser. Pass --no-open to stop this."))\n")
        }
        if let ws = workspace {
            let mode = ws.writable ? "read & write" : "read-only"
            Terminal.writeError("  \(p.dim("Folder".padding(toLength: 14, withPad: " ", startingAt: 0)))\(p.ink(ws.shortPath))  \(p.faint("(\(mode))"))\n")
        }
        if isExposed {
            let note: String
            if let owner = tailscaleOwnerLogin {
                note = "Private to \(owner) via Tailscale (pass --public to share on your tailnet)."
            } else {
                note = (workspace?.writable == true)
                    ? "No auth. Anyone on this network can chat and edit this folder (--read-only or --no-dir)."
                    : "No auth. Anyone on this network can use this server."
            }
            Terminal.writeError("  \(p.dim("Access".padding(toLength: 14, withPad: " ", startingAt: 0)))\(p.faint(note))\n")
        }
        if let ctxNote = ChatChrome.formatContextNote(loaded.llm.defaultContextNote) {
            Terminal.writeError("  \(p.dim("Context".padding(toLength: 14, withPad: " ", startingAt: 0)))\(p.faint(ctxNote))\n")
        }
        if let memWarning = WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: loaded.fileSizeBytes,
            keepWarm: keepWarm
        ) {
            let styled = keepWarm ? p.faint(memWarning) : p.warn(memWarning)
            Terminal.writeError("  \(p.dim("Memory".padding(toLength: 14, withPad: " ", startingAt: 0)))\(styled)\n")
        } else if keepWarm {
            Terminal.writeError("  \(p.dim("Keep warm".padding(toLength: 14, withPad: " ", startingAt: 0)))\(p.faint("Enabled (1-token touch after idle or wake)."))\n")
        }
        Terminal.writeError("  \(p.dim("OpenAI".padding(toLength: 14, withPad: " ", startingAt: 0)))POST /v1/chat/completions  \(p.faint("tools, streaming, diffusion"))\n")
        Terminal.writeError("  \(p.dim("Anthropic".padding(toLength: 14, withPad: " ", startingAt: 0)))POST /v1/messages          \(p.faint("tools, streaming"))\n")
        Terminal.writeError("  \(p.dim("Specialists".padding(toLength: 14, withPad: " ", startingAt: 0)))POST /v1/specialists/<id>  \(p.faint("audio: /v1/audio/transcriptions"))\n")
        Terminal.writeError("  \(p.dim("Discovery".padding(toLength: 14, withPad: " ", startingAt: 0)))GET  /v1/models  ·  /v1/tools  ·  /health\n")
        Terminal.writeError("  \(p.rule(width - 2))\n")

        if let piPath = piConfigPath {
            Terminal.writeError("  \(p.ok("✓")) \(p.dim("Pi ready"))    pi --provider desert-ant --model \(loaded.modelID)  \(p.faint("(\(piPath))"))\n")
        } else {
            Terminal.writeError("  \(p.faint("Pi            da serve \(loaded.modelID) --configure-pi"))\n")
        }
        if let goosePath = gooseConfigPath {
            Terminal.writeError("  \(p.ok("✓")) \(p.dim("Goose ready")) GOOSE_PROVIDER=desert-ant GOOSE_MODEL=\(loaded.modelID) goose session  \(p.faint("(\(goosePath))"))\n")
        } else {
            Terminal.writeError("  \(p.faint("Goose         da serve \(loaded.modelID) --configure-goose"))\n")
        }
        if !syncedHarnesses.isEmpty {
            let names = syncedHarnesses.joined(separator: " and ")
            Terminal.writeError("  \(p.ok("✓")) \(p.dim("Synced"))      Updated local loopback URL for \(names).\n")
        }
        Terminal.writeError("  \(p.faint("Claude Code   ANTHROPIC_BASE_URL=\(baseURL) ANTHROPIC_API_KEY=local claude"))\n")
        Terminal.writeError("  \(p.faint("OpenAI apps   OPENAI_BASE_URL=\(baseURL)/v1 OPENAI_API_KEY=local"))\n")
        Terminal.writeError("  \(p.faint("MCP Server    da mcp  (or: da skills --mcp)"))\n")
        Terminal.writeError("  \(p.rule(width - 2))\n")
        if interactiveKeys {
            Terminal.writeError("  \(p.dim("Keys          "))\(p.ink("o")) \(p.faint("open"))  \(p.faint("·"))  \(p.ink("m")) \(p.faint("model"))  \(p.faint("·"))  \(p.ink("e")) \(p.faint("edition"))  \(p.faint("·"))  \(p.ink("f")) \(p.faint("folder"))  \(p.faint("·"))  \(p.ink("s")) \(p.faint("storage"))  \(p.faint("·"))  \(p.ink("q")) \(p.faint("quit"))\n")
        } else {
            Terminal.writeError("  \(p.faint("Live requests (Ctrl+C to stop)"))\n")
        }
        Terminal.writeError("\n")
    }

    #if !os(Windows)
    private enum ServeFolderAction {
        case defaultFolder
        case customFolder
        case toggleMode
        case disconnect
    }

    /// Runs a lightweight non-blocking raw-TTY key listener while `da serve` is running so
    /// users can open the browser, switch models/editions, change working folder, or change
    /// model storage directly from the terminal.
    private static func startTerminalControls(
        stopBox: StopFlag,
        engine: ServeEngine,
        workspaceBox: WorkspaceBox,
        baseURL: String,
        uiEnabled: Bool,
        out: Output,
        palette p: Palette,
        log: ServeLog
    ) {
        DispatchQueue.global(qos: .userInteractive).async {
            var original = termios()
            guard tcgetattr(STDIN_FILENO, &original) == 0 else { return }

            func enterRaw() -> Bool {
                var raw = original
                raw.c_lflag &= ~tcflag_t(ICANON | ECHO | ISIG)
                withUnsafeMutableBytes(of: &raw.c_cc) { bytes in
                    bytes[Int(VMIN)] = 1
                    bytes[Int(VTIME)] = 0
                }
                return tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0
            }

            func leaveRaw() {
                _ = tcsetattr(STDIN_FILENO, TCSANOW, &original)
            }

            guard enterRaw() else { return }
            defer { leaveRaw() }

            while !stopBox.isStopped {
                var pfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, 150)
                if ready <= 0 { continue }
                if (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 { break }
                var byte: UInt8 = 0
                let n = read(STDIN_FILENO, &byte, 1)
                guard n == 1 else { break }

                switch byte {
                case 0x03, 0x04, 0x71, 0x51: // Ctrl+C, Ctrl+D, q, Q
                    leaveRaw()
                    stopBox.stop()
                    return

                case 0x6F, 0x4F: // o, O -> open browser
                    if uiEnabled {
                        Self.openInBrowser(baseURL)
                        Terminal.writeError("  \(p.ok("✓")) \(p.dim("Opened")) \(p.ink(baseURL))\n")
                    } else {
                        Terminal.writeError("  \(p.dim("Web UI is disabled (--no-ui). Server URL:")) \(p.ink(baseURL))\n")
                    }

                case 0x6D, 0x4D: // m, M -> switch active model
                    leaveRaw()
                    Self.handleTerminalModelSwitch(engine: engine, palette: p, log: log)
                    guard !stopBox.isStopped, enterRaw() else { return }

                case 0x65, 0x45: // e, E -> toggle Silver / Standard edition
                    leaveRaw()
                    Self.handleTerminalEditionToggle(engine: engine, palette: p, log: log)
                    guard !stopBox.isStopped, enterRaw() else { return }

                case 0x66, 0x46: // f, F -> change working folder
                    leaveRaw()
                    Self.handleTerminalFolderMenu(workspaceBox: workspaceBox, palette: p)
                    guard !stopBox.isStopped, enterRaw() else { return }

                case 0x73, 0x53: // s, S -> change model storage
                    leaveRaw()
                    Terminal.writeError("\n")
                    do {
                        _ = try ModelStoragePicker.chooseAndSave(
                            allowBack: false,
                            out: out,
                            palette: p
                        )
                    } catch {
                        Terminal.writeError("  \(p.warn("\(error)"))\n")
                    }
                    Terminal.writeError("\n")
                    guard !stopBox.isStopped, enterRaw() else { return }

                case 0x68, 0x48, 0x3F: // h, H, ? -> status + keys
                    let snap = engine.currentSnapshot()
                    let wsText = workspaceBox.current.map { "\($0.shortPath) (\($0.writable ? "read & write" : "read-only"))" } ?? "none"
                    Terminal.writeError("\n")
                    Terminal.writeError("  \(p.dim("Active        "))\(p.model(snap.loaded.displayName)) \(p.faint("(\(snap.loaded.edition.shortLabel))"))  \(p.faint("·"))  \(p.ink(baseURL))\n")
                    Terminal.writeError("  \(p.dim("Folder        "))\(p.ink(wsText))\n")
                    Terminal.writeError("  \(p.dim("Storage       "))\(p.ink(CacheLocation.displayPath(CacheLocation.root)))\n")
                    Terminal.writeError("  \(p.dim("Keys          "))\(p.ink("o")) \(p.faint("open"))  \(p.faint("·"))  \(p.ink("m")) \(p.faint("model"))  \(p.faint("·"))  \(p.ink("e")) \(p.faint("edition"))  \(p.faint("·"))  \(p.ink("f")) \(p.faint("folder"))  \(p.faint("·"))  \(p.ink("s")) \(p.faint("storage"))  \(p.faint("·"))  \(p.ink("q")) \(p.faint("quit"))\n\n")

                case 0x1B: // Drain stray escape sequence (arrow keys, etc.)
                    var drainPfd = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                    while poll(&drainPfd, 1, 15) > 0 {
                        var discard: UInt8 = 0
                        if read(STDIN_FILENO, &discard, 1) <= 0 { break }
                    }

                default:
                    break
                }
            }
        }
    }

    private static func runBlockingDownload(
        entry: CuratedLLM,
        edition: LLMEditionPreference?,
        modelDir: String?,
        backend: LLMBackendPreference,
        checkHardware: Bool
    ) throws {
        let sem = DispatchSemaphore(value: 0)
        final class ErrorBox: @unchecked Sendable { var error: Error? }
        let box = ErrorBox()
        Task.detached {
            do {
                _ = try await LLMRuntime.ensureDownloaded(
                    entry: entry,
                    editionPreference: edition,
                    modelDir: modelDir,
                    backend: backend,
                    checkHardware: checkHardware,
                    quiet: false
                )
            } catch {
                box.error = error
            }
            sem.signal()
        }
        sem.wait()
        if let err = box.error { throw err }
    }

    private static func handleTerminalModelSwitch(
        engine: ServeEngine,
        palette p: Palette,
        log: ServeLog
    ) {
        Terminal.writeError("\n")
        let snap = engine.currentSnapshot()
        let caps = LLMDeviceCapabilities.current(cacheRoot: CacheLocation.cacheRootOverride)
        guard case .selected(let picked) = ModelPicker.pickLLMStep(
            title: "Switch active model",
            capabilities: caps,
            extraDir: engine.modelDir,
            defaultModelID: snap.loaded.modelID,
            allowBack: false,
            palette: p
        ) else {
            Terminal.writeError("\n")
            return
        }
        let targetEdition = engine.editionPreference ?? picked.defaultEdition
        do {
            if LLMCatalog.findLocal(for: picked, edition: targetEdition, extraDir: engine.modelDir) == nil {
                try Self.runBlockingDownload(
                    entry: picked,
                    edition: targetEdition,
                    modelDir: engine.modelDir,
                    backend: engine.backend,
                    checkHardware: engine.checkHardware
                )
            }
            try engine.ensureModel(
                requestedID: "\(picked.id):\(targetEdition.rawValue)",
                quiet: false,
                palette: p,
                log: log
            )
        } catch {
            Terminal.writeError("  \(p.warn("Could not switch model: \(error)"))\n")
        }
        Terminal.writeError("\n")
    }

    private static func handleTerminalEditionToggle(
        engine: ServeEngine,
        palette p: Palette,
        log: ServeLog
    ) {
        let snap = engine.currentSnapshot()
        guard let entry = LLMCatalog.resolve(snap.loaded.modelID) else {
            Terminal.writeError("  \(p.dim("Edition switching is only available for catalog models."))\n")
            return
        }
        let target: LLMEditionPreference = snap.loaded.edition == .desertAntSilver ? .standard : .silver
        let label = target == .silver ? "Silver" : "Standard (4-bit)"
        Terminal.writeError("\n")
        do {
            if LLMCatalog.findLocal(for: entry, edition: target, extraDir: engine.modelDir) == nil {
                let confirmed = TerminalPrompt.confirm(
                    "Download \(entry.displayName) \(label) now?",
                    defaultYes: true,
                    palette: p
                )
                guard confirmed else {
                    Terminal.writeError("  \(p.dim("Kept \(entry.displayName) (\(snap.loaded.edition.shortLabel))."))\n\n")
                    return
                }
                try Self.runBlockingDownload(
                    entry: entry,
                    edition: target,
                    modelDir: engine.modelDir,
                    backend: engine.backend,
                    checkHardware: engine.checkHardware
                )
            }
            engine.setEditionPreference(target)
            try engine.ensureModel(
                requestedID: "\(entry.id):\(target.rawValue)",
                quiet: false,
                palette: p,
                log: log
            )
        } catch {
            Terminal.writeError("  \(p.warn("Could not switch edition: \(error)"))\n")
        }
        Terminal.writeError("\n")
    }

    private static func handleTerminalFolderMenu(
        workspaceBox: WorkspaceBox,
        palette p: Palette
    ) {
        Terminal.writeError("\n")
        let current = workspaceBox.current
        var choices: [PromptChoice<ServeFolderAction>] = [
            PromptChoice(
                value: .defaultFolder,
                title: "Use \(WorkspaceConfig.defaultDisplayPath)",
                subtitle: "Dedicated local folder (read & write)"
            ),
            PromptChoice(
                value: .customFolder,
                title: "Choose another folder",
                subtitle: "Enter any local folder path on this machine"
            ),
        ]
        if let ws = current {
            choices.append(PromptChoice(
                value: .toggleMode,
                title: ws.writable ? "Switch to read-only" : "Switch to read & write",
                subtitle: ws.shortPath
            ))
            choices.append(PromptChoice(
                value: .disconnect,
                title: "Disconnect folder",
                subtitle: "Chat without local folder access"
            ))
        }
        let hint = current.map { "Current: \($0.shortPath) (\($0.writable ? "read & write" : "read-only"))" }
            ?? "No working folder connected"
        guard let picked = TerminalPrompt.choose(
            "Working folder",
            hint: hint,
            choices: choices,
            defaultIndex: 0,
            palette: p
        ) else {
            Terminal.writeError("\n")
            return
        }
        do {
            switch picked {
            case .defaultFolder:
                let scope = try WorkspaceConfig.save(path: WorkspaceConfig.defaultFolderURL.path, writable: true, createIfMissing: true)
                workspaceBox.set(scope)
                Terminal.writeError("  \(p.ok("✓")) \(p.dim("Working folder:")) \(p.ink(scope.shortPath)) \(p.faint("(read & write)"))\n")
            case .customFolder:
                Terminal.writeError("  \(p.dim("Folder path (e.g. ~/Documents/notes):")) ")
                let line = TerminalPrompt.readLineInterruptible()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !line.isEmpty {
                    let scope = try WorkspaceConfig.save(path: line, writable: true, createIfMissing: true)
                    workspaceBox.set(scope)
                    Terminal.writeError("  \(p.ok("✓")) \(p.dim("Working folder:")) \(p.ink(scope.shortPath)) \(p.faint("(read & write)"))\n")
                }
            case .toggleMode:
                if let ws = current {
                    let nextWritable = !ws.writable
                    let scope = try WorkspaceConfig.save(path: ws.rootURL.path, writable: nextWritable, createIfMissing: false)
                    workspaceBox.set(scope)
                    let mode = nextWritable ? "read & write" : "read-only"
                    Terminal.writeError("  \(p.ok("✓")) \(p.dim("Working folder:")) \(p.ink(scope.shortPath)) \(p.faint("(\(mode))"))\n")
                }
            case .disconnect:
                WorkspaceConfig.clear()
                workspaceBox.set(nil)
                Terminal.writeError("  \(p.ok("✓")) \(p.dim("Working folder disconnected."))\n")
            }
        } catch {
            Terminal.writeError("  \(p.warn("Could not update folder: \(error)"))\n")
        }
        Terminal.writeError("\n")
    }
    #endif

    private static func logRequest(
        route: String,
        stream: Bool,
        status: Int,
        metrics: LLMGenerationMetrics,
        toolCalls: Int = 0,
        log: ServeLog
    ) {
        log.logCompletion(route: route, stream: stream, status: status, metrics: metrics, toolCalls: toolCalls)
    }

    final class ServeLog: @unchecked Sendable {
        private let lock = NSLock()
        private let palette: Palette
        private let quiet: Bool
        private let sink: (String) -> Void
        private let startedAt = Date().timeIntervalSinceReferenceDate
        private var requestCount = 0
        private var totalTokens = 0

        init(palette: Palette, quiet: Bool, sink: @escaping (String) -> Void = { Terminal.writeError($0) }) {
            self.palette = palette
            self.quiet = quiet
            self.sink = sink
        }

        private func timestamp() -> String {
            var t = time_t(Date().timeIntervalSince1970)
            var tmVal = tm()
            #if os(Windows)
            localtime_s(&tmVal, &t)
            #else
            localtime_r(&t, &tmVal)
            #endif
            return String(format: "%02d:%02d:%02d", tmVal.tm_hour, tmVal.tm_min, tmVal.tm_sec)
        }

        private func emit(_ line: String) {
            guard !quiet else { return }
            lock.lock()
            sink(line)
            lock.unlock()
        }

        func logCompletion(route: String, stream: Bool, status: Int, metrics: LLMGenerationMetrics, toolCalls: Int = 0) {
            lock.lock()
            requestCount += 1
            totalTokens += metrics.generatedTokens
            lock.unlock()
            guard !quiet else { return }

            let p = palette
            let ts = p.faint(timestamp())
            let dot = status < 400 ? p.ok("●") : p.err("✗")
            let code = status < 400 ? p.ok("\(status)") : p.err("\(status)")
            let routeCol = p.dim(route.padding(toLength: 26, withPad: " ", startingAt: 0))
            let modeTag = p.faint(stream ? "sse " : "json")
            let toks = p.dim(String(format: "%4d tok", metrics.generatedTokens))
            let speed = p.accent(String(format: "%6.1f tok/s", metrics.decodeTokPerSec))
            let ttft = p.faint(String(format: "%4.0fms ttft", metrics.ttftMs))
            let toolsSuffix = toolCalls > 0 ? "  " + p.model("+\(toolCalls) \(toolCalls == 1 ? "tool" : "tools")") : ""
            emit("  \(ts)  \(dot) \(code)  \(routeCol)  \(modeTag)  \(toks)  \(speed)  \(ttft)\(toolsSuffix)\n")
        }

        func logEvent(route: String, status: Int, detail: String, elapsedMs: Double? = nil) {
            lock.lock()
            requestCount += 1
            lock.unlock()
            guard !quiet else { return }

            let p = palette
            let ts = p.faint(timestamp())
            let dot = status < 400 ? p.ok("●") : p.err("✗")
            let code = status < 400 ? p.ok("\(status)") : p.err("\(status)")
            let routeCol = p.dim(route.padding(toLength: 26, withPad: " ", startingAt: 0))
            let detailCol = status < 400 ? p.dim(detail) : p.err(detail)
            let timeCol: String
            if let ms = elapsedMs {
                let s = ms >= 1000 ? String(format: "%.1fs", ms / 1000.0) : String(format: "%.0fms", ms)
                timeCol = "  " + p.faint(s)
            } else {
                timeCol = ""
            }
            emit("  \(ts)  \(dot) \(code)  \(routeCol)  \(detailCol)\(timeCol)\n")
        }

        func logModelLoading(displayName: String, edition: String) {
            guard !quiet else { return }
            let p = palette
            let ts = p.faint(timestamp())
            emit("  \(ts)  \(p.accent("⇄"))  \(p.dim("Loading")) \(p.model(displayName)) \(p.faint("(\(edition))"))\n")
        }

        func logModelSwitch(displayName: String, edition: String, seconds: Double) {
            guard !quiet else { return }
            let p = palette
            let ts = p.faint(timestamp())
            emit("  \(ts)  \(p.accent("⇄"))  \(p.dim("Switched model to")) \(p.model(displayName)) \(p.faint("(\(edition)) in \(String(format: "%.1fs", seconds))"))\n")
        }

        func printShutdownSummary() {
            guard !quiet else { return }
            lock.lock()
            let reqs = requestCount
            let toks = totalTokens
            let elapsed = max(0, Date().timeIntervalSinceReferenceDate - startedAt)
            lock.unlock()

            let p = palette
            let up: String
            if elapsed >= 3600 {
                up = String(format: "%dh %dm", Int(elapsed) / 3600, (Int(elapsed) % 3600) / 60)
            } else if elapsed >= 60 {
                up = String(format: "%dm %ds", Int(elapsed) / 60, Int(elapsed) % 60)
            } else {
                up = String(format: "%.1fs", elapsed)
            }
            let reqLabel = "\(reqs) \(reqs == 1 ? "request" : "requests")"
            let parts = [p.dim("Stopped"), p.dim(reqLabel), p.dim("\(toks) tok"), p.faint("up \(up)")]
            emit("\n  \(parts.joined(separator: p.faint("  ·  ")))\n\n")
        }
    }

    private final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stopped = false
        private let serverFD: ServeSocket.Handle

        init(serverFD: ServeSocket.Handle) { self.serverFD = serverFD }

        var isStopped: Bool {
            lock.lock(); defer { lock.unlock() }
            return stopped
        }

        func stop() {
            lock.lock()
            let already = stopped
            stopped = true
            lock.unlock()
            if !already {
                DownloadState.ActiveRegistry.shared.cancelAll()
                CronActiveRegistry.shared.cancelAll()
                ServeSocket.shutdownAndClose(serverFD)
            }
        }
    }

    private static func handleClient(
        fd: ServeSocket.Handle,
        peerIP: String?,
        engine: ServeEngine,
        boundPort: UInt16,
        localServerURL: String,
        allowedHosts: Set<String>,
        localIPs: Set<String>,
        trustLoopbackProxy: Bool,
        tailscaleOwnerLogin: String?,
        restrictToTailscaleOwner: Bool,
        keepWarmEnabled: Bool,
        workspaceBox: WorkspaceBox,
        isExposed: Bool,
        pulls: ServePull.Jobs,
        tavilyOAuthPending: TavilyOAuth.PendingStore,
        uiEnabled: Bool,
        quiet: Bool,
        palette: Palette,
        log: ServeLog
    ) {
        defer { ServeSocket.close(fd) }
        guard let req = readHTTPRequest(fd: fd) else { return }

        let path = req.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? req.path
        if case .forbidden(let reason) = ServeRequestGuard.check(
            method: req.method,
            path: path,
            headers: req.headers,
            extraAllowedHosts: allowedHosts
        ) {
            let body = OpenAIFormat.encodeError(message: reason, type: "permission_error")
            sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
            log.logEvent(route: "\(req.method) \(path)", status: 403, detail: reason)
            return
        }
        let isLocalClient = ServeRequestGuard.isLocalClient(
            peerIP: peerIP,
            headers: req.headers,
            trustForwardedForFromLoopback: trustLoopbackProxy,
            localIPs: localIPs
        )
        let isTailscaleOwner = ServeRequestGuard.isTailscaleOwner(
            peerIP: peerIP,
            headers: req.headers,
            trustTailscaleProxy: trustLoopbackProxy,
            ownerLogin: tailscaleOwnerLogin
        )
        if case .forbidden(let reason) = ServeRequestGuard.checkTailscaleAccess(
            restrictToOwner: restrictToTailscaleOwner,
            isLocalClient: isLocalClient,
            isTailscaleOwner: isTailscaleOwner
        ) {
            let body = OpenAIFormat.encodeError(message: reason, type: "permission_error")
            sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
            log.logEvent(route: "\(req.method) \(path)", status: 403, detail: "tailscale user not owner")
            return
        }
        let requestIsRemote = isExposed && !isLocalClient && !isTailscaleOwner
        let allowWorkspaceSwitch = !requestIsRemote
        let allowNativeFolderPicker = !isExposed || isLocalClient
        let workspace = workspaceBox.current
        // A browser request may carry a tool call a prompt injection wrote, so it only reaches
        // uploads and the working folder. Local non-browser clients can already read any file.
        let restrictSpecialistPaths = workspace != nil || requestIsRemote || req.headers["origin"] != nil
        let allowModelSwap = !ServeRequestGuard.isCrossOrigin(headers: req.headers)

        if req.method == "OPTIONS" {
            let isOpenPath = ServeRequestGuard.isOpenInferenceRoute(method: "POST", path: path)
                || ServeRequestGuard.isOpenInferenceRoute(method: "GET", path: path)
            sendResponse(fd: fd, status: "204 No Content", contentType: "text/plain", body: Data(), allowCrossOrigin: isOpenPath)
            return
        }

        if req.method == "GET", path == "/", uiEnabled {
            let snap = engine.currentSnapshot()
            let html = ServeUI.html(
                activeModelID: snap.loaded.modelID,
                displayName: snap.loaded.displayName,
                edition: snap.loaded.edition.shortLabel,
                hardware: LLMMemory.hardwareSummary(),
                isDiffusion: snap.loaded.llm.info.isDiffusion,
                supportsVision: snap.loaded.llm.info.supportsVision,
                workspace: workspace?.displayName,
                workspaceWritable: workspace?.writable ?? false,
                workspacePath: workspace?.shortPath,
                // Keep browser tab titles instant and zero-cost: cold-loading the `title`
                // specialist on top of a large loaded LLM adds startup overhead.
                titleSpecialistReady: false
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8))
            log.logEvent(route: "GET  /", status: 200, detail: "web chat (\(snap.loaded.displayName))")
            return
        }

        if req.method == "GET", path.hasPrefix("/assets/"), uiEnabled {
            let rel = String(path.dropFirst("/assets/".count))
            if let asset = ServeUI.asset(at: rel) {
                let inm = req.headers["if-none-match"]?.trimmingCharacters(in: .whitespaces)
                if let inm, inm == asset.etag || inm == "W/\(asset.etag)" {
                    sendResponse(
                        fd: fd,
                        status: "304 Not Modified",
                        contentType: asset.contentType,
                        body: Data(),
                        cacheControl: asset.cacheControl,
                        extraHeaders: ["ETag: \(asset.etag)"]
                    )
                } else {
                    sendResponse(
                        fd: fd,
                        status: "200 OK",
                        contentType: asset.contentType,
                        body: asset.data,
                        cacheControl: asset.cacheControl,
                        extraHeaders: ["ETag: \(asset.etag)"]
                    )
                }
            } else {
                let body = OpenAIFormat.encodeError(message: "Asset not found: \(path)", type: "not_found_error")
                sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", uiEnabled, let icon = ServeUI.rootIcon(at: path) {
            sendResponse(fd: fd, status: "200 OK", contentType: icon.contentType, body: icon.data, cacheControl: icon.cacheControl)
            return
        }

        if req.method == "POST", path == "/v1/uploads", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "File uploads are only allowed on this machine or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let contentType = req.headers["content-type"] ?? "image/png"
            let rawName = req.headers["x-filename"].map { $0.removingPercentEncoding ?? $0 }
            do {
                let info = try ServeUI.saveUpload(data: req.body, contentType: contentType, originalName: rawName)
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(info))
                let kb = max(1, (info.bytes + 512) / 1024)
                log.logEvent(route: "POST /v1/uploads", status: 200, detail: "\(info.filename) (\(kb) KB)")
            } catch {
                let nsErr = error as NSError
                let statusCode = (nsErr.domain == "ServeUI" && nsErr.code == 413) ? 413 : 400
                let statusLine = statusCode == 413 ? "413 Payload Too Large" : "400 Bad Request"
                let message = error.localizedDescription
                let body = OpenAIFormat.encodeError(message: message, type: "invalid_request_error")
                sendResponse(fd: fd, status: statusLine, contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/uploads", status: statusCode, detail: message)
            }
            return
        }

        if req.method == "GET", path.hasPrefix("/uploads/"), uiEnabled {
            let name = String(path.dropFirst("/uploads/".count))
            if let asset = ServeUI.loadUpload(named: name) {
                // Uploaded files are user data: never let one run script on this origin.
                sendResponse(
                    fd: fd,
                    status: "200 OK",
                    contentType: asset.contentType,
                    body: asset.data,
                    cacheControl: asset.cacheControl,
                    extraHeaders: ["Content-Security-Policy: sandbox; default-src 'none'; img-src 'self'; media-src 'self'"]
                )
            } else {
                let body = OpenAIFormat.encodeError(message: "Upload not found: \(path)", type: "not_found_error")
                sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/benchmark/targets", uiEnabled {
            let snap = engine.currentSnapshot()
            let resp = BenchmarkServerSupport.discoverTargets(
                activeModelID: snap.loaded.modelID,
                activeDisplayName: snap.loaded.displayName,
                activeEdition: snap.loaded.edition,
                activeIsDiffusion: snap.loaded.llm.info.isDiffusion,
                extraDir: engine.modelDir
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            return
        }

        if req.method == "GET", path == "/v1/tools" {
            struct ToolEntry: Encodable {
                struct Fn: Encodable {
                    let name: String
                    let description: String?
                    let parameters: ToolJSONValue?
                }
                let type: String
                let function: Fn
            }
            struct ToolListResponse: Encodable {
                let object: String
                let data: [ToolEntry]
            }
            let queryItems = URLComponents(string: "http://localhost\(req.path)")?.queryItems ?? []
            let compactVal = queryItems.first(where: { $0.name == "compact" })?.value
            let compact = compactVal == "1" || compactVal == "true"
            var allDefs = compact
                ? [SpecialistDispatcher.definition()]
                : SpecialistToolRegistry.definitions()
            if uiEnabled && allowWorkspaceSwitch {
                allDefs.append(ScratchpadStore.toolDefinition())
            }
            if let ws = workspace {
                var wsDefs = WorkspaceScope.toolDefinitions(for: ws)
                if ws.writable && allowWorkspaceSwitch {
                    wsDefs.append(WorkspaceRunner.definition(for: ws))
                }
                allDefs = wsDefs + allDefs
            }
            let defs = allDefs.map {
                ToolEntry(type: "function", function: .init(name: $0.name, description: $0.description, parameters: $0.parameters))
            }
            let body = OpenAIFormat.encodeJSON(ToolListResponse(object: "list", data: defs))
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
            return
        }

        // Ephemeral Scratchpad API (interactive HTML/SVG/AntCanvas sketches, works without a workspace)
        if (path == "/v1/scratchpad" || path.hasPrefix("/v1/scratchpad/")), uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Scratchpad sketches can only be viewed or modified on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            if req.body.count > 1024 * 1024 {
                let body = OpenAIFormat.encodeError(message: "Scratchpad request exceeds the 1MB body limit.")
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: body)
                return
            }
            if req.method == "GET", path == "/v1/scratchpad" {
                struct ListResp: Encodable {
                    let sketches: [ScratchpadStore.Summary]
                }
                let body = OpenAIFormat.encodeJSON(ListResp(sketches: workspaceBox.scratchpad.list()))
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                return
            }

            if req.method == "POST", path == "/v1/scratchpad" {
                struct ApplyResp: Encodable {
                    let ok: Bool
                    let result: ScratchpadStore.MutationResult
                    let sketch: ScratchpadStore.ClientRecord
                }
                do {
                    guard let jsonVal = ToolJSONValue.parsePreservingNumbers(req.body) else {
                        throw ScratchpadStore.StoreError.invalidInput("Invalid JSON body for /v1/scratchpad.")
                    }
                    let (rec, res) = try workspaceBox.scratchpad.apply(arguments: jsonVal)
                    let body = OpenAIFormat.encodeJSON(ApplyResp(ok: true, result: res, sketch: rec.clientView))
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                    log.logEvent(route: "POST /v1/scratchpad", status: 200, detail: "\(rec.id) v\(rec.version) (\(rec.kind.rawValue))")
                } catch {
                    let body = OpenAIFormat.encodeError(message: error.localizedDescription)
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                }
                return
            }

            if req.method == "POST", path == "/v1/scratchpad/restore" {
                struct RestoreReq: Decodable {
                    let id: String
                    let version: Int
                }
                struct RestoreResp: Encodable {
                    let ok: Bool
                    let sketch: ScratchpadStore.ClientRecord
                }
                do {
                    let payload = try JSONDecoder().decode(RestoreReq.self, from: req.body)
                    let rec = try workspaceBox.scratchpad.restore(id: payload.id, version: payload.version)
                    let body = OpenAIFormat.encodeJSON(RestoreResp(ok: true, sketch: rec.clientView))
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                } catch {
                    let body = OpenAIFormat.encodeError(message: error.localizedDescription)
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                }
                return
            }

            if req.method == "POST", path == "/v1/scratchpad/save" {
                struct SaveReq: Decodable {
                    let id: String
                    let path: String?
                    let preset: String?
                    let palette: String?
                }
                struct SaveResp: Encodable {
                    let ok: Bool
                    let path: String
                    let bytes: Int
                }
                do {
                    let payload = try JSONDecoder().decode(SaveReq.self, from: req.body)
                    guard let rec = workspaceBox.scratchpad.get(id: payload.id) else {
                        let body = OpenAIFormat.encodeError(message: "Scratchpad '\(payload.id)' not found.")
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                        return
                    }
                    let defaultExt = rec.kind == .svg ? "svg" : "html"
                    let relPath = (payload.path?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                        ?? "\(rec.id).\(defaultExt)"
                    let fileText: String
                    if relPath.lowercased().hasSuffix(".svg") && rec.kind == .svg {
                        fileText = AntCanvasBridge.normalizeScratchpadSvg(rec.content)
                    } else if relPath.lowercased().hasSuffix(".md") && rec.kind == .canvas {
                        fileText = "# \(rec.title)\n\n```canvas\n\(rec.content)\n```\n"
                    } else {
                        let overrides = AntCanvasBridge.ThemeOverrides(preset: payload.preset, palette: payload.palette)
                        fileText = try AntCanvasBridge.buildScratchpadHTML(
                            kind: rec.kind.rawValue,
                            content: rec.content,
                            title: rec.title,
                            overrides: overrides
                        )
                    }
                    let (savedRel, savedBytes) = try workspaceBox.mutationLock.withLock {
                        guard let activeWS = workspaceBox.current, activeWS.writable else {
                            throw RunError("Connect a writable working folder to save a scratchpad to disk.")
                        }
                        let url = try activeWS.resolveForWrite(relPath)
                        let rel = activeWS.relativePath(for: url)
                        let newBytes = Data(fileText.utf8)
                        guard newBytes.count <= WorkspaceScope.maxWriteBytes else {
                            throw RunError("File exceeds the 2MB save limit.")
                        }
                        let fm = FileManager.default
                        var isDir: ObjCBool = false
                        let existed = fm.fileExists(atPath: url.path, isDirectory: &isDir)
                        if existed && isDir.boolValue {
                            throw RunError("'\(rel)' is a directory and cannot be overwritten.")
                        }
                        let beforeBytes: Data? = existed
                            ? try WorkspaceScope.readBounded(from: url, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB save")
                            : nil
                        let beforeText = beforeBytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try WorkspaceScope.writeAtomically(newBytes, to: url)
                        if beforeBytes != newBytes {
                            let preview = existed
                                ? WorkspaceDiff.previewEdit(before: beforeText, after: fileText)
                                : WorkspaceDiff.previewCreate(content: fileText)
                            _ = workspaceBox.planStore.history.recordDirect(
                                url: url,
                                relativePath: rel,
                                toolName: "scratchpad_save",
                                summary: "saved scratchpad to \(rel) (\(preview.statsLabel))",
                                existedBefore: existed,
                                beforeBytes: beforeBytes,
                                afterBytes: newBytes,
                                addedLines: preview.added,
                                removedLines: preview.removed
                            )
                        }
                        return (rel, newBytes.count)
                    }
                    let body = OpenAIFormat.encodeJSON(SaveResp(ok: true, path: savedRel, bytes: savedBytes))
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                    log.logEvent(route: "POST /v1/scratchpad/save", status: 200, detail: "saved \(savedRel)")
                } catch {
                    let status = error.localizedDescription.contains("writable working folder") ? "403 Forbidden" : "400 Bad Request"
                    let body = OpenAIFormat.encodeError(message: error.localizedDescription)
                    sendResponse(fd: fd, status: status, contentType: "application/json", body: body)
                }
                return
            }

            if path.hasPrefix("/v1/scratchpad/") {
                let rawId = String(path.dropFirst("/v1/scratchpad/".count))
                    .removingPercentEncoding ?? ""
                guard !rawId.contains("/"), let validId = ScratchpadStore.validatedLookupId(rawId) else {
                    let body = OpenAIFormat.encodeError(message: "Invalid scratchpad id.")
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                    return
                }
                if req.method == "GET" {
                    guard let rec = workspaceBox.scratchpad.get(id: validId) else {
                        let body = OpenAIFormat.encodeError(message: "Scratchpad '\(validId)' not found.")
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                        return
                    }
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(rec.clientView))
                    return
                }
                if req.method == "DELETE" {
                    let removed = workspaceBox.scratchpad.delete(id: validId)
                    let body = OpenAIFormat.encodeJSON(["ok": removed])
                    sendResponse(fd: fd, status: removed ? "200 OK" : "404 Not Found", contentType: "application/json", body: body)
                    return
                }
            }
            let body = OpenAIFormat.encodeError(message: "Method not allowed for \(path).")
            sendResponse(fd: fd, status: "405 Method Not Allowed", contentType: "application/json", body: body)
            return
        }

        if (path == "/v1/cron" || path.hasPrefix("/v1/cron/")), uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Scheduled tasks can only be viewed or managed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            if req.method == "GET", path == "/v1/cron" {
                struct CronItem: Encodable {
                    let job: CronJob
                    let running: Bool
                    let activePid: Int32?
                    let nextIn: String
                    let recentRuns: [CronRunRecord]
                }
                struct CronListResp: Encodable {
                    let canManage: Bool
                    let schedulesFile: String
                    let jobs: [CronItem]
                }
                let jobs = CronStore.loadAll()
                let items = jobs.map { j -> CronItem in
                    let active = CronStore.activeState(for: j.id)
                    let running = active != nil || CronActiveRegistry.shared.isRunningInProcess(jobId: j.id)
                    let nextDate = j.nextRunAt.map { Date(timeIntervalSince1970: $0) }
                    return CronItem(
                        job: j,
                        running: running,
                        activePid: active?.pid,
                        nextIn: running ? "running now" : (j.enabled ? CronScheduleSpec.formatRelative(until: nextDate) : "paused"),
                        recentRuns: CronStore.readRunHistory(for: j.id, limit: 5)
                    )
                }
                let body = OpenAIFormat.encodeJSON(CronListResp(
                    canManage: allowWorkspaceSwitch,
                    schedulesFile: CronStore.defaultSchedulesFile.path,
                    jobs: items
                ))
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                return
            }

            if req.method == "POST", path == "/v1/cron" {
                guard allowWorkspaceSwitch else {
                    let body = OpenAIFormat.encodeError(
                        message: "Scheduled tasks can only be created on the machine running `da serve`.",
                        type: "permission_error"
                    )
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
                struct CreateCronReq: Decodable {
                    let schedule: String
                    let prompt: String
                    let name: String?
                    let model: String?
                    let edition: String?
                    let dir: String?
                    let readOnly: Bool?
                    let tools: Bool?
                }
                guard let create = try? JSONDecoder().decode(CreateCronReq.self, from: req.body) else {
                    let body = OpenAIFormat.encodeError(message: "Invalid JSON body for schedule.")
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                    return
                }
                let snap = engine.currentSnapshot()
                let activeEd = snap.loaded.edition == .desertAnt ? "standard" : "silver"
                let effectiveDir = (create.dir?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? workspace?.rootURL.path
                do {
                    let job = try CronStore.add(
                        schedule: create.schedule,
                        prompt: create.prompt,
                        name: create.name,
                        model: (create.model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? snap.loaded.modelID,
                        edition: create.edition ?? activeEd,
                        dir: effectiveDir,
                        readOnly: create.readOnly ?? true,
                        tools: create.tools ?? true
                    )
                    sendResponse(fd: fd, status: "201 Created", contentType: "application/json", body: OpenAIFormat.encodeJSON(job))
                    log.logEvent(route: "POST /v1/cron", status: 201, detail: "\(job.id) (\(job.scheduleSummary))")
                } catch {
                    let body = OpenAIFormat.encodeError(message: "\(error)")
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                }
                return
            }

            let suffix = String(path.dropFirst("/v1/cron/".count))
            let segs = suffix.split(separator: "/").map(String.init)
            if let jobID = segs.first, !jobID.isEmpty {
                let action = segs.count > 1 ? segs[1] : ""
                if req.method == "GET", action == "runs" {
                    let runs = CronStore.readRunHistory(for: jobID, limit: 20)
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(runs))
                    return
                }
                guard allowWorkspaceSwitch else {
                    let body = OpenAIFormat.encodeError(
                        message: "Scheduled tasks can only be managed on the machine running `da serve`.",
                        type: "permission_error"
                    )
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
                if req.method == "POST", action == "run" {
                    guard let job = CronStore.find(idOrName: jobID) else {
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Schedule not found."))
                        return
                    }
                    if CronStore.activeState(for: job.id) != nil || CronActiveRegistry.shared.isRunningInProcess(jobId: job.id) {
                        sendResponse(fd: fd, status: "409 Conflict", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Schedule is already running."))
                        return
                    }
                    Task.detached {
                        _ = try? await CronRunner.runJob(job, preferredServerURL: localServerURL, source: "web")
                    }
                    struct StartedResp: Encodable { let id: String; let started: Bool }
                    sendResponse(fd: fd, status: "202 Accepted", contentType: "application/json", body: OpenAIFormat.encodeJSON(StartedResp(id: job.id, started: true)))
                    log.logEvent(route: "POST /v1/cron/\(job.id)/run", status: 202, detail: job.name)
                    return
                }
                if req.method == "POST", action == "cancel" {
                    guard let job = CronStore.find(idOrName: jobID) else {
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Schedule not found."))
                        return
                    }
                    let cancelledRun = CronRunner.cancel(jobId: job.id)
                    struct CancelResp: Encodable { let id: String; let cancelledRun: Bool }
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(CancelResp(id: job.id, cancelledRun: cancelledRun)))
                    log.logEvent(route: "POST /v1/cron/\(job.id)/cancel", status: 200, detail: cancelledRun ? "cancelled run" : "idle")
                    return
                }
                if req.method == "POST", action == "toggle" {
                    struct ToggleReq: Decodable { let enabled: Bool }
                    guard let job = CronStore.find(idOrName: jobID) else {
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Schedule not found."))
                        return
                    }
                    let wanted = (try? JSONDecoder().decode(ToggleReq.self, from: req.body))?.enabled ?? !job.enabled
                    do {
                        let updated = try CronStore.update(id: job.id) { j in
                            j.enabled = wanted
                            j.nextRunAt = wanted ? j.recomputedNextRunAt(after: Date()) : nil
                        }
                        sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(updated))
                        log.logEvent(route: "POST /v1/cron/\(job.id)/toggle", status: 200, detail: wanted ? "enabled" : "paused")
                    } catch {
                        sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "\(error)"))
                    }
                    return
                }
                if (req.method == "DELETE" && action.isEmpty) || (req.method == "POST" && action == "delete") {
                    guard let job = CronStore.find(idOrName: jobID) else {
                        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Schedule not found."))
                        return
                    }
                    _ = CronRunner.cancel(jobId: job.id)
                    do {
                        let removed = try CronStore.remove(idOrName: job.id)
                        sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(removed))
                        log.logEvent(route: "DELETE /v1/cron/\(job.id)", status: 200, detail: removed.name)
                    } catch {
                        sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "\(error)"))
                    }
                    return
                }
            }
        }

        if req.method == "GET", path == "/v1/workspace", uiEnabled {
            struct WorkspaceStateResp: Encodable {
                let active: Bool
                let displayName: String?
                let path: String?
                let writable: Bool
                let workspaceKind: String?
                let isObsidianVault: Bool
                let detectedCommands: [WorkspaceProfile.DetectedCommand]
                let canConfigure: Bool
                let canBrowseNative: Bool
                let nativePickerLabel: String
                let defaultPath: String
                let recentFolders: [WorkspaceConfig.RecentFolder]
                let hasAgentsFile: Bool
                let agentsPath: String?
                let agentsWords: Int?
                let agentsContent: String?
                let gitBranch: String?
                let gitDirtyCount: Int
                let gitAhead: Int
                let gitBehind: Int
                let topDirs: [WorkspaceSearch.DirectorySummary]
                let locksSummary: [String]
                let files: [WorkspaceScope.FileEntry]
            }
            let listed = workspace.flatMap { try? $0.listFilesDetailed() }
            let files = listed?.entries ?? []
            let agents = workspace.flatMap { WorkspaceAgents.load(in: $0) }
            let profile = workspace.map { WorkspaceProfile.inspect(workspace: $0, includeNotes: false) }
            let gitSummary = workspace.flatMap { WorkspaceGit.repoSummary(in: $0) }
            let lockSummaries = workspaceBox.planStore.locks.allUserLocks().prefix(20).map { item -> String in
                let preview = item.anchorText.isEmpty ? "" : " (\"\(item.anchorText)\")"
                return "\(item.relativePath) \(item.shortRangeLabel)\(preview)"
            }
            let resp = WorkspaceStateResp(
                active: workspace != nil,
                displayName: workspace?.displayName,
                path: workspace?.shortPath,
                writable: workspace?.writable ?? false,
                workspaceKind: profile?.kind.rawValue,
                isObsidianVault: profile?.isObsidianVault ?? false,
                detectedCommands: profile?.detectedCommands ?? [],
                canConfigure: allowWorkspaceSwitch,
                canBrowseNative: allowNativeFolderPicker && NativeFilePicker.isSupported,
                nativePickerLabel: NativeFilePicker.platformPickerLabel,
                defaultPath: WorkspaceConfig.defaultDisplayPath,
                recentFolders: allowWorkspaceSwitch ? WorkspaceConfig.recentFolders(current: workspace) : [],
                hasAgentsFile: agents != nil,
                agentsPath: agents?.relativePath,
                agentsWords: agents?.wordCount,
                agentsContent: agents?.content,
                gitBranch: gitSummary?.branch,
                gitDirtyCount: gitSummary?.dirtyCount ?? 0,
                gitAhead: gitSummary?.ahead ?? 0,
                gitBehind: gitSummary?.behind ?? 0,
                topDirs: listed?.topDirs ?? [],
                locksSummary: Array(lockSummaries),
                files: Array(files.prefix(WorkspaceScope.maxListEntries))
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            return
        }

        if req.method == "POST", path == "/v1/workspace", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "The working folder can only be changed on the machine running `da serve`. Pass --dir when you start it.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace", status: 403, detail: "blocked off this machine")
                return
            }
            struct UpdateReq: Decodable {
                let action: String
                let path: String?
                let writable: Bool?
            }
            guard let upd = try? JSONDecoder().decode(UpdateReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid JSON body.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            if upd.action == "clear" {
                WorkspaceConfig.clear()
                workspaceBox.set(nil)
                let body = Data(#"{"active":false,"writable":false,"hasAgentsFile":false,"files":[]}"#.utf8)
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace", status: 200, detail: "folder disconnected")
                return
            }
            let targetPath = (upd.path?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                ?? WorkspaceConfig.defaultFolderURL.path
            let writable = upd.writable ?? true
            do {
                let scope = try WorkspaceConfig.save(path: targetPath, writable: writable, createIfMissing: true)
                workspaceBox.set(scope)
                let agents = WorkspaceAgents.load(in: scope)
                let profile = WorkspaceProfile.inspect(workspace: scope, includeNotes: false)
                struct Resp: Encodable {
                    let active: Bool
                    let displayName: String
                    let path: String
                    let writable: Bool
                    let workspaceKind: String
                    let isObsidianVault: Bool
                    let detectedCommands: [WorkspaceProfile.DetectedCommand]
                    let hasAgentsFile: Bool
                    let agentsPath: String?
                    let agentsWords: Int?
                    let agentsContent: String?
                    let files: [WorkspaceScope.FileEntry]
                }
                let files = (try? scope.listFiles()) ?? []
                let body = OpenAIFormat.encodeJSON(Resp(
                    active: true,
                    displayName: scope.displayName,
                    path: scope.shortPath,
                    writable: scope.writable,
                    workspaceKind: profile.kind.rawValue,
                    isObsidianVault: profile.isObsidianVault,
                    detectedCommands: profile.detectedCommands,
                    hasAgentsFile: agents != nil,
                    agentsPath: agents?.relativePath,
                    agentsWords: agents?.wordCount,
                    agentsContent: agents?.content,
                    files: Array(files.prefix(WorkspaceScope.maxListEntries))
                ))
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace", status: 200, detail: "\(scope.shortPath) (\(scope.modeLabel))")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/permissions", uiEnabled {
            let body = encodePermissionsState(workspace: workspace, canConfigure: allowWorkspaceSwitch)
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
            return
        }

        if req.method == "POST", path == "/v1/permissions", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Permission settings can only be changed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/permissions", status: 403, detail: "blocked off this machine")
                return
            }
            struct UpdatePermsReq: Decodable {
                let autoEdit: Bool?
                let alwaysAllowWeb: Bool?
                let addRule: String?
                let removeRule: String?
                let clearRules: Bool?
                let addProtected: String?
                let removeProtected: String?
                let clearProtected: Bool?
            }
            guard let upd = try? JSONDecoder().decode(UpdatePermsReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid JSON body.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                if let alwaysWeb = upd.alwaysAllowWeb {
                    var globalPerms = PermissionStore.loadGlobal()
                    globalPerms.alwaysAllowWeb = alwaysWeb
                    try PermissionStore.saveGlobal(globalPerms)
                    if !alwaysWeb, let ws = workspace {
                        var proj = PermissionStore.loadProject(in: ws)
                        if proj.allowWeb {
                            proj.allowWeb = false
                            try PermissionStore.saveProject(proj, in: ws)
                        }
                    }
                }
                if let autoEdit = upd.autoEdit {
                    guard let ws = workspace else {
                        throw RunError("Connect a working folder before turning on auto-edit.")
                    }
                    if autoEdit && !ws.writable {
                        throw RunError("Working folder '\(ws.displayName)' is read-only. Reconnect it writable to use auto-edit.")
                    }
                    var proj = PermissionStore.loadProject(in: ws)
                    proj.autoEdit = autoEdit
                    try PermissionStore.saveProject(proj, in: ws)
                }
                if upd.clearRules == true {
                    if let ws = workspace {
                        var proj = PermissionStore.loadProject(in: ws)
                        proj.rules = []
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                if let rawAdd = upd.addRule?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAdd.isEmpty {
                    guard let ws = workspace else {
                        throw RunError("Connect a working folder to save project allowlist rules.")
                    }
                    let rule = try PermissionStore.parseRule(rawAdd)
                    var proj = PermissionStore.loadProject(in: ws)
                    if !proj.rules.contains(rule) {
                        proj.rules.append(rule)
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                if let rawRm = upd.removeRule?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRm.isEmpty {
                    if let ws = workspace {
                        var proj = PermissionStore.loadProject(in: ws)
                        let parsed = try? PermissionStore.parseRule(rawRm)
                        proj.rules.removeAll { r in
                            r == parsed
                                || r.displayString.lowercased() == rawRm.lowercased()
                                || r.pattern.lowercased() == rawRm.lowercased()
                        }
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                if upd.clearProtected == true {
                    if let ws = workspace {
                        var proj = PermissionStore.loadProject(in: ws)
                        proj.protectedPaths = []
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                if let rawAddP = upd.addProtected?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAddP.isEmpty {
                    guard let ws = workspace else {
                        throw RunError("Connect a working folder to protect files or folders.")
                    }
                    let norm = try ProtectedPaths.normalizePattern(rawAddP)
                    var proj = PermissionStore.loadProject(in: ws)
                    if !proj.protectedPaths.contains(norm) {
                        proj.protectedPaths.append(norm)
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                if let rawRmP = upd.removeProtected?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRmP.isEmpty {
                    if let ws = workspace {
                        var proj = PermissionStore.loadProject(in: ws)
                        proj.protectedPaths.removeAll { $0.lowercased() == rawRmP.lowercased() }
                        try PermissionStore.saveProject(proj, in: ws)
                    }
                }
                let body = encodePermissionsState(workspace: workspace, canConfigure: allowWorkspaceSwitch)
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/permissions", status: 200, detail: "updated permissions")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/web/fetch", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Web fetch is only allowed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct WebFetchReq: Decodable {
                let url: String
                let allowedHosts: [String]?
            }
            guard let fetchReq = try? JSONDecoder().decode(WebFetchReq.self, from: req.body),
                  !fetchReq.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let body = OpenAIFormat.encodeError(message: "Missing required 'url' argument.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            let start = Date().timeIntervalSinceReferenceDate
            let url: URL
            do {
                url = try WebFetchTool.checkURL(fetchReq.url)
            } catch let error as WebFetchTool.FetchError {
                let body = OpenAIFormat.encodeError(message: error.message)
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }

            var approved = Set((fetchReq.allowedHosts ?? []).map { $0.lowercased() })
            if let initialHost = url.host?.lowercased() {
                approved.insert(initialHost)
            }
            let approvedHosts = approved
            let globalPerms = PermissionStore.loadGlobal()
            let projectPerms = workspace.map { PermissionStore.loadProject(in: $0) } ?? PermissionStore.ProjectSettings()
            let allowAllPublicWeb = globalPerms.alwaysAllowWeb || projectPerms.allowWeb
            let projectWebRules = projectPerms.rules.filter { $0.kind == .network }

            final class FetchBox: @unchecked Sendable {
                var page: WebFetchTool.Page?
                var redirectURL: URL?
                var errorMessage: String?
            }
            let box = FetchBox()
            let sem = DispatchSemaphore(value: 0)
            Task {
                do {
                    box.page = try await WebFetchTool.fetch(url, authorizeRedirect: { next in
                        let nextHost = next.host?.lowercased() ?? ""
                        if allowAllPublicWeb
                            || approvedHosts.contains(nextHost)
                            || projectWebRules.contains(where: { PermissionStore.matches(kind: .network, pattern: $0.pattern, scope: nextHost) })
                        {
                            return .allowed
                        }
                        box.redirectURL = next
                        let act = ToolAction(
                            kind: .network,
                            tool: WebFetchTool.name,
                            summary: "Follow redirect to \(next.absoluteString)",
                            scope: nextHost
                        )
                        return .declined(act)
                    })
                } catch is WebFetchTool.RedirectDeclinedError {
                    // Handled via box.redirectURL below.
                } catch let error as WebFetchTool.FetchError {
                    box.errorMessage = error.message
                } catch {
                    box.errorMessage = "\(error)"
                }
                sem.signal()
            }
            sem.wait()

            let elapsedMs = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
            if let redirectURL = box.redirectURL {
                struct RedirectResp: Encodable {
                    let ok: Bool
                    let redirectNeedsApproval: Bool
                    let redirectUrl: String
                    let host: String
                }
                let resp = RedirectResp(
                    ok: false,
                    redirectNeedsApproval: true,
                    redirectUrl: redirectURL.absoluteString,
                    host: redirectURL.host?.lowercased() ?? redirectURL.absoluteString
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/web/fetch", status: 200, detail: "redirect needs approval: \(resp.host)", elapsedMs: elapsedMs)
                return
            }
            if let errMsg = box.errorMessage {
                let body = OpenAIFormat.encodeError(message: errMsg)
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/web/fetch", status: 400, detail: errMsg, elapsedMs: elapsedMs)
                return
            }
            guard let page = box.page else {
                let body = OpenAIFormat.encodeError(message: "Could not read web page.")
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "application/json", body: body)
                return
            }
            let host = page.url.host ?? page.url.absoluteString
            guard (200..<300).contains(page.status) else {
                let msg = "\(host) answered \(page.status)."
                let body = OpenAIFormat.encodeError(message: msg)
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/web/fetch", status: 400, detail: msg, elapsedMs: elapsedMs)
                return
            }
            struct FetchResp: Encodable {
                let ok: Bool
                let url: String
                let status: Int
                let contentType: String
                let title: String?
                let truncated: Bool
                let content: String
            }
            let resp = FetchResp(
                ok: true,
                url: page.url.absoluteString,
                status: page.status,
                contentType: page.contentType,
                title: page.title,
                truncated: page.truncated,
                content: page.content
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            log.logEvent(route: "POST /v1/web/fetch", status: 200, detail: "\(host) (\(page.content.count) chars)", elapsedMs: elapsedMs)
            return
        }

        if req.method == "POST", path == "/v1/web/search", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Web search is only allowed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct WebSearchReq: Decodable {
                let query: String
                let max_results: Double?
                let topic: String?
                let time_range: String?
            }
            guard let searchReq = try? JSONDecoder().decode(WebSearchReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid JSON body.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }
            let start = Date().timeIntervalSinceReferenceDate
            let maxResInt = searchReq.max_results.flatMap { $0.isFinite ? Int($0) : nil }
            let args: WebSearchTool.SearchArgs
            do {
                args = try WebSearchTool.validateArgs(
                    query: searchReq.query,
                    maxResults: maxResInt,
                    topic: searchReq.topic,
                    timeRange: searchReq.time_range
                )
            } catch let error as WebSearchTool.SearchError {
                let body = OpenAIFormat.encodeError(message: error.message)
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }

            final class SearchBox: @unchecked Sendable {
                var output: WebSearchTool.SearchOutput?
                var searchError: WebSearchTool.SearchError?
                var otherError: String?
            }
            let box = SearchBox()
            let sem = DispatchSemaphore(value: 0)
            Task {
                do {
                    box.output = try await WebSearchTool.search(args)
                } catch let error as WebSearchTool.SearchError {
                    box.searchError = error
                } catch {
                    box.otherError = "\(error)"
                }
                sem.signal()
            }
            sem.wait()

            let elapsedMs = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
            if let err = box.searchError {
                struct SearchErrResp: Encodable {
                    let ok: Bool
                    let error: String
                    let rateLimited: Bool
                    let authFailed: Bool
                }
                let httpStatus = err.rateLimited ? "429 Too Many Requests" : (err.authFailed ? "401 Unauthorized" : "400 Bad Request")
                let statusCode = err.rateLimited ? 429 : (err.authFailed ? 401 : 400)
                let body = OpenAIFormat.encodeJSON(SearchErrResp(
                    ok: false,
                    error: err.message,
                    rateLimited: err.rateLimited,
                    authFailed: err.authFailed
                ))
                sendResponse(fd: fd, status: httpStatus, contentType: "application/json", body: body, allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/web/search", status: statusCode, detail: TerminalApprovalPrompt.sanitize(err.message, allowNewlines: false), elapsedMs: elapsedMs)
                return
            }
            if let errMsg = box.otherError {
                let body = OpenAIFormat.encodeError(message: errMsg)
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "application/json", body: body, allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/web/search", status: 502, detail: TerminalApprovalPrompt.sanitize(errMsg, allowNewlines: false), elapsedMs: elapsedMs)
                return
            }
            guard let output = box.output else {
                let body = OpenAIFormat.encodeError(message: "Could not complete web search.")
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }
            struct SearchResp: Encodable {
                let ok: Bool
                let query: String
                let provider: String
                let authMode: String
                let answer: String?
                let results: [WebSearchTool.ResultItem]
                let truncated: Bool
            }
            let resp = SearchResp(
                ok: true,
                query: output.query,
                provider: output.provider,
                authMode: output.authMode,
                answer: output.answer,
                results: output.results,
                truncated: output.truncated
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp), allowCrossOrigin: false)
            log.logEvent(route: "POST /v1/web/search", status: 200, detail: "\(output.results.count) results (\(output.authMode))", elapsedMs: elapsedMs)
            return
        }

        if req.method == "GET", path == "/v1/web/search/status", uiEnabled {
            struct WebSearchStatusResp: Encodable {
                let provider: String
                let mode: String
                let configured: Bool
                let maskedKey: String?
                let hasRefreshToken: Bool
                let canConfigure: Bool
                let dashboardUrl: String
            }
            let st = TavilyAuth.status()
            let resp = WebSearchStatusResp(
                provider: st.provider,
                mode: st.mode.rawValue,
                configured: st.configured,
                maskedKey: st.maskedKey,
                hasRefreshToken: st.hasRefreshToken,
                canConfigure: allowWorkspaceSwitch,
                dashboardUrl: TavilyAuth.dashboardURL
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp), allowCrossOrigin: false)
            return
        }

        if req.method == "POST", path == "/v1/web/search/key", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Web search credentials can only be changed on the host machine or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body, allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/web/search/key", status: 403, detail: "blocked off this machine")
                return
            }
            struct KeyReq: Decodable {
                let action: String?
                let key: String?
            }
            guard let keyReq = try? JSONDecoder().decode(KeyReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid JSON body.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }
            do {
                let act = (keyReq.action ?? "save").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if act == "clear" || act == "logout" || act == "remove" {
                    _ = try TavilyAuth.remove()
                    log.logEvent(route: "POST /v1/web/search/key", status: 200, detail: "cleared Tavily credentials")
                } else {
                    let rawKey = (keyReq.key ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    try TavilyAuth.saveAPIKey(rawKey)
                    log.logEvent(route: "POST /v1/web/search/key", status: 200, detail: "saved Tavily API key")
                }
                struct WebSearchStatusResp: Encodable {
                    let ok: Bool
                    let provider: String
                    let mode: String
                    let configured: Bool
                    let maskedKey: String?
                    let hasRefreshToken: Bool
                    let canConfigure: Bool
                    let dashboardUrl: String
                }
                let st = TavilyAuth.status()
                let resp = WebSearchStatusResp(
                    ok: true,
                    provider: st.provider,
                    mode: st.mode.rawValue,
                    configured: st.configured,
                    maskedKey: st.maskedKey,
                    hasRefreshToken: st.hasRefreshToken,
                    canConfigure: allowWorkspaceSwitch,
                    dashboardUrl: TavilyAuth.dashboardURL
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp), allowCrossOrigin: false)
            } catch {
                let body = OpenAIFormat.encodeError(message: error.localizedDescription)
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body, allowCrossOrigin: false)
            }
            return
        }

        if req.method == "POST", path == "/v1/web/search/oauth/start", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Tavily sign-in can only be started on the host machine or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body, allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/web/search/oauth/start", status: 403, detail: "blocked off this machine")
                return
            }
            let forwardedProto = req.headers["x-forwarded-proto"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let scheme = (trustLoopbackProxy && (forwardedProto == "https" || isTailscaleOwner)) ? "https" : "http"
            let rawHostHeader = req.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "127.0.0.1:\(boundPort)"
            guard let parsedAuth = ServeRequestGuard.parseAuthority(rawHostHeader),
                  (ServeRequestGuard.isLoopbackBind(parsedAuth.name)
                   || localIPs.contains(parsedAuth.name)
                   || allowedHosts.contains(parsedAuth.name)) else {
                let body = OpenAIFormat.encodeError(
                    message: "Host header must refer to this server to start Tavily sign-in.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }
            let formattedHost = parsedAuth.name.contains(":") ? "[\(parsedAuth.name)]" : parsedAuth.name
            let canonicalAuthority = parsedAuth.port.map { "\(formattedHost):\($0)" } ?? formattedHost
            let redirectURI = "\(scheme)://\(canonicalAuthority)/v1/web/search/oauth/callback"

            final class OAuthStartBox: @unchecked Sendable {
                var flow: TavilyOAuth.PendingFlow?
                var errorMessage: String?
            }
            let box = OAuthStartBox()
            let sem = DispatchSemaphore(value: 0)
            Task {
                do {
                    box.flow = try await TavilyOAuth.startFlow(redirectURI: redirectURI)
                } catch {
                    box.errorMessage = error.localizedDescription
                }
                sem.signal()
            }
            sem.wait()

            if let err = box.errorMessage {
                let body = OpenAIFormat.encodeError(message: err)
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "application/json", body: body, allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/web/search/oauth/start", status: 502, detail: TerminalApprovalPrompt.sanitize(err, allowNewlines: false))
                return
            }
            guard let flow = box.flow else {
                let body = OpenAIFormat.encodeError(message: "Could not start Tavily sign-in.")
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "application/json", body: body, allowCrossOrigin: false)
                return
            }
            tavilyOAuthPending.save(flow)
            struct StartResp: Encodable {
                let ok: Bool
                let authUrl: String
            }
            sendResponse(
                fd: fd,
                status: "200 OK",
                contentType: "application/json",
                body: OpenAIFormat.encodeJSON(StartResp(ok: true, authUrl: flow.authURL.absoluteString)),
                allowCrossOrigin: false
            )
            log.logEvent(route: "POST /v1/web/search/oauth/start", status: 200, detail: "started Tavily OAuth")
            return
        }

        if req.method == "GET", path == "/v1/web/search/oauth/callback", uiEnabled {
            guard allowWorkspaceSwitch else {
                let html = TavilyOAuth.callbackErrorHTML("Tavily sign-in can only be finished on the host machine or your own Tailscale account.")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
                return
            }
            let queryItems: [String: String] = {
                guard let comps = URLComponents(string: "http://127.0.0.1\(req.path)") else { return [:] }
                var dict: [String: String] = [:]
                for item in comps.queryItems ?? [] {
                    if let v = item.value { dict[item.name] = v }
                }
                return dict
            }()
            guard let state = queryItems["state"], !state.isEmpty,
                  let flow = tavilyOAuthPending.consume(state: state) else {
                let html = TavilyOAuth.callbackErrorHTML("This sign-in link expired or was already used. Return to Web Chat and try again.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
                return
            }
            if let err = queryItems["error"] {
                let desc = queryItems["error_description"] ?? err
                let html = TavilyOAuth.callbackErrorHTML(desc)
                sendResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
                log.logEvent(route: "GET /v1/web/search/oauth/callback", status: 400, detail: TerminalApprovalPrompt.sanitize(desc, allowNewlines: false))
                return
            }
            guard let code = queryItems["code"], !code.isEmpty else {
                let html = TavilyOAuth.callbackErrorHTML("Tavily did not return an authorization code.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
                return
            }

            final class OAuthFinishBox: @unchecked Sendable {
                var errorMessage: String?
            }
            let box = OAuthFinishBox()
            let sem = DispatchSemaphore(value: 0)
            Task {
                do {
                    let creds = try await TavilyOAuth.exchangeCode(code: code, flow: flow)
                    try TavilyAuth.saveOAuth(
                        accessToken: creds.accessToken ?? "",
                        refreshToken: creds.refreshToken,
                        expiresIn: creds.expiresAt.map { max(0, $0 - Date().timeIntervalSince1970) },
                        clientId: flow.clientId
                    )
                } catch {
                    box.errorMessage = error.localizedDescription
                }
                sem.signal()
            }
            sem.wait()

            if let err = box.errorMessage {
                let html = TavilyOAuth.callbackErrorHTML(err)
                sendResponse(fd: fd, status: "502 Bad Gateway", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
                log.logEvent(route: "GET /v1/web/search/oauth/callback", status: 502, detail: TerminalApprovalPrompt.sanitize(err, allowNewlines: false))
                return
            }
            let html = TavilyOAuth.callbackSuccessHTML(autoClose: true)
            sendResponse(fd: fd, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(html.utf8), cacheControl: "no-store", allowCrossOrigin: false)
            log.logEvent(route: "GET /v1/web/search/oauth/callback", status: 200, detail: "connected Tavily OAuth")
            return
        }

        if req.method == "POST", path == "/v1/workspace/browse", uiEnabled {
            guard allowNativeFolderPicker else {
                let body = OpenAIFormat.encodeError(
                    message: "The native folder picker is only available on the machine running `da serve`.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct BrowseResp: Encodable {
                let cancelled: Bool
                let path: String?
            }
            do {
                let defaultDir = workspace?.rootURL.path ?? userHomeDirectory()
                if let picked = try NativeFilePicker.pickFolder(defaultDirectory: defaultDir) {
                    let display = NativeFilePicker.formatDisplayPath(picked)
                    let body = OpenAIFormat.encodeJSON(BrowseResp(cancelled: false, path: display))
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                    log.logEvent(route: "POST /v1/workspace/browse", status: 200, detail: display)
                } else {
                    let body = OpenAIFormat.encodeJSON(BrowseResp(cancelled: true, path: nil))
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body)
                }
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "501 Not Implemented", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/workspace/directories", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Folder browsing is only available on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let dirParam = Self.queryParam("path", in: req.path)
            do {
                let listing = try NativeFilePicker.listDirectories(at: dirParam, currentWorkspace: workspace)
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(listing))
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/attach", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Attaching working folder files is only available on this machine or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct AttachReq: Decodable { let path: String }
            guard let aReq = try? JSONDecoder().decode(AttachReq.self, from: req.body),
                  !aReq.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let body = OpenAIFormat.encodeError(message: "Missing 'path' in JSON body.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            struct AttachResp: Encodable {
                let name: String
                let workspacePath: String
                let path: String
                let url: String?
                let mime: String
                let kind: String
                let bytes: Int
                let textContent: String?
                let truncated: Bool
            }
            do {
                let url = try ws.resolve(aReq.path)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    let body = OpenAIFormat.encodeError(message: "File not found: \(aReq.path)")
                    sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                    return
                }
                let rel = ws.relativePath(for: url)
                let ext = url.pathExtension.lowercased()
                let kind = WorkspaceScope.classifyKind(ext: ext)
                if kind == "image" {
                    let data = try WorkspaceScope.readBounded(from: url, maxBytes: ServeUI.maxUploadBytes, limitLabel: "50MB")
                    let uploaded = try ServeUI.saveUpload(data: data, contentType: "application/octet-stream", originalName: url.lastPathComponent)
                    let resp = AttachResp(
                        name: rel,
                        workspacePath: rel,
                        path: uploaded.path,
                        url: uploaded.url,
                        mime: uploaded.mime,
                        kind: "image",
                        bytes: uploaded.bytes,
                        textContent: nil,
                        truncated: false
                    )
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                    return
                }
                if kind == "audio" || kind == "video" {
                    let size = (try? (FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.intValue) ?? 0
                    let resp = AttachResp(
                        name: rel,
                        workspacePath: rel,
                        path: url.path,
                        url: nil,
                        mime: kind == "audio" ? "audio/\(ext)" : "video/\(ext)",
                        kind: kind,
                        bytes: size,
                        textContent: nil,
                        truncated: false
                    )
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                    return
                }
                let data = try WorkspaceScope.readBounded(from: url, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB")
                let truncated = data.count > LLMFileAttachments.maxBytesPerFile
                let slice = truncated ? WorkspaceScope.trimIncompleteUTF8Tail(data.prefix(LLMFileAttachments.maxBytesPerFile)) : data
                let isText = !slice.prefix(4096).contains(0) && (String(data: slice, encoding: .utf8) != nil)
                let textContent = isText ? String(data: slice, encoding: .utf8) : nil
                let resp = AttachResp(
                    name: rel,
                    workspacePath: rel,
                    path: url.path,
                    url: nil,
                    mime: isText ? "text/plain; charset=utf-8" : "application/octet-stream",
                    kind: isText ? "text" : "file",
                    bytes: data.count,
                    textContent: textContent,
                    truncated: truncated
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/agents/init", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(message: "Workspace instructions can only be created on the host machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct InitReq: Decodable { let template: String? }
            let initReq = try? JSONDecoder().decode(InitReq.self, from: req.body)
            let template = WorkspaceAgents.Template(rawValue: (initReq?.template ?? "writing").lowercased()) ?? .writing
            do {
                let created = try WorkspaceAgents.createStarter(in: ws, template: template)
                let url = try ws.resolve(created.relativePath)
                let data = Data(created.content.utf8)
                let preview = WorkspaceDiff.previewCreate(content: created.content)
                _ = workspaceBox.planStore.history.recordDirect(
                    url: url,
                    relativePath: created.relativePath,
                    toolName: "agents_init",
                    summary: "created \(created.relativePath) (\(template.title))",
                    existedBefore: false,
                    beforeBytes: nil,
                    afterBytes: data,
                    addedLines: preview.added,
                    removedLines: 0
                )
                let outline = WorkspaceOutline.extract(from: created.content, pathExtension: "md")
                let stats = WorkspaceOutline.documentStats(for: created.content)
                let locks = workspaceBox.planStore.locks.locks(for: created.relativePath, content: created.content)
                let history = workspaceBox.planStore.history.summaries(for: created.relativePath, limit: 30)
                struct InitResp: Encodable {
                    let ok: Bool
                    let path: String
                    let content: String
                    let totalLines: Int
                    let wordCount: Int
                    let readingMinutes: Int
                    let isMarkdown: Bool
                    let outline: [WorkspaceOutline.Entry]
                    let locks: [WorkspaceLock]
                    let history: [WorkspaceEditHistory.SnapshotSummary]
                }
                let resp = InitResp(
                    ok: true,
                    path: created.relativePath,
                    content: created.content,
                    totalLines: stats.lines,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    isMarkdown: true,
                    outline: outline,
                    locks: locks,
                    history: history
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/agents/init", status: 200, detail: "created AGENTS.md (\(template.rawValue))")
            } catch {
                let msg = "\(error)"
                let status = msg.contains("already exists") ? "409 Conflict" : "400 Bad Request"
                let body = OpenAIFormat.encodeError(message: msg)
                sendResponse(fd: fd, status: status, contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/save", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(message: "Direct file saves are only allowed on the host machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard workspace != nil else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct SaveReq: Decodable {
                let path: String
                let content: String
            }
            guard let saveReq = try? JSONDecoder().decode(SaveReq.self, from: req.body),
                  !saveReq.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                let body = OpenAIFormat.encodeError(message: "Missing required 'path' and 'content' fields.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                let (rel, content, editId, outline, stats, locks, history, isMarkdown, isAgents) = try workspaceBox.mutationLock.withLock {
                    guard let activeWS = workspaceBox.current, activeWS.writable else {
                        throw RunError("Working folder is read-only or disconnected.")
                    }
                    let url = try activeWS.resolveForWrite(saveReq.path)
                    let rel = activeWS.relativePath(for: url)
                    let newBytes = Data(saveReq.content.utf8)
                    guard newBytes.count <= WorkspaceScope.maxWriteBytes else {
                        throw RunError("File exceeds the 2MB save limit.")
                    }
                    let fm = FileManager.default
                    var isDir: ObjCBool = false
                    let existed = fm.fileExists(atPath: url.path, isDirectory: &isDir)
                    if existed && isDir.boolValue {
                        throw RunError("'\(rel)' is a directory and cannot be overwritten.")
                    }
                    let beforeBytes: Data? = existed
                        ? try WorkspaceScope.readBounded(from: url, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB save")
                        : nil
                    let beforeText = beforeBytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try WorkspaceScope.writeAtomically(newBytes, to: url)

                    var editId: String? = nil
                    if beforeBytes != newBytes {
                        let preview = existed
                            ? WorkspaceDiff.previewEdit(before: beforeText, after: saveReq.content)
                            : WorkspaceDiff.previewCreate(content: saveReq.content)
                        let rec = workspaceBox.planStore.history.recordDirect(
                            url: url,
                            relativePath: rel,
                            toolName: "manual_edit",
                            summary: "edited \(rel) (\(preview.statsLabel))",
                            existedBefore: existed,
                            beforeBytes: beforeBytes,
                            afterBytes: newBytes,
                            addedLines: preview.added,
                            removedLines: preview.removed
                        )
                        editId = rec.id
                        if existed {
                            workspaceBox.planStore.locks.adjustLocksAfterEdit(
                                relativePath: rel,
                                beforeText: beforeText,
                                afterText: saveReq.content
                            )
                        }
                    }
                    let ext = url.pathExtension.lowercased()
                    let isMarkdown = ext == "md" || ext == "markdown" || ext == "txt"
                    let outline = WorkspaceOutline.extract(from: saveReq.content, pathExtension: ext)
                    let stats = WorkspaceOutline.documentStats(for: saveReq.content)
                    let locks = workspaceBox.planStore.locks.locks(for: rel, content: saveReq.content)
                    let history = workspaceBox.planStore.history.summaries(for: rel, limit: 30)
                    let isAgents = WorkspaceAgents.candidateNames.contains(rel)
                    return (rel, saveReq.content, editId, outline, stats, locks, history, isMarkdown, isAgents)
                }
                struct SaveResp: Encodable {
                    let ok: Bool
                    let editId: String?
                    let path: String
                    let content: String
                    let totalLines: Int
                    let wordCount: Int
                    let readingMinutes: Int
                    let isMarkdown: Bool
                    let isAgentsFile: Bool
                    let outline: [WorkspaceOutline.Entry]
                    let locks: [WorkspaceLock]
                    let history: [WorkspaceEditHistory.SnapshotSummary]
                }
                let resp = SaveResp(
                    ok: true,
                    editId: editId,
                    path: rel,
                    content: content,
                    totalLines: stats.lines,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    isMarkdown: isMarkdown,
                    isAgentsFile: isAgents,
                    outline: outline,
                    locks: locks,
                    history: history
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/save", status: 200, detail: "saved \(rel)")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/workspace/file", uiEnabled {
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(
                    message: "No working folder connected.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard let filePath = Self.queryParam("path", in: req.path), !filePath.isEmpty else {
                let body = OpenAIFormat.encodeError(message: "Missing or invalid 'path' query parameter.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                let url = try ws.resolve(filePath)
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                    let body = OpenAIFormat.encodeError(message: "File not found: \(filePath)")
                    sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                    return
                }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let data = (try handle.read(upToCount: WorkspaceScope.maxWriteBytes + 1)) ?? Data()
                guard data.count <= WorkspaceScope.maxWriteBytes else {
                    let body = OpenAIFormat.encodeError(message: "File exceeds the 2MB preview limit.")
                    sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: body)
                    return
                }
                guard let content = String(data: data, encoding: .utf8) else {
                    let body = OpenAIFormat.encodeError(message: "'\(filePath)' is binary and cannot be previewed as text.")
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                    return
                }
                let ext = url.pathExtension.lowercased()
                let isMarkdown = ext == "md" || ext == "markdown" || ext == "txt"
                let outline = WorkspaceOutline.extract(from: content, pathExtension: ext)
                let stats = WorkspaceOutline.documentStats(for: content)
                let rel = ws.relativePath(for: url)
                let fileLocks = workspaceBox.planStore.locks.locks(for: rel, content: content)
                let history = workspaceBox.planStore.history.summaries(for: rel, limit: 30)
                struct FileViewResp: Encodable {
                    let path: String
                    let bytes: Int
                    let totalLines: Int
                    let wordCount: Int
                    let readingMinutes: Int
                    let isMarkdown: Bool
                    let outline: [WorkspaceOutline.Entry]
                    let locks: [WorkspaceLock]
                    let history: [WorkspaceEditHistory.SnapshotSummary]
                    let content: String
                }
                let resp = FileViewResp(
                    path: rel,
                    bytes: data.count,
                    totalLines: stats.lines,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    isMarkdown: isMarkdown,
                    outline: outline,
                    locks: fileLocks,
                    history: history,
                    content: content
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/workspace/locks", uiEnabled {
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let filePath = Self.queryParam("path", in: req.path) ?? ""
            let list: [WorkspaceLock]
            if !filePath.isEmpty {
                let resolved = try? ws.resolve(filePath)
                let rel = resolved.map { ws.relativePath(for: $0) } ?? filePath
                let text = resolved
                    .flatMap { try? WorkspaceScope.readBounded(from: $0, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB") }
                    .flatMap { String(data: $0, encoding: .utf8) }
                list = workspaceBox.planStore.locks.locks(for: rel, content: text)
            } else {
                list = workspaceBox.planStore.locks.allUserLocks()
            }
            struct LocksResp: Encodable { let locks: [WorkspaceLock] }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(LocksResp(locks: list)))
            return
        }

        if req.method == "POST", path == "/v1/workspace/locks", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "File locks can only be added on the host machine or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard let ws = workspace, ws.writable else {
                let body = OpenAIFormat.encodeError(message: "Working folder is read-only or not connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct AddLockReq: Decodable {
                let path: String
                let startLine: Int
                let endLine: Int?
                let label: String?
            }
            guard let addReq = try? JSONDecoder().decode(AddLockReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid lock request JSON.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                let url = try ws.resolve(addReq.path)
                let rel = ws.relativePath(for: url)
                let raw = try WorkspaceScope.readBounded(from: url, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB lock")
                guard let content = String(data: raw, encoding: .utf8) else {
                    throw RunError("'\(rel)' is binary and cannot be locked by line.")
                }
                let added = workspaceBox.planStore.locks.addLock(
                    relativePath: rel,
                    startLine: addReq.startLine,
                    endLine: addReq.endLine ?? addReq.startLine,
                    label: addReq.label,
                    fileContent: content
                )
                let all = workspaceBox.planStore.locks.locks(for: rel, content: content)
                struct AddLockResp: Encodable {
                    let ok: Bool
                    let lock: WorkspaceLock
                    let locks: [WorkspaceLock]
                }
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(AddLockResp(ok: true, lock: added, locks: all)))
                log.logEvent(route: "POST /v1/workspace/locks", status: 200, detail: "locked \(rel) \(added.shortRangeLabel)")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/unlock", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(message: "File locks can only be removed on the host machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard let ws = workspace, ws.writable else {
                let body = OpenAIFormat.encodeError(message: "Working folder is read-only or not connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct UnlockReq: Decodable {
                let path: String
                let id: String?
                let startLine: Int?
                let endLine: Int?
                let all: Bool?
            }
            guard let uReq = try? JSONDecoder().decode(UnlockReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid unlock request JSON.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                let url = try ws.resolve(uReq.path)
                let rel = ws.relativePath(for: url)
                let removed: Int
                if let id = uReq.id, !id.isEmpty {
                    removed = workspaceBox.planStore.locks.removeLock(id: id, relativePath: rel) ? 1 : 0
                } else if uReq.all == true {
                    removed = workspaceBox.planStore.locks.unlock(relativePath: rel)
                } else if let s = uReq.startLine {
                    removed = workspaceBox.planStore.locks.unlock(relativePath: rel, startLine: s, endLine: uReq.endLine ?? s)
                } else {
                    removed = workspaceBox.planStore.locks.unlock(relativePath: rel)
                }
                let text = (try? WorkspaceScope.readBounded(from: url, maxBytes: WorkspaceScope.maxWriteBytes, limitLabel: "2MB"))
                    .flatMap { String(data: $0, encoding: .utf8) }
                let remaining = workspaceBox.planStore.locks.locks(for: rel, content: text)
                struct UnlockResp: Encodable {
                    let ok: Bool
                    let removed: Int
                    let locks: [WorkspaceLock]
                }
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(UnlockResp(ok: true, removed: removed, locks: remaining)))
                log.logEvent(route: "POST /v1/workspace/unlock", status: 200, detail: "unlocked \(removed) in \(rel)")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/workspace/history", uiEnabled {
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let rawFilePath = Self.queryParam("path", in: req.path) ?? ""
            let normalizedFilter: String? = rawFilePath.isEmpty
                ? nil
                : ((try? ws.resolve(rawFilePath)).map { ws.relativePath(for: $0) } ?? rawFilePath)
            let snapshots = workspaceBox.planStore.history.summaries(for: normalizedFilter, limit: 50)
            struct HistoryResp: Encodable {
                let backupDir: String?
                let snapshots: [WorkspaceEditHistory.SnapshotSummary]
            }
            sendResponse(
                fd: fd,
                status: "200 OK",
                contentType: "application/json",
                body: OpenAIFormat.encodeJSON(HistoryResp(
                    backupDir: requestIsRemote ? nil : workspaceBox.planStore.history.backupDirectoryPath,
                    snapshots: snapshots
                ))
            )
            return
        }

        if req.method == "POST", path == "/v1/workspace/restore", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(message: "Restoring file snapshots is only allowed on the host machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard workspace != nil else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct RestoreReq: Decodable {
                let editId: String
                let state: String?
            }
            guard let rReq = try? JSONDecoder().decode(RestoreReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid restore request JSON.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            do {
                let (restored, content, outline, stats, locks, history) = try workspaceBox.mutationLock.withLock {
                    guard let activeWS = workspaceBox.current, activeWS.writable else {
                        throw RunError("Working folder is read-only or disconnected.")
                    }
                    let r = try workspaceBox.planStore.history.restore(
                        id: rReq.editId,
                        state: rReq.state ?? "before",
                        in: activeWS
                    )
                    let c = r.restoredText ?? ""
                    if r.removedCreatedFile {
                        _ = workspaceBox.planStore.locks.unlock(relativePath: r.relativePath)
                    } else if let prev = r.previousText {
                        workspaceBox.planStore.locks.adjustLocksAfterEdit(
                            relativePath: r.relativePath,
                            beforeText: prev,
                            afterText: c
                        )
                    }
                    let ext = (r.relativePath as NSString).pathExtension.lowercased()
                    let ol = c.isEmpty ? [] : WorkspaceOutline.extract(from: c, pathExtension: ext)
                    let st = WorkspaceOutline.documentStats(for: c)
                    let lk = workspaceBox.planStore.locks.locks(for: r.relativePath, content: c)
                    let hi = workspaceBox.planStore.history.summaries(for: r.relativePath, limit: 30)
                    return (r, c, ol, st, lk, hi)
                }
                struct RestoreResp: Encodable {
                    let ok: Bool
                    let editId: String
                    let safetyRecordId: String?
                    let path: String
                    let removedCreatedFile: Bool
                    let content: String
                    let wordCount: Int
                    let readingMinutes: Int
                    let outline: [WorkspaceOutline.Entry]
                    let locks: [WorkspaceLock]
                    let history: [WorkspaceEditHistory.SnapshotSummary]
                }
                let resp = RestoreResp(
                    ok: true,
                    editId: restored.id,
                    safetyRecordId: restored.safetyRecordId,
                    path: restored.relativePath,
                    removedCreatedFile: restored.removedCreatedFile,
                    content: content,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    outline: outline,
                    locks: locks,
                    history: history
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/restore", status: 200, detail: "restored \(restored.relativePath) from \(rReq.editId)")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "409 Conflict", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/skills", uiEnabled {
            let globalDir: URL? = requestIsRemote ? nil : SkillRegistry.globalDirectory
            let loaded = SkillRegistry.loadAll(workspace: workspace, globalDir: globalDir)
            struct SkillsResp: Encodable {
                let canManage: Bool
                let skills: [SkillRegistry.SkillSummary]
            }
            sendResponse(
                fd: fd,
                status: "200 OK",
                contentType: "application/json",
                body: OpenAIFormat.encodeJSON(SkillsResp(
                    canManage: allowWorkspaceSwitch,
                    skills: SkillRegistry.summaries(for: loaded)
                )),
                allowCrossOrigin: false
            )
            return
        }

        if req.method == "POST", path == "/v1/skills/expand", uiEnabled {
            guard req.body.count <= MentionResolver.maxInputPromptBytes + 4096 else {
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Skill request exceeds size limit."), allowCrossOrigin: false)
                return
            }
            struct ExpandReq: Decodable {
                let name: String
                let arguments: String?
            }
            let globalDir: URL? = requestIsRemote ? nil : SkillRegistry.globalDirectory
            guard let exp = try? JSONDecoder().decode(ExpandReq.self, from: req.body),
                  let skill = SkillRegistry.resolve(slashCommand: exp.name, workspace: workspace, globalDir: globalDir) else {
                sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Skill not found."), allowCrossOrigin: false)
                return
            }
            let prompt = SkillRegistry.expand(skill, arguments: exp.arguments ?? "")
            struct ExpandResp: Encodable {
                let name: String
                let source: String
                let preferredMode: String?
                let prompt: String
            }
            sendResponse(
                fd: fd,
                status: "200 OK",
                contentType: "application/json",
                body: OpenAIFormat.encodeJSON(ExpandResp(name: skill.name, source: skill.source.rawValue, preferredMode: skill.preferredMode, prompt: prompt)),
                allowCrossOrigin: false
            )
            return
        }

        if req.method == "POST", path == "/v1/skills", uiEnabled {
            guard allowWorkspaceSwitch else {
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Custom skills can only be edited on the host machine.", type: "permission_error"), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/skills", status: 403, detail: "blocked off this machine")
                return
            }
            guard req.body.count <= SkillRegistry.maxSkillFileBytes + 4096 else {
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Skill exceeds 32KB limit."), allowCrossOrigin: false)
                return
            }
            struct ManageSkillReq: Decodable {
                let action: String?
                let name: String
                let description: String?
                let prompt: String?
                let category: String?
                let preferredMode: String?
            }
            guard let mReq = try? JSONDecoder().decode(ManageSkillReq.self, from: req.body) else {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Invalid JSON body."), allowCrossOrigin: false)
                return
            }
            do {
                let detail: String = try workspaceBox.mutationLock.withLock {
                    if (mReq.action ?? "").lowercased() == "delete" {
                        let removed = try SkillRegistry.deleteCustomSkill(name: mReq.name, workspace: workspace)
                        return removed.map { "deleted \($0.source.rawValue) /\($0.name)" } ?? "not found"
                    } else {
                        let saved = try SkillRegistry.saveCustomSkill(
                            name: mReq.name,
                            description: mReq.description ?? "",
                            prompt: mReq.prompt ?? "",
                            category: mReq.category ?? "general",
                            preferredMode: mReq.preferredMode,
                            workspace: workspace
                        )
                        return "saved \(saved.source.rawValue) \(saved.slashName)"
                    }
                }
                let loaded = SkillRegistry.loadAll(workspace: workspace)
                struct Resp: Encodable {
                    let canManage: Bool
                    let skills: [SkillRegistry.SkillSummary]
                }
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(Resp(canManage: allowWorkspaceSwitch, skills: SkillRegistry.summaries(for: loaded))), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/skills", status: 200, detail: detail)
            } catch {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "\(error)"), allowCrossOrigin: false)
            }
            return
        }

        if path.hasPrefix("/v1/sessions/") {
            let tail = String(path.dropFirst("/v1/sessions/".count))
            let parts = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if parts.count >= 2, parts[1] == "context" {
                if requestIsRemote {
                    let body = OpenAIFormat.encodeError(message: "Session context routes are only available from this machine or your own Tailscale account.", type: "permission_error")
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
                let sid = parts[0]
                if req.method == "GET", parts.count == 2 {
                    let res = ServeContextAPI.handleSessionContext(sessionID: sid)
                    sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
                    log.logEvent(route: "GET /v1/sessions/:id/context", status: res.statusCode, detail: res.detail)
                    return
                }
                if req.method == "POST", parts.count == 3, parts[2] == "compact" {
                    let res = ServeContextAPI.handleSessionCompact(sessionID: sid, body: req.body)
                    sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
                    log.logEvent(route: "POST /v1/sessions/:id/context/compact", status: res.statusCode, detail: res.detail)
                    return
                }
                if req.method == "GET", parts.count == 3, parts[2] == "artifacts" {
                    let res = ServeContextAPI.handleListArtifacts(sessionID: sid)
                    sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
                    return
                }
                if req.method == "GET", parts.count == 4, parts[2] == "artifacts" {
                    let offset = Self.queryParam("offset", in: req.path).flatMap(Int.init) ?? 1
                    let limit = Self.queryParam("limit", in: req.path).flatMap(Int.init) ?? ContextArtifactStore.defaultLineLimit
                    let query = Self.queryParam("query", in: req.path)
                    let res = ServeContextAPI.handleReadArtifact(sessionID: sid, artifactID: parts[3], offset: offset, limit: limit, query: query)
                    sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
                    return
                }
            }
        }

        if (path == "/v1/sessions" || path.hasPrefix("/v1/sessions/")), uiEnabled {
            guard allowWorkspaceSwitch else {
                sendResponse(
                    fd: fd,
                    status: "403 Forbidden",
                    contentType: "application/json",
                    body: OpenAIFormat.encodeError(
                        message: "Saved chat sessions can only be accessed on the host machine or your own Tailscale account.",
                        type: "permission_error"
                    ),
                    allowCrossOrigin: false
                )
                return
            }

            if req.method == "GET", path == "/v1/sessions" {
                let queryItems = URLComponents(string: "http://localhost\(req.path)")?.queryItems ?? []
                let limit = queryItems.first(where: { $0.name == "limit" })?.value.flatMap(Int.init)
                    ?? UnifiedSessionBridge.defaultSessionsLimit
                let wsFilterParam = queryItems.first(where: { $0.name == "workspace" })?.value
                struct SessionsListResp: Encodable {
                    let sessions: [UnifiedSessionBridge.SessionSummary]
                }
                if wsFilterParam == "current" && workspace == nil {
                    sendResponse(
                        fd: fd,
                        status: "200 OK",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeJSON(SessionsListResp(sessions: [])),
                        allowCrossOrigin: false
                    )
                    return
                }
                let wsFilter: String? = (wsFilterParam == "current") ? workspace?.rootURL.path : nil
                let sessions = UnifiedSessionBridge.listSessions(limit: limit, workspaceFilter: wsFilter)
                sendResponse(
                    fd: fd,
                    status: "200 OK",
                    contentType: "application/json",
                    body: OpenAIFormat.encodeJSON(SessionsListResp(sessions: sessions)),
                    allowCrossOrigin: false
                )
                return
            }

            if req.method == "POST", path == "/v1/sessions/turn" {
                guard req.body.count <= UnifiedSessionBridge.maxRequestBodyBytes else {
                    sendResponse(
                        fd: fd,
                        status: "413 Payload Too Large",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeError(message: "Session turn exceeds storage size limit."),
                        allowCrossOrigin: false
                    )
                    return
                }
                guard let turnReq = try? JSONDecoder().decode(UnifiedSessionBridge.AppendTurnRequest.self, from: req.body) else {
                    sendResponse(
                        fd: fd,
                        status: "400 Bad Request",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeError(message: "Invalid JSON body."),
                        allowCrossOrigin: false
                    )
                    return
                }
                let snap = engine.currentSnapshot()
                let editionWire = snap.loaded.edition == .desertAnt ? "standard" : "silver"
                do {
                    let saved = try UnifiedSessionBridge.appendTurn(
                        turnReq,
                        workspace: workspace,
                        defaultModel: snap.loaded.modelID,
                        defaultDisplayName: snap.loaded.displayName,
                        defaultEdition: editionWire,
                        defaultContextWindow: snap.contextLength
                    )
                    sendResponse(
                        fd: fd,
                        status: "200 OK",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeJSON(saved),
                        allowCrossOrigin: false
                    )
                    log.logEvent(route: "POST /v1/sessions/turn", status: 200, detail: "saved \(saved.sessionId) (turn \(saved.turnCount))")
                } catch {
                    let msg = "\(error)"
                    let status = msg.contains("currently open in another Desert Ant process") ? "409 Conflict" : "400 Bad Request"
                    sendResponse(
                        fd: fd,
                        status: status,
                        contentType: "application/json",
                        body: OpenAIFormat.encodeError(message: msg),
                        allowCrossOrigin: false
                    )
                }
                return
            }

            if req.method == "GET", path.hasPrefix("/v1/sessions/") {
                let rawID = String(path.dropFirst("/v1/sessions/".count))
                guard !rawID.contains("/"), let cleanID = ChatTranscript.sanitizeSessionID(rawID) else {
                    sendResponse(
                        fd: fd,
                        status: "400 Bad Request",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeError(message: "Invalid session ID."),
                        allowCrossOrigin: false
                    )
                    return
                }
                guard let detail = UnifiedSessionBridge.loadSession(id: cleanID) else {
                    sendResponse(
                        fd: fd,
                        status: "404 Not Found",
                        contentType: "application/json",
                        body: OpenAIFormat.encodeError(message: "Session not found.", type: "not_found_error"),
                        allowCrossOrigin: false
                    )
                    return
                }
                sendResponse(
                    fd: fd,
                    status: "200 OK",
                    contentType: "application/json",
                    body: OpenAIFormat.encodeJSON(detail),
                    allowCrossOrigin: false
                )
                return
            }
        }

        if req.method == "GET", path == "/v1/workspace/suggest", uiEnabled {
            guard let ws = workspace else {
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data(#"{"suggestions":[]}"#.utf8), allowCrossOrigin: false)
                return
            }
            let queryItems = URLComponents(string: "http://localhost\(req.path)")?.queryItems ?? []
            let q = queryItems.first(where: { $0.name == "q" })?.value ?? ""
            let lim = queryItems.first(where: { $0.name == "limit" })?.value.flatMap(Int.init) ?? 12
            let suggestions = MentionResolver.suggest(query: q, in: ws, limit: lim)
            struct SuggestResp: Encodable { let suggestions: [MentionResolver.Suggestion] }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(SuggestResp(suggestions: suggestions)), allowCrossOrigin: false)
            return
        }

        if req.method == "POST", path == "/v1/workspace/mentions", uiEnabled {
            guard let ws = workspace else {
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data(#"{"mentions":[],"contextBlock":null}"#.utf8), allowCrossOrigin: false)
                return
            }
            guard req.body.count <= MentionResolver.maxInputPromptBytes + 4096 else {
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Prompt text exceeds mention scan limit."), allowCrossOrigin: false)
                return
            }
            struct MentionReq: Decodable { let text: String }
            guard let mReq = try? JSONDecoder().decode(MentionReq.self, from: req.body) else {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Invalid JSON body."), allowCrossOrigin: false)
                return
            }
            let res = MentionResolver.resolveMentions(in: mReq.text, workspace: ws)
            struct MentionResp: Encodable {
                let mentions: [MentionResolver.ResolvedMention]
                let contextBlock: String?
            }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(MentionResp(mentions: res.mentions, contextBlock: res.contextBlock)), allowCrossOrigin: false)
            return
        }

        if req.method == "POST", path == "/v1/workspace/run/plan", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Running local commands is only allowed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace/run/plan", status: 403, detail: "blocked off this machine")
                return
            }
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(
                    message: "No working folder connected. Connect one in Web Chat Settings or pass `da serve --dir <folder>`.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard ws.writable else {
                let body = OpenAIFormat.encodeError(
                    message: "Working folder '\(ws.displayName)' is read-only. Reconnect it writable to run commands.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let args: ToolJSONValue = (try? JSONDecoder().decode(ToolJSONValue.self, from: req.body)) ?? .object([:])
            let call = ParsedToolCall(id: "cmd_\(UUID().uuidString.prefix(8))", name: WorkspaceRunner.toolName, arguments: args)
            do {
                let plan = try WorkspaceRunner.plan(call: call, in: ws)
                let entry = workspaceBox.commandPlans.store(plan, workspace: ws)
                let projectPerms = PermissionStore.loadProject(in: ws)
                let autoApproved: Bool = {
                    if plan.isReadOnlySafe && !plan.forcePrompt { return true }
                    guard let act = plan.action, !plan.forcePrompt else { return false }
                    if projectPerms.autoEdit && PermissionStore.isAutoEditEligible(act) { return true }
                    return projectPerms.rules.contains { PermissionStore.matches($0, action: act) }
                }()
                let autoEditEligible: Bool = {
                    guard !plan.forcePrompt, let act = plan.action else { return false }
                    return PermissionStore.isAutoEditEligible(act)
                }()
                struct RunPlanResp: Encodable {
                    let planId: String
                    let command: String
                    let purpose: String?
                    let summary: String
                    let scope: String
                    let timeoutSeconds: Int
                    let forcePrompt: Bool
                    let allowSessionGrant: Bool
                    let autoApproved: Bool
                    let autoEditEligible: Bool
                    let warningLines: [String]
                }
                let resp = RunPlanResp(
                    planId: entry.id,
                    command: plan.command,
                    purpose: plan.purpose,
                    summary: plan.action?.summary ?? "Run `\(plan.command)` in \(plan.workspaceName)",
                    scope: plan.scopePrefix,
                    timeoutSeconds: plan.timeoutSeconds,
                    forcePrompt: plan.forcePrompt,
                    allowSessionGrant: plan.allowSessionGrant,
                    autoApproved: autoApproved,
                    autoEditEligible: autoEditEligible,
                    warningLines: plan.warningLines
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/run/plan", status: 200, detail: plan.scopePrefix)
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/run/execute", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(
                    message: "Running local commands is only allowed on the machine running `da serve` or your own Tailscale account.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace/run/execute", status: 403, detail: "blocked off this machine")
                return
            }
            guard let ws = workspaceBox.current, ws.writable else {
                let body = OpenAIFormat.encodeError(message: "Writable working folder required.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct ExecReq: Decodable {
                let planId: String
                let allowProject: Bool?
            }
            guard let execReq = try? JSONDecoder().decode(ExecReq.self, from: req.body), !execReq.planId.isEmpty else {
                let body = OpenAIFormat.encodeError(message: "Missing planId.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            guard let plan = workspaceBox.commandPlans.take(execReq.planId, expectedWorkspacePath: ws.rootURL.path) else {
                let body = OpenAIFormat.encodeError(message: "Command plan expired or already executed.", type: "invalid_request_error")
                sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                return
            }
            if execReq.allowProject == true && !plan.forcePrompt {
                if let rule = try? PermissionStore.parseRule(plan.scopePrefix) {
                    var projectPerms = PermissionStore.loadProject(in: ws)
                    if !projectPerms.rules.contains(rule) {
                        projectPerms.rules.append(rule)
                        try? PermissionStore.saveProject(projectPerms, in: ws)
                    }
                }
            }
            guard Self.commandRunLimiter.wait(timeout: .now() + .seconds(5)) == .success else {
                let body = OpenAIFormat.encodeError(message: "Another command is already running. Wait a moment and try again.", type: "rate_limit_error")
                sendResponse(fd: fd, status: "429 Too Many Requests", contentType: "application/json", body: body)
                return
            }
            defer { Self.commandRunLimiter.signal() }
            let res = WorkspaceRunner.execute(
                plan: plan,
                in: ws,
                isCancelled: { ServeSocket.peerHasClosed(fd) }
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data(res.jsonPayload.utf8))
            log.logEvent(route: "POST /v1/workspace/run/execute", status: 200, detail: res.summary)
            return
        }

        if req.method == "POST", path == "/v1/workspace/run/discard", uiEnabled {
            guard allowWorkspaceSwitch else {
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Forbidden.", type: "permission_error"))
                return
            }
            struct DiscardReq: Decodable { let planId: String }
            if let d = try? JSONDecoder().decode(DiscardReq.self, from: req.body) {
                workspaceBox.commandPlans.discard(d.planId)
            }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data(#"{"discarded":true}"#.utf8))
            return
        }

        if req.method == "POST", path == "/v1/workspace/plan", uiEnabled {
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(
                    message: "No working folder connected. Connect one in Web Chat Settings or pass `da serve --dir <folder>`.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct PlanReq: Decodable {
                let tool: String
                let arguments: ToolJSONValue?
            }
            guard let planReq = try? JSONDecoder().decode(PlanReq.self, from: req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid plan request JSON.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                return
            }
            let call = ParsedToolCall(
                id: "plan_\(UUID().uuidString.prefix(8))",
                name: planReq.tool,
                arguments: planReq.arguments ?? .object([:])
            )
            do {
                guard let mutation = try ws.planMutation(for: call, locks: workspaceBox.planStore.locks) else {
                    let body = OpenAIFormat.encodeError(message: "Tool '\(planReq.tool)' does not produce a staged edit plan.")
                    sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                    return
                }
                let entry = workspaceBox.planStore.store(toolName: planReq.tool, mutation: mutation, workspaceRootPath: ws.rootURL.path)
                struct DiffLineDTO: Encodable {
                    let kind: String
                    let lineNumber: Int?
                    let text: String
                }
                struct PlanResp: Encodable {
                    let planId: String
                    let tool: String
                    let kind: String
                    let path: String
                    let summary: String
                    let statsLabel: String
                    let added: Int
                    let removed: Int
                    let isMarkdown: Bool
                    let totalLines: Int
                    let wordCount: Int
                    let readingMinutes: Int
                    let matchedBy: String?
                    let forcePrompt: Bool
                    let autoApproved: Bool
                    let autoApprovedByAutoEdit: Bool
                    let autoApprovedByRule: Bool
                    let touchedLocks: [WorkspaceLock]
                    let warningLines: [String]
                    let lockDeclineMessage: String?
                    let locks: [WorkspaceLock]
                    let beforeContent: String
                    let afterContent: String
                    let outline: [WorkspaceOutline.Entry]
                    let diffLines: [DiffLineDTO]
                }

                let kindLabel: String
                let relPath: String
                let preview: WorkspaceDiff.Preview
                let beforeStr: String
                let afterStr: String
                let matchedBy: String?
                let url: URL
                switch mutation {
                case .edit(let plan):
                    kindLabel = "edit"
                    relPath = plan.relativePath
                    preview = plan.preview
                    beforeStr = String(data: plan.originalBytes, encoding: .utf8) ?? ""
                    afterStr = String(data: plan.finalBytes, encoding: .utf8) ?? ""
                    matchedBy = plan.matchedBy
                    url = plan.url
                case .write(let plan):
                    kindLabel = plan.appended ? "append" : (plan.existed ? "overwrite" : "create")
                    relPath = plan.relativePath
                    preview = plan.preview
                    beforeStr = plan.originalBytes.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    afterStr = String(data: plan.finalBytes, encoding: .utf8) ?? ""
                    matchedBy = nil
                    url = plan.url
                }
                let ext = url.pathExtension.lowercased()
                let isMarkdown = ext == "md" || ext == "markdown" || ext == "txt"
                let outline = WorkspaceOutline.extract(from: afterStr, pathExtension: ext)
                let stats = WorkspaceOutline.documentStats(for: afterStr)
                let fileLocks = workspaceBox.planStore.locks.locks(for: relPath, content: beforeStr)
                let diffDTOs = preview.allLines.map { line -> DiffLineDTO in
                    let k: String
                    switch line.kind {
                    case .meta: k = "meta"
                    case .context: k = "context"
                    case .added: k = "added"
                    case .removed: k = "removed"
                    case .plain: k = "plain"
                    }
                    return DiffLineDTO(kind: k, lineNumber: line.lineNumber, text: line.text)
                }
                let projectPerms = PermissionStore.loadProject(in: ws)
                let autoByEdit = !mutation.action.forcePrompt && ws.writable && projectPerms.autoEdit && PermissionStore.isAutoEditEligible(mutation.action)
                let autoByRule = !mutation.action.forcePrompt && projectPerms.rules.contains(where: { PermissionStore.matches($0, action: mutation.action) })
                let autoApproved = autoByEdit || autoByRule
                let resp = PlanResp(
                    planId: entry.id,
                    tool: planReq.tool,
                    kind: kindLabel,
                    path: relPath,
                    summary: mutation.action.summary,
                    statsLabel: preview.statsLabel,
                    added: preview.added,
                    removed: preview.removed,
                    isMarkdown: isMarkdown,
                    totalLines: stats.lines,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    matchedBy: matchedBy,
                    forcePrompt: mutation.action.forcePrompt,
                    autoApproved: autoApproved,
                    autoApprovedByAutoEdit: autoByEdit,
                    autoApprovedByRule: autoByRule,
                    touchedLocks: mutation.touchedLocks,
                    warningLines: mutation.action.warningLines,
                    lockDeclineMessage: mutation.action.customDeclineMessage,
                    locks: fileLocks,
                    beforeContent: beforeStr,
                    afterContent: afterStr,
                    outline: outline,
                    diffLines: diffDTOs
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/plan", status: 200, detail: mutation.action.summary)
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "POST", path == "/v1/workspace/apply", uiEnabled {
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct ApplyReq: Decodable { let planId: String }
            guard let applyReq = try? JSONDecoder().decode(ApplyReq.self, from: req.body),
                  let entry = workspaceBox.planStore.take(id: applyReq.planId) else {
                let body = OpenAIFormat.encodeError(message: "Edit plan not found or already applied.")
                sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
                return
            }
            let (result, recOpt): (ToolExecutionResult, WorkspaceEditHistory.Record?) = workspaceBox.mutationLock.withLock {
                guard let activeWS = workspaceBox.current,
                      activeWS.writable,
                      WorkspaceScope.normalizedPathKey(activeWS.rootURL.path) == WorkspaceScope.normalizedPathKey(ws.rootURL.path),
                      WorkspaceScope.normalizedPathKey(activeWS.rootURL.path) == WorkspaceScope.normalizedPathKey(entry.workspaceRootPath) else {
                    return (
                        ToolExecutionResult(
                            toolName: entry.toolName,
                            specialistID: entry.toolName,
                            summary: "Working folder changed or became read-only while waiting for approval.",
                            jsonPayload: "{\"error\":\"Working folder changed or became read-only while waiting for approval.\"}",
                            elapsedMs: 0,
                            isError: true
                        ),
                        nil
                    )
                }
                let r = activeWS.executePlannedMutation(entry.mutation, toolName: entry.toolName, locks: workspaceBox.planStore.locks)
                if r.isError { return (r, nil) }
                let rec = workspaceBox.planStore.history.record(
                    mutation: entry.mutation,
                    toolName: entry.toolName,
                    summary: r.summary
                )
                return (r, rec)
            }
            if result.isError || recOpt == nil {
                sendResponse(fd: fd, status: "409 Conflict", contentType: "application/json", body: Data(result.jsonPayload.utf8))
                log.logEvent(route: "POST /v1/workspace/apply", status: 409, detail: result.summary, elapsedMs: result.elapsedMs)
                return
            }
            let rec = recOpt!
            let updatedText = String(data: rec.afterBytes, encoding: .utf8) ?? ""
            let ext = rec.url.pathExtension.lowercased()
            let outline = WorkspaceOutline.extract(from: updatedText, pathExtension: ext)
            let stats = WorkspaceOutline.documentStats(for: updatedText)
            let updatedLocks = workspaceBox.planStore.locks.locks(for: rec.relativePath, content: updatedText)
            let history = workspaceBox.planStore.history.summaries(for: rec.relativePath, limit: 30)
            struct ApplyResp: Encodable {
                let ok: Bool
                let editId: String
                let path: String
                let summary: String
                let result: String
                let content: String
                let wordCount: Int
                let readingMinutes: Int
                let outline: [WorkspaceOutline.Entry]
                let locks: [WorkspaceLock]
                let history: [WorkspaceEditHistory.SnapshotSummary]
            }
            let resp = ApplyResp(
                ok: true,
                editId: rec.id,
                path: rec.relativePath,
                summary: result.summary,
                result: result.jsonPayload,
                content: updatedText,
                wordCount: stats.words,
                readingMinutes: stats.readingMinutes,
                outline: outline,
                locks: updatedLocks,
                history: history
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
            log.logEvent(route: "POST /v1/workspace/apply", status: 200, detail: result.summary, elapsedMs: result.elapsedMs)
            return
        }

        if req.method == "POST", path == "/v1/workspace/discard", uiEnabled {
            struct DiscardReq: Decodable { let planId: String }
            if let discardReq = try? JSONDecoder().decode(DiscardReq.self, from: req.body) {
                workspaceBox.planStore.discard(id: discardReq.planId)
            }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: Data(#"{"ok":true}"#.utf8))
            return
        }

        if req.method == "POST", path == "/v1/workspace/revert", uiEnabled {
            guard allowWorkspaceSwitch else {
                let body = OpenAIFormat.encodeError(message: "Reverting edits is only allowed on the host machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            guard workspace != nil else {
                let body = OpenAIFormat.encodeError(message: "No working folder connected.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            struct RevertReq: Decodable { let editId: String? }
            let revReq = try? JSONDecoder().decode(RevertReq.self, from: req.body)
            do {
                let (reverted, content, outline, stats, locks, history) = try workspaceBox.mutationLock.withLock {
                    guard let activeWS = workspaceBox.current, activeWS.writable else {
                        throw RunError("Working folder is read-only or disconnected.")
                    }
                    let r = try workspaceBox.planStore.history.revert(id: revReq?.editId, in: activeWS)
                    let c = r.restoredText ?? ""
                    if r.removedCreatedFile {
                        _ = workspaceBox.planStore.locks.unlock(relativePath: r.relativePath)
                    } else if let prev = r.previousText {
                        workspaceBox.planStore.locks.adjustLocksAfterEdit(
                            relativePath: r.relativePath,
                            beforeText: prev,
                            afterText: c
                        )
                    }
                    let ext = (r.relativePath as NSString).pathExtension.lowercased()
                    let ol = c.isEmpty ? [] : WorkspaceOutline.extract(from: c, pathExtension: ext)
                    let st = WorkspaceOutline.documentStats(for: c)
                    let lk = workspaceBox.planStore.locks.locks(for: r.relativePath, content: c)
                    let hi = workspaceBox.planStore.history.summaries(for: r.relativePath, limit: 30)
                    return (r, c, ol, st, lk, hi)
                }
                struct RevertResp: Encodable {
                    let ok: Bool
                    let editId: String
                    let path: String
                    let removedCreatedFile: Bool
                    let content: String
                    let wordCount: Int
                    let readingMinutes: Int
                    let outline: [WorkspaceOutline.Entry]
                    let locks: [WorkspaceLock]
                    let history: [WorkspaceEditHistory.SnapshotSummary]
                }
                let resp = RevertResp(
                    ok: true,
                    editId: reverted.id,
                    path: reverted.relativePath,
                    removedCreatedFile: reverted.removedCreatedFile,
                    content: content,
                    wordCount: stats.words,
                    readingMinutes: stats.readingMinutes,
                    outline: outline,
                    locks: locks,
                    history: history
                )
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(resp))
                log.logEvent(route: "POST /v1/workspace/revert", status: 200, detail: "reverted \(reverted.relativePath)")
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)")
                sendResponse(fd: fd, status: "409 Conflict", contentType: "application/json", body: body)
            }
            return
        }

        if req.method == "GET", path == "/v1/documents/extensions", uiEnabled {
            let rawExts = DocumentExtensionRegistry.shared.listExtensions(workspaceRoot: workspace?.rootURL)
            // Redact host filesystem manifest paths when queried by remote clients.
            let exts: [DocumentExtensionInfo] = allowWorkspaceSwitch ? rawExts : rawExts.map { info in
                let d = info.descriptor
                let safeSource: DocumentExtensionSource
                switch d.source {
                case .builtIn: safeSource = .builtIn
                case .userGlobal: safeSource = .userGlobal(manifestPath: "<user-extension>")
                case .workspaceLocal: safeSource = .workspaceLocal(manifestPath: "<workspace-extension>")
                }
                let safeDesc = DocumentExtensionDescriptor(
                    id: d.id, name: d.name, version: d.version, summary: d.summary,
                    extensions: d.extensions, capabilities: d.capabilities, priority: d.priority, source: safeSource
                )
                return DocumentExtensionInfo(descriptor: safeDesc, enabled: info.enabled, trusted: info.trusted, availability: info.availability)
            }
            struct DocExtResp: Encodable { let extensions: [DocumentExtensionInfo] }
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(DocExtResp(extensions: exts)), allowCrossOrigin: false)
            log.logEvent(route: "GET /v1/documents/extensions", status: 200, detail: "\(exts.count) extension(s)")
            return
        }

        if req.method == "POST", path.hasPrefix("/v1/documents/"), uiEnabled {
            let action = String(path.dropFirst("/v1/documents/".count))
            guard let ws = workspace else {
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: OpenAIFormat.encodeError(message: "No working folder connected. Pass `da serve --dir <folder>` first.", type: "permission_error"), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/documents/\(action)", status: 403, detail: "no --dir granted")
                return
            }
            guard req.body.count <= 65_536 else {
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Document request body exceeds 64 KB limit."), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/documents/\(action)", status: 413, detail: "body too large")
                return
            }
            struct DocReq: Decodable {
                let path: String
                let section: String?
                let offset: Int?
                let limit: Int?
                let maxBytes: Int?
                let query: String?
                let regex: Bool?
                let caseSensitive: Bool?
            }
            guard let dReq = try? JSONDecoder().decode(DocReq.self, from: req.body) else {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Invalid JSON body."), allowCrossOrigin: false)
                return
            }
            do {
                let url = try ws.resolve(dReq.path)
                try DocumentWorkspaceBridge.ensureSafeInputFile(at: url)
                let rel = ws.relativePath(for: url)
                switch action {
                case "outline":
                    guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .outline, workspaceRoot: ws.rootURL) else {
                        sendResponse(fd: fd, status: "415 Unsupported Media Type", contentType: "application/json", body: OpenAIFormat.encodeError(message: "No document extension supports outlining '\(rel)'."), allowCrossOrigin: false)
                        return
                    }
                    let outline = try handler.outline(at: url)
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(outline), allowCrossOrigin: false)
                    log.logEvent(route: "POST /v1/documents/outline", status: 200, detail: rel)
                case "read":
                    guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .read, workspaceRoot: ws.rootURL) else {
                        sendResponse(fd: fd, status: "415 Unsupported Media Type", contentType: "application/json", body: OpenAIFormat.encodeError(message: "No document extension supports reading '\(rel)'."), allowCrossOrigin: false)
                        return
                    }
                    let readReq = DocumentReadRequest(
                        section: dReq.section,
                        offset: dReq.offset,
                        limit: dReq.limit,
                        maxBytes: min(WorkspaceScope.maxReadBytes, max(1024, dReq.maxBytes ?? WorkspaceScope.maxReadBytes))
                    )
                    let res = try handler.read(at: url, request: readReq)
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(res), allowCrossOrigin: false)
                    log.logEvent(route: "POST /v1/documents/read", status: 200, detail: rel)
                case "search":
                    guard let q = dReq.query, !q.isEmpty else {
                        sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Missing required 'query'."), allowCrossOrigin: false)
                        return
                    }
                    guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .search, workspaceRoot: ws.rootURL) else {
                        sendResponse(fd: fd, status: "415 Unsupported Media Type", contentType: "application/json", body: OpenAIFormat.encodeError(message: "No document extension supports searching '\(rel)'."), allowCrossOrigin: false)
                        return
                    }
                    let hits = try handler.search(at: url, query: DocumentSearchQuery(query: q, caseSensitive: dReq.caseSensitive ?? false, isRegex: dReq.regex ?? false, maxMatches: min(100, max(1, dReq.limit ?? 40))))
                    struct HitsResp: Encodable { let path: String; let hits: [DocumentSearchHit] }
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(HitsResp(path: rel, hits: hits)), allowCrossOrigin: false)
                    log.logEvent(route: "POST /v1/documents/search", status: 200, detail: "\(rel) (\(hits.count) hits)")
                case "validate":
                    guard let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .validate, workspaceRoot: ws.rootURL) else {
                        sendResponse(fd: fd, status: "415 Unsupported Media Type", contentType: "application/json", body: OpenAIFormat.encodeError(message: "No document extension supports validating '\(rel)'."), allowCrossOrigin: false)
                        return
                    }
                    let issues = handler.validate(at: url)
                    let isValid = !issues.contains(where: { $0.severity == .error })
                    struct ValResp: Encodable { let path: String; let valid: Bool; let issues: [DocumentValidationIssue] }
                    sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(ValResp(path: rel, valid: isValid, issues: issues)), allowCrossOrigin: false)
                    log.logEvent(route: "POST /v1/documents/validate", status: 200, detail: "\(rel) (valid=\(isValid))")
                default:
                    sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Unknown document endpoint '/v1/documents/\(action)'."), allowCrossOrigin: false)
                }
            } catch let err as RunError {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: err.description), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/documents/\(action)", status: 400, detail: err.description)
            } catch let err as DocumentError {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: err.message), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/documents/\(action)", status: 400, detail: err.message)
            } catch {
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: OpenAIFormat.encodeError(message: "Failed to process document request."), allowCrossOrigin: false)
                log.logEvent(route: "POST /v1/documents/\(action)", status: 400, detail: "processing error")
            }
            return
        }

        if req.method == "POST", path.hasPrefix("/v1/workspace/"), uiEnabled {
            let toolName = String(path.dropFirst("/v1/workspace/".count))
            guard let ws = workspace else {
                let body = OpenAIFormat.encodeError(
                    message: "No working folder connected. Connect one in Web Chat Settings or pass `da serve --dir <folder>`.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace/\(toolName)", status: 403, detail: "no --dir granted")
                return
            }
            if toolName == WorkspaceRunner.toolName {
                let body = OpenAIFormat.encodeError(
                    message: "Commands must be planned with POST /v1/workspace/run/plan and confirmed with POST /v1/workspace/run/execute.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace/\(toolName)", status: 403, detail: "direct command run blocked; use plan+execute")
                return
            }
            if WorkspaceScope.isMutatingWorkspaceTool(toolName) {
                let body = OpenAIFormat.encodeError(
                    message: "File edits must be planned with POST /v1/workspace/plan and confirmed with POST /v1/workspace/apply.",
                    type: "permission_error"
                )
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/workspace/\(toolName)", status: 403, detail: "direct write blocked; use plan+apply")
                return
            }
            let args: ToolJSONValue = (try? JSONDecoder().decode(ToolJSONValue.self, from: req.body)) ?? .object([:])
            if toolName == WorkspaceGit.toolName, WorkspaceGit.isMutatingAction(in: args) {
                guard allowWorkspaceSwitch else {
                    let body = OpenAIFormat.encodeError(
                        message: "Mutating git actions are only allowed on the host machine or your own Tailscale account.",
                        type: "permission_error"
                    )
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
                let confirmed: Bool = {
                    if case .object(let dict) = args, case .bool(let b)? = dict["confirmed"] { return b }
                    return false
                }()
                guard ws.writable else {
                    let body = OpenAIFormat.encodeError(
                        message: "Folder '\(ws.displayName)' is read-only. Git write actions require write access.",
                        type: "permission_error"
                    )
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
                guard confirmed else {
                    let body = OpenAIFormat.encodeError(
                        message: "Mutating git actions require explicit user confirmation.",
                        type: "permission_error"
                    )
                    sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                    return
                }
            }
            let call = ParsedToolCall(id: "ws_\(UUID().uuidString.prefix(8))", name: toolName, arguments: args)
            let maxReadBytes: Int? = {
                guard toolName == "workspace_read_file" else { return nil }
                if let rawHeader = req.headers["x-desert-ant-max-read-bytes"],
                   let parsed = Int(rawHeader.trimmingCharacters(in: .whitespaces)),
                   parsed > 0 {
                    return max(1024, min(parsed, WorkspaceScope.maxReadBytes))
                }
                let ctxLen = engine.currentSnapshot().contextLength
                return ChatCompaction.readByteBudget(contextWindow: ctxLen, usedTokens: 0)
            }()
            let result = ws.execute(call: call, locks: workspaceBox.planStore.locks, maxReadBytes: maxReadBytes)
            let status = result.isError ? "400 Bad Request" : "200 OK"
            sendResponse(fd: fd, status: status, contentType: "application/json", body: Data(result.jsonPayload.utf8))
            log.logEvent(route: "POST /v1/workspace/\(toolName)", status: result.isError ? 400 : 200, detail: result.summary, elapsedMs: result.elapsedMs)
            return
        }

        if req.method == "GET", path == "/health" {
            struct Loading: Encodable {
                let model: String
                let display_name: String
                let elapsed_ms: Int
            }
            struct Warming: Encodable {
                let model: String
                let display_name: String
                let bytes_warmed: UInt64
                let bytes_total: UInt64
                let percent: Int
                let elapsed_ms: Int
            }
            struct Health: Encodable {
                let status: String
                let model: String
                let edition: String
                let backend: String
                let context_window: Int
                let max_context_window: Int?
                let context_note: String?
                let context_mode: String
                let warmed: Bool
                let phase: String?
                let weight_bytes: UInt64
                let memory_headroom_bytes: UInt64
                let keep_warm: Bool
                let supports_vision: Bool
                let supports_allowed_tools: Bool
                let loading: Loading?
                let warming: Warming?
            }
            let health = engine.healthSnapshot()
            let totalRAM = LLMMemory.physicalMemoryBytes
            let headroom = totalRAM > health.loaded.fileSizeBytes ? (totalRAM - health.loaded.fileSizeBytes) : 0
            let maxPos = health.loaded.llm.info.maxPositions
            let body = OpenAIFormat.encodeJSON(Health(
                status: "ok",
                model: health.loaded.modelID,
                edition: health.loaded.edition.rawValue,
                backend: health.backendName,
                context_window: health.contextLength,
                max_context_window: maxPos > 0 ? maxPos : nil,
                context_note: ChatChrome.formatContextNote(health.loaded.llm.defaultContextNote),
                context_mode: engine.contextMode,
                warmed: health.warmed,
                phase: health.phase,
                weight_bytes: health.loaded.fileSizeBytes,
                memory_headroom_bytes: headroom,
                keep_warm: keepWarmEnabled,
                supports_vision: health.loaded.llm.info.supportsVision,
                supports_allowed_tools: true,
                loading: health.loading.map {
                    Loading(model: $0.modelID, display_name: $0.displayName, elapsed_ms: Int(Date().timeIntervalSince($0.startedAt) * 1000))
                },
                warming: health.warming.map {
                    Warming(
                        model: $0.modelID,
                        display_name: $0.displayName,
                        bytes_warmed: $0.bytesWarmed,
                        bytes_total: $0.bytesTotal,
                        percent: $0.percent,
                        elapsed_ms: Int(Date().timeIntervalSince($0.startedAt) * 1000)
                    )
                }
            ))
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body, allowCrossOrigin: true)
            return
        }

        if req.method == "GET", path == "/v1/context" {
            let res = ServeContextAPI.handleServerContextInfo(engine: engine)
            sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body, allowCrossOrigin: false)
            log.logEvent(route: "GET /v1/context", status: res.statusCode, detail: res.detail)
            return
        }

        if req.method == "POST", path == "/v1/context/compact" {
            if requestIsRemote {
                let body = OpenAIFormat.encodeError(message: "Context compaction is only allowed from this machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/context/compact", status: 403, detail: "remote client refused")
                return
            }
            let snap = engine.currentSnapshot()
            let res = ServeContextAPI.handleStatelessCompact(
                body: req.body,
                defaultModelID: snap.loaded.modelID,
                defaultContextWindow: snap.contextLength,
                semanticSummarizer: { sumMsgs, maxTokens in
                    let gen = try engine.generate(
                        messages: sumMsgs,
                        maxTokens: maxTokens,
                        temperature: 0,
                        seed: 0,
                        extraStops: [],
                        onChunk: { _ in !ServeSocket.peerHasClosed(fd) }
                    )
                    return gen.text
                }
            )
            sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
            log.logEvent(route: "POST /v1/context/compact", status: res.statusCode, detail: res.detail)
            return
        }

        if req.method == "GET", path == "/v1/context/artifacts" {
            if requestIsRemote {
                let body = OpenAIFormat.encodeError(message: "Session artifacts are only available from this machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let sid = Self.queryParam("session_id", in: req.path)
            let res = ServeContextAPI.handleListArtifacts(sessionID: sid)
            sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
            return
        }

        if req.method == "GET", path.hasPrefix("/v1/context/artifacts/") {
            if requestIsRemote {
                let body = OpenAIFormat.encodeError(message: "Session artifacts are only available from this machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                return
            }
            let artifactID = String(path.dropFirst("/v1/context/artifacts/".count))
            let sid = Self.queryParam("session_id", in: req.path)
            let offset = Self.queryParam("offset", in: req.path).flatMap(Int.init) ?? 1
            let limit = Self.queryParam("limit", in: req.path).flatMap(Int.init) ?? ContextArtifactStore.defaultLineLimit
            let query = Self.queryParam("query", in: req.path)
            let res = ServeContextAPI.handleReadArtifact(sessionID: sid, artifactID: artifactID, offset: offset, limit: limit, query: query)
            sendResponse(fd: fd, status: res.status, contentType: "application/json", body: res.body)
            return
        }

        if req.method == "POST", path == "/v1/context" {
            if requestIsRemote {
                let body = OpenAIFormat.encodeError(message: "Context changes are only allowed from this machine or your own Tailscale account.", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/context", status: 403, detail: "remote client refused")
                return
            }
            guard let option = Self.parseContextUpdateRequest(req.body) else {
                let body = OpenAIFormat.encodeError(message: "Invalid context value. Pass \"auto\", \"max\", a shorthand like \"128k\" or \"1m\", or an integer >= 64.", type: "invalid_request_error")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/context", status: 400, detail: "invalid context")
                return
            }
            do {
                let result = try engine.setContext(option, quiet: quiet, palette: palette, log: log)
                sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(result))
            } catch {
                let message = LLMRuntime.formatError(error).description
                let body = OpenAIFormat.encodeError(message: message, type: "invalid_request_error")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/context", status: 400, detail: message)
            }
            return
        }

        if req.method == "GET", path == "/v1/models" {
            let snap = engine.currentSnapshot()
            let body = OpenAIFormat.encodeModelsList(
                activeModelID: snap.loaded.modelID,
                activeEdition: snap.loaded.edition,
                created: engine.startedAt,
                contextWindow: snap.contextLength,
                extraDir: engine.modelDir
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body, allowCrossOrigin: true)
            return
        }

        if req.method == "GET", path == "/api/tags" {
            let snap = engine.currentSnapshot()
            let body = OpenAIFormat.encodeOllamaTags(
                activeModelID: snap.loaded.modelID,
                activeEdition: snap.loaded.edition,
                extraDir: engine.modelDir
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body, allowCrossOrigin: true)
            return
        }

        if req.method == "GET", path == "/v1/catalog", uiEnabled {
            let requestedEdition = Self.queryParam("edition", in: req.path)
                .flatMap { LLMEditionPreference(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            let catalog = ServePull.catalog(
                canDownload: !requestIsRemote,
                edition: requestedEdition ?? engine.editionPreference,
                capabilities: .current(cacheRoot: CacheLocation.cacheRootOverride),
                extraDir: engine.modelDir,
                jobs: pulls
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: OpenAIFormat.encodeJSON(catalog))
            return
        }

        if req.method == "POST", path == "/api/pull" {
            handlePull(fd: fd, req: req, engine: engine, isExposed: requestIsRemote, pulls: pulls, log: log)
            return
        }

        if req.method == "POST", path == "/v1/chat/completions" {
            handleChatCompletions(fd: fd, req: req, engine: engine, allowModelSwap: allowModelSwap, quiet: quiet, palette: palette, log: log)
            return
        }

        if req.method == "POST", path == "/v1/messages" {
            handleAnthropicMessages(fd: fd, req: req, engine: engine, allowModelSwap: allowModelSwap, quiet: quiet, palette: palette, log: log)
            return
        }

        if req.method == "POST", path == "/v1/audio/transcriptions" {
            handleAudioTranscription(fd: fd, req: req, allowDownload: !requestIsRemote, log: log)
            return
        }

        if req.method == "POST", path.hasPrefix("/v1/specialists/") {
            let specialistID = String(path.dropFirst("/v1/specialists/".count))
            handleSpecialistRequest(
                fd: fd,
                specialistID: specialistID,
                req: req,
                workspace: workspace,
                restrictPaths: restrictSpecialistPaths,
                allowDownloads: !requestIsRemote,
                log: log
            )
            return
        }

        let body = OpenAIFormat.encodeError(message: "Route not found: \(req.method) \(path)", type: "not_found_error")
        sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
        log.logEvent(route: "\(req.method) \(path)", status: 404, detail: "not found")
    }

    /// Parses a `POST /v1/context` JSON body (`{"context": "128k" | "auto" | "max" | 131072 | null}`).
    static func parseContextUpdateRequest(_ body: Data) -> LLMContextOption? {
        struct Payload: Decodable {
            enum Value: Decodable {
                case auto
                case string(String)
                case int(Int)

                init(from decoder: Decoder) throws {
                    let c = try decoder.singleValueContainer()
                    if c.decodeNil() {
                        self = .auto
                        return
                    }
                    if (try? c.decode(Bool.self)) != nil {
                        throw DecodingError.typeMismatch(
                            Int.self,
                            .init(codingPath: decoder.codingPath, debugDescription: "Boolean is not a valid context.")
                        )
                    }
                    if let s = try? c.decode(String.self) {
                        self = .string(s)
                        return
                    }
                    if let i = try? c.decode(Int.self) {
                        self = .int(i)
                        return
                    }
                    throw DecodingError.typeMismatch(
                        String.self,
                        .init(codingPath: decoder.codingPath, debugDescription: "Expected string, integer, or null.")
                    )
                }
            }

            let context: Value
        }

        guard let payload = try? JSONDecoder().decode(Payload.self, from: body) else {
            return nil
        }
        switch payload.context {
        case .auto:
            return .auto
        case .string(let s):
            return LLMContextOption.parse(s)
        case .int(let n):
            guard n >= LLMContextOption.minTokens, n <= LLMContextOption.maxTokens else { return nil }
            return .exact(n)
        }
    }

    private static func handlePull(
        fd: ServeSocket.Handle,
        req: HTTPRequest,
        engine: ServeEngine,
        isExposed: Bool,
        pulls: ServePull.Jobs,
        log: ServeLog
    ) {
        let modelDir = engine.modelDir
        let backend = engine.backend
        let checkHardware = engine.checkHardware
        let downloader: ServePull.Downloader = { entry, edition, onBytes in
            _ = try await LLMRuntime.ensureDownloaded(
                entry: entry,
                editionPreference: edition,
                modelDir: modelDir,
                backend: backend,
                checkHardware: checkHardware,
                quiet: true,
                onBytes: onBytes
            )
        }
        let started = Date()
        let outcome = ServePull.handle(
            body: req.body,
            isExposed: isExposed,
            defaultEdition: engine.editionPreference,
            jobs: pulls,
            downloader: downloader,
            connection: ServePull.Connection(
                respond: { status, body in
                    sendResponse(fd: fd, status: status, contentType: "application/json", body: body)
                },
                startStream: { writeNDJSONHeaders(fd: fd) },
                send: { writeAll(fd: fd, data: $0) },
                clientGone: { ServeSocket.peerHasClosed(fd) }
            )
        )
        let elapsedMs = Date().timeIntervalSince(started) * 1000
        switch outcome {
        case .refused(let status, let message):
            log.logEvent(route: "POST /api/pull", status: status, detail: message)
        case .finished(let model):
            log.logEvent(route: "POST /api/pull", status: 200, detail: "\(model) downloaded", elapsedMs: elapsedMs)
        case .failed(let model, let message):
            log.logEvent(route: "POST /api/pull", status: 500, detail: "\(model): \(message)", elapsedMs: elapsedMs)
        case .clientLeft(let model):
            log.logEvent(route: "POST /api/pull", status: 200, detail: "\(model): client left, the download continues", elapsedMs: elapsedMs)
        }
    }

    private static let commandRunLimiter = DispatchSemaphore(value: 2)

    private static func handleSpecialistRequest(
        fd: ServeSocket.Handle,
        specialistID: String,
        req: HTTPRequest,
        workspace: WorkspaceScope?,
        restrictPaths: Bool,
        allowDownloads: Bool = true,
        log: ServeLog
    ) {
        let args: ToolJSONValue = (try? JSONDecoder().decode(ToolJSONValue.self, from: req.body)) ?? .object([:])
        var effectiveSpecialistID = specialistID
        var effectiveArgs = args
        if specialistID.lowercased() == SpecialistDispatcher.toolName {
            let synthetic = ParsedToolCall(id: "http_\(UUID().uuidString.prefix(8))", name: SpecialistDispatcher.toolName, arguments: args)
            switch SpecialistDispatcher.unwrap(synthetic) {
            case .call(let unwrapped):
                effectiveSpecialistID = unwrapped.name
                effectiveArgs = unwrapped.arguments
            case .failure(let err):
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: Data(err.jsonPayload.utf8))
                log.logEvent(route: "POST /v1/specialists/\(specialistID)", status: 400, detail: err.summary)
                return
            }
        }
        guard let resolved = SpecialistToolRegistry.resolveSpecialistID(from: effectiveSpecialistID) else {
            let body = OpenAIFormat.encodeError(message: "Unknown specialist model: \(effectiveSpecialistID)", type: "not_found_error")
            sendResponse(fd: fd, status: "404 Not Found", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/specialists/\(specialistID)", status: 404, detail: "unknown specialist")
            return
        }
        let cachedOnly = req.headers["x-desertant-cached-only"] == "1"
        if cachedOnly && Runners.runner(for: resolved)?.isDownloaded() != true {
            sendResponse(fd: fd, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }
        var call = ParsedToolCall(id: "http_\(UUID().uuidString.prefix(8))", name: resolved, arguments: effectiveArgs)
        if restrictPaths {
            do {
                call = try SpecialistToolRegistry.scoped(call: call, workspace: workspace, uploadsDir: ServeUI.uploadsDirectory())
            } catch {
                let body = OpenAIFormat.encodeError(message: "\(error)", type: "permission_error")
                sendResponse(fd: fd, status: "403 Forbidden", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/specialists/\(specialistID)", status: 403, detail: "path outside scope")
                return
            }
        }
        let box = ResultBox<ToolExecutionResult>()
        let sem = DispatchSemaphore(value: 0)
        Task {
            box.value = await SpecialistToolRegistry.execute(
                call: call,
                maxPayloadChars: 256_000,
                quiet: true,
                allowDownload: !cachedOnly && allowDownloads
            )
            sem.signal()
        }
        sem.wait()
        guard let res = box.value else {
            let body = OpenAIFormat.encodeError(message: "Specialist execution did not return a result.", type: "server_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/specialists/\(resolved)", status: 500, detail: "no result")
            return
        }
        let status = res.isError ? "400 Bad Request" : "200 OK"
        sendResponse(fd: fd, status: status, contentType: "application/json", body: Data(res.jsonPayload.utf8))
        log.logEvent(route: "POST /v1/specialists/\(resolved)", status: res.isError ? 400 : 200, detail: res.summary, elapsedMs: res.elapsedMs)
    }

    private static func handleAudioTranscription(
        fd: ServeSocket.Handle,
        req: HTTPRequest,
        allowDownload: Bool,
        log: ServeLog
    ) {
        guard Runners.runner(for: "voz") != nil else {
            let body = OpenAIFormat.encodeError(message: "Voz speech transcription is not available on this build.", type: "not_supported_error")
            sendResponse(fd: fd, status: "501 Not Implemented", contentType: "application/json", body: body)
            return
        }
        let contentType = req.headers["content-type"] ?? ""
        let (audioBytes, fileExt) = extractAudioPayload(body: req.body, contentType: contentType)
        guard !audioBytes.isEmpty else {
            let body = OpenAIFormat.encodeError(message: "No audio bytes found in request body.")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/audio/transcriptions", status: 400, detail: "empty audio body")
            return
        }
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-voz-\(UUID().uuidString).\(fileExt)")
        do {
            try audioBytes.write(to: tempURL, options: .atomic)
        } catch {
            let body = OpenAIFormat.encodeError(message: "Could not buffer audio upload: \(error)", type: "server_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body)
            return
        }
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let call = ParsedToolCall(id: "voz_\(UUID().uuidString.prefix(8))", name: "voz", arguments: .object(["path": .string(tempURL.path)]))
        let box = ResultBox<ToolExecutionResult>()
        let sem = DispatchSemaphore(value: 0)
        Task {
            box.value = await SpecialistToolRegistry.execute(call: call, maxPayloadChars: 512_000, quiet: true, allowDownload: allowDownload)
            sem.signal()
        }
        sem.wait()
        guard let res = box.value else {
            let body = OpenAIFormat.encodeError(message: "Transcription failed.", type: "server_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body)
            return
        }
        let status = res.isError ? "500 Internal Server Error" : "200 OK"
        let format = res.isError ? nil : multipartField("response_format", body: req.body, contentType: contentType)
        if let format, let rendered = renderTranscription(res.jsonPayload, format: format) {
            sendResponse(fd: fd, status: status, contentType: rendered.contentType, body: Data(rendered.body.utf8))
        } else {
            sendResponse(fd: fd, status: status, contentType: "application/json", body: Data(res.jsonPayload.utf8))
        }
        log.logEvent(route: "POST /v1/audio/transcriptions", status: res.isError ? 500 : 200, detail: res.summary, elapsedMs: res.elapsedMs)
    }

    /// OpenAI's `response_format`: text, srt, and vtt as plain bodies. json and
    /// verbose_json keep Voz's full JSON, which already carries `text`.
    static func renderTranscription(_ json: String, format: String) -> (contentType: String, body: String)? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let captions: [Caption] = ((object["captions"] as? [[String: Any]]) ?? []).compactMap { c in
            guard let start = (c["start"] as? NSNumber)?.doubleValue,
                  let end = (c["end"] as? NSNumber)?.doubleValue,
                  let text = c["text"] as? String else { return nil }
            return Caption(start: start, end: end, text: text)
        }
        switch format.lowercased() {
        case "text":
            return ("text/plain; charset=utf-8", ((object["text"] as? String) ?? "") + "\n")
        case "srt":
            return ("application/x-subrip; charset=utf-8", TranscriptFile.srt(captions))
        case "vtt":
            return ("text/vtt; charset=utf-8", TranscriptFile.vtt(captions))
        default:
            return nil
        }
    }

    /// A plain form field from a multipart body, such as `response_format`.
    static func multipartField(_ name: String, body: Data, contentType: String) -> String? {
        guard let range = contentType.range(of: "boundary=", options: .caseInsensitive) else { return nil }
        let boundary = String(contentType[range.upperBound...])
            .split(separator: ";").first
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? ""
        guard !boundary.isEmpty else { return nil }
        let marker = Data("name=\"\(name)\"".utf8)
        guard let field = body.range(of: marker),
              let headerEnd = body.range(of: Data("\r\n\r\n".utf8), in: field.upperBound..<body.endIndex) else { return nil }
        let valueEnd = body.range(of: Data("\r\n--\(boundary)".utf8), in: headerEnd.upperBound..<body.endIndex)?.lowerBound ?? body.endIndex
        let value = String(decoding: body[headerEnd.upperBound..<valueEnd], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value.count > 32 ? nil : value
    }

    private static func extractAudioPayload(body: Data, contentType: String) -> (Data, String) {
        if let range = contentType.range(of: "boundary=", options: .caseInsensitive) {
            let rawBoundary = String(contentType[range.upperBound...])
                .split(separator: ";").first
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? ""
            if !rawBoundary.isEmpty {
                let delim = Data("--\(rawBoundary)".utf8)
                let sep = Data("\r\n\r\n".utf8)
                var cursor = body.startIndex
                while let start = body.range(of: delim, in: cursor..<body.endIndex) {
                    let afterDelim = start.upperBound
                    if afterDelim + 2 <= body.endIndex,
                       body[afterDelim] == UInt8(ascii: "-"),
                       body[afterDelim + 1] == UInt8(ascii: "-") {
                        break
                    }
                    let nextStart = body.range(of: delim, in: afterDelim..<body.endIndex)?.lowerBound ?? body.endIndex
                    if let headerSep = body.range(of: sep, in: afterDelim..<nextStart) {
                        let headerStr = String(data: body[afterDelim..<headerSep.lowerBound], encoding: .utf8) ?? ""
                        if headerStr.contains("name=\"file\"") || headerStr.contains("filename=") {
                            var payload = body[headerSep.upperBound..<nextStart]
                            if payload.suffix(2) == Data("\r\n".utf8) {
                                payload = payload.dropLast(2)
                            }
                            let ext = extractFilenameExtension(from: headerStr) ?? "wav"
                            return (Data(payload), ext)
                        }
                    }
                    cursor = nextStart
                }
            }
        }
        return (body, "wav")
    }

    private static func extractFilenameExtension(from header: String) -> String? {
        guard let r = header.range(of: "filename=\"") else { return nil }
        let rest = header[r.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let name = String(rest[..<end])
        let ext = URL(fileURLWithPath: name).pathExtension.lowercased()
        return ext.isEmpty ? nil : ext
    }

    private final class ResultBox<T>: @unchecked Sendable {
        var value: T?
    }

    private static func handleChatCompletions(
        fd: ServeSocket.Handle,
        req: HTTPRequest,
        engine: ServeEngine,
        allowModelSwap: Bool,
        quiet: Bool,
        palette: Palette,
        log: ServeLog
    ) {
        let chatReq: OpenAIFormat.ChatCompletionRequest
        do {
            chatReq = try OpenAIFormat.parseChatRequest(req.body)
        } catch {
            let body = OpenAIFormat.encodeError(message: "Invalid JSON request body: \(error)")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/chat/completions", status: 400, detail: "invalid JSON body")
            return
        }

        guard !chatReq.messages.isEmpty else {
            let body = OpenAIFormat.encodeError(message: "messages must not be empty.")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/chat/completions", status: 400, detail: "empty messages")
            return
        }

        do {
            try engine.ensureModel(requestedID: allowModelSwap ? chatReq.model : nil, quiet: quiet, palette: palette, log: log)
        } catch {
            let body = OpenAIFormat.encodeError(message: "Could not switch model: \(error)", type: "server_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/chat/completions", status: 500, detail: "model switch failed")
            return
        }

        let snap = engine.currentSnapshot()
        let usesNativeTools = ServeToolCodec.usesNativeToolTemplate(for: snap.loaded.llm.chatFormat)
        let toolDefs: [ServeToolDefinition] = (chatReq.tools ?? []).map {
            ServeToolDefinition(
                name: $0.function.name,
                description: $0.function.description,
                parameters: $0.function.parameters
            )
        }
        let llmMessages = OpenAIFormat.toLLMMessages(
            chatReq.messages,
            tools: chatReq.tools,
            toolChoice: chatReq.toolChoice,
            responseFormat: chatReq.responseFormat,
            injectSystemTools: !usesNativeTools
        )
        let diffusionOpts: LLMDiffusionOptions?
        do {
            diffusionOpts = try LLMRuntime.makeDiffusionOptions(
                canvasLength: chatReq.diffusion?.canvasLength,
                entropyBound: chatReq.diffusion?.entropyBound,
                maxSteps: chatReq.diffusion?.maxSteps,
                seed: chatReq.seed ?? 42,
                isDiffusionModel: snap.loaded.llm.info.isDiffusion
            )
        } catch {
            let body = OpenAIFormat.encodeError(message: "\(error)")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/chat/completions", status: 400, detail: "invalid diffusion options")
            return
        }
        let sendDiffSteps = (chatReq.includeDiffusionSteps == true) && snap.loaded.llm.info.isDiffusion
        let declaredTools: Set<String>? = chatReq.tools.map { Set($0.map(\.function.name)) }
        let allowedTools: Set<String>? = {
            guard let declaredTools else { return nil }
            if chatReq.toolChoice == "none" { return [] }
            if let subset = ServeToolCodec.allowedAutoTools(in: chatReq.toolChoice) {
                return declaredTools.intersection(subset)
            }
            if let subset = ServeToolCodec.allowedTools(in: chatReq.toolChoice) {
                return declaredTools.intersection(subset)
            }
            return declaredTools
        }()
        let hasTools = !(chatReq.tools?.isEmpty ?? true) && (allowedTools.map { !$0.isEmpty } ?? true)
        let completionID = "chatcmpl-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))"
        let created = Int(Date().timeIntervalSince1970)
        let modelName = chatReq.model?.isEmpty == false ? chatReq.model! : snap.loaded.modelID
        let maxTokens = chatReq.requestedMaxTokens
        if let requestedMin = chatReq.minTokens {
            if requestedMin < 0 {
                let body = OpenAIFormat.encodeError(message: "min_tokens must be non-negative.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/chat/completions", status: 400, detail: "negative min_tokens")
                return
            }
            if let requestedMax = maxTokens, requestedMax > 0, requestedMin > requestedMax {
                let body = OpenAIFormat.encodeError(message: "min_tokens cannot exceed max_tokens.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
                log.logEvent(route: "POST /v1/chat/completions", status: 400, detail: "min_tokens > max_tokens")
                return
            }
        }
        let ignoreEOS = chatReq.ignoreEOS ?? false
        let minTokens = chatReq.minTokens
        let temp = chatReq.temperature ?? (chatReq.responseFormat != nil ? 0 : 0.6)
        let seed = chatReq.seed ?? 0
        let extraStops = chatReq.stop ?? []

        if chatReq.stream == true {
            guard writeSSEHeaders(fd: fd) else { return }

            let roleEvent = OpenAIFormat.encodeSSEChunk(
                id: completionID,
                created: created,
                model: modelName,
                role: "assistant",
                content: hasTools ? nil : ""
            )
            guard writeAll(fd: fd, data: Data(roleEvent.utf8)) else { return }

            do {
                let onStep: ((LLMDiffusionEvent) -> Bool)? = sendDiffSteps ? { ev in
                    let delta = OpenAIFormat.StreamDiffusionDelta(
                        canvas_index: ev.canvasIndex,
                        step: ev.step,
                        max_steps: ev.maxSteps,
                        committed_text: ev.committedText,
                        draft_text: ev.draftText,
                        locked_tokens: ev.committedTokens.count,
                        total_tokens: max(1, ev.acceptedMask.count),
                        accepted_this_step: ev.tokensAcceptedThisStep,
                        mean_entropy: ev.meanEntropy,
                        is_final: ev.isFinalStep
                    )
                    let event = OpenAIFormat.encodeSSEChunk(
                        id: completionID,
                        created: created,
                        model: modelName,
                        diffusion: delta
                    )
                    return writeAll(fd: fd, data: Data(event.utf8))
                } : nil

                var gate = ToolCallStreamGate(
                    normalizeThinkingTags: true,
                    enableToolHoldback: hasTools,
                    allowedToolNames: allowedTools ?? []
                )
                var splitter = OpenAIFormat.ReasoningStreamSplitter()
                // Disable loop detection when callers force fixed token counts (benchmarks with ignore_eos / min_tokens).
                let loopDetector: GenerationLoopDetector? = (ignoreEOS || (minTokens ?? 0) > 0) ? nil : GenerationLoopDetector()
                var streamedAnswerChars = 0
                var reasoningLimit = ReasoningLimit(tokens: chatReq.maxReasoningTokens)
                let clientStillConnected = ServeSocket.keepAliveCheck(fd)

                let emitSegments: ([OpenAIFormat.ReasoningStreamSplitter.Segment]) -> Bool = { segs in
                    for seg in segs {
                        if let detector = loopDetector {
                            if let r = seg.reasoning, detector.push(channel: .thinking, text: r) != nil {
                                return false
                            }
                            if let c = seg.content, detector.push(channel: .answer, text: c) != nil {
                                return false
                            }
                        }
                        if let c = seg.content { streamedAnswerChars += c.count }
                        let event = OpenAIFormat.encodeSSEChunk(
                            id: completionID,
                            created: created,
                            model: modelName,
                            content: seg.content,
                            reasoningContent: seg.reasoning
                        )
                        if !writeAll(fd: fd, data: Data(event.utf8)) {
                            return false
                        }
                        if let r = seg.reasoning, reasoningLimit.isReached(after: r) { return false }
                    }
                    return true
                }

                let result = try engine.generate(
                    messages: llmMessages,
                    maxTokens: maxTokens,
                    temperature: temp,
                    seed: seed,
                    extraStops: extraStops,
                    ignoreEOS: ignoreEOS,
                    minTokens: minTokens,
                    tools: usesNativeTools ? toolDefs : [],
                    toolChoice: chatReq.toolChoice,
                    reasoningEffort: chatReq.reasoningEffort,
                    promptOnly: chatReq.promptOnly == true,
                    diffusionOptions: diffusionOpts,
                    onDiffusionStep: onStep,
                    isCancelled: { ServeSocket.peerHasClosed(fd) },
                    onPhase: { phase in
                        _ = writeAll(fd: fd, data: Data(": da-phase: \(phase)\n\n".utf8))
                    }
                ) { chunk in
                    let ready = gate.push(chunk)
                    guard !ready.isEmpty else { return clientStillConnected() }
                    let segs = splitter.push(ready)
                    guard !segs.isEmpty else { return clientStillConnected() }
                    return emitSegments(segs)
                }

                let m = result.metrics
                let detectedLoop = loopDetector?.detection
                var finishReason = (detectedLoop != nil || m.stopped) ? "stop" : "length"
                if reasoningLimit.hit { finishReason = ReasoningLimit.finishReason }
                var emittedToolCalls = 0

                if let det = detectedLoop {
                    _ = gate.finish(suppressFlush: true)
                    _ = writeAll(fd: fd, data: Data(GenerationLoopDetector.encodeSSEComment(det).utf8))
                } else if hasTools {
                    let parsed = ServeToolCodec.parseClientToolCalls(
                        from: result.text,
                        allowedToolNames: allowedTools,
                        toolDefinitions: toolDefs,
                        idPrefix: "call_"
                    )
                    if !parsed.toolCalls.isEmpty {
                        _ = gate.finish(suppressFlush: true)
                        _ = emitSegments(splitter.finish())
                        let cleanSplit = OpenAIFormat.splitReasoningAndAnswer(parsed.content)
                        if streamedAnswerChars == 0 && !cleanSplit.answer.isEmpty {
                            let ev = OpenAIFormat.encodeSSEChunk(
                                id: completionID,
                                created: created,
                                model: modelName,
                                content: cleanSplit.answer
                            )
                            _ = writeAll(fd: fd, data: Data(ev.utf8))
                        }
                        finishReason = "tool_calls"
                        emittedToolCalls = parsed.toolCalls.count
                        for (idx, tc) in parsed.toolCalls.enumerated() {
                            let delta = OpenAIFormat.StreamToolCallDelta(
                                index: idx,
                                id: tc.id,
                                type: "function",
                                function: .init(name: tc.name, arguments: tc.argumentsJSONString)
                            )
                            let ev = OpenAIFormat.encodeSSEChunk(
                                id: completionID,
                                created: created,
                                model: modelName,
                                toolCalls: [delta]
                            )
                            _ = writeAll(fd: fd, data: Data(ev.utf8))
                        }
                    } else {
                        let tail = gate.finish(suppressFlush: false)
                        _ = emitSegments(splitter.push(tail) + splitter.finish())
                    }
                } else {
                    let tail = gate.finish(suppressFlush: false)
                    _ = emitSegments(splitter.push(tail) + splitter.finish())
                }

                let finalEvent = OpenAIFormat.encodeSSEChunk(
                    id: completionID,
                    created: created,
                    model: modelName,
                    finishReason: finishReason,
                    usage: OpenAIFormat.Usage(
                        prompt_tokens: m.promptTokens,
                        completion_tokens: m.generatedTokens,
                        total_tokens: m.promptTokens + m.generatedTokens,
                        cached_tokens: m.cachedPromptTokens
                    ),
                    timings: OpenAIFormat.Timings(
                        tok_per_sec: OpenAIFormat.round2(m.decodeTokPerSec),
                        prompt_tok_per_sec: OpenAIFormat.round2(m.promptTokPerSec),
                        ttft_ms: OpenAIFormat.round2(m.ttftMs),
                        dirty_memory_bytes: m.dirtyMemoryBytes,
                        rss_memory_bytes: m.rssMemoryBytes,
                        draft_n: m.draftedTokens > 0 ? m.draftedTokens : nil,
                        draft_n_accepted: m.draftedTokens > 0 ? m.acceptedDraftTokens : nil
                    )
                )
                _ = writeAll(fd: fd, data: Data(finalEvent.utf8))
                _ = writeAll(fd: fd, data: Data(OpenAIFormat.sseDone.utf8))
                if let det = detectedLoop {
                    log.logEvent(route: "POST /v1/chat/completions", status: 200, detail: "loop stopped (\(det.channel.rawValue))")
                } else {
                    logRequest(route: "POST /v1/chat/completions", stream: true, status: 200, metrics: m, toolCalls: emittedToolCalls, log: log)
                }
            } catch is ServeEngine.ClientCancelledError {
                log.logEvent(route: "POST /v1/chat/completions", status: 499, detail: "client disconnected")
            } catch {
                let errChunk = "data: \(String(data: OpenAIFormat.encodeError(message: "\(error)", type: "server_error"), encoding: .utf8) ?? "{}")\n\n"
                _ = writeAll(fd: fd, data: Data(errChunk.utf8))
                _ = writeAll(fd: fd, data: Data(OpenAIFormat.sseDone.utf8))
                log.logEvent(route: "POST /v1/chat/completions", status: 500, detail: "\(error)")
            }
            return
        }

        do {
            var nonStreamGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: false)
            var nonStreamSplitter = OpenAIFormat.ReasoningStreamSplitter()
            let nonStreamLoopDetector: GenerationLoopDetector? = (ignoreEOS || (minTokens ?? 0) > 0) ? nil : GenerationLoopDetector()
            let clientStillConnected = ServeSocket.keepAliveCheck(fd)
            let result = try engine.generate(
                messages: llmMessages,
                maxTokens: maxTokens,
                temperature: temp,
                seed: seed,
                extraStops: extraStops,
                ignoreEOS: ignoreEOS,
                minTokens: minTokens,
                tools: usesNativeTools ? toolDefs : [],
                toolChoice: chatReq.toolChoice,
                reasoningEffort: chatReq.reasoningEffort,
                promptOnly: chatReq.promptOnly == true,
                diffusionOptions: diffusionOpts,
                isCancelled: { ServeSocket.peerHasClosed(fd) }
            ) { chunk in
                if let detector = nonStreamLoopDetector {
                    let ready = nonStreamGate.push(chunk)
                    if !ready.isEmpty {
                        for seg in nonStreamSplitter.push(ready) {
                            if let r = seg.reasoning, detector.push(channel: .thinking, text: r) != nil {
                                return false
                            }
                            if let c = seg.content, detector.push(channel: .answer, text: c) != nil {
                                return false
                            }
                        }
                    }
                }
                return clientStillConnected()
            }

            let rawSplit = OpenAIFormat.splitReasoningAndAnswer(result.text)
            let parsed: (content: String, toolCalls: [ParsedToolCall]) = hasTools
                ? ServeToolCodec.parseClientToolCalls(
                    from: result.text,
                    allowedToolNames: allowedTools,
                    toolDefinitions: toolDefs,
                    idPrefix: "call_"
                )
                : (ServeToolCodec.stripFramingTokens(from: rawSplit.answer).trimmingCharacters(in: .whitespacesAndNewlines), [])
            let body = OpenAIFormat.encodeCompletion(
                id: completionID,
                created: created,
                model: modelName,
                content: parsed.content,
                reasoningContent: rawSplit.reasoning,
                metrics: result.metrics,
                toolCalls: parsed.toolCalls
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body, allowCrossOrigin: true)
            logRequest(route: "POST /v1/chat/completions", stream: false, status: 200, metrics: result.metrics, toolCalls: parsed.toolCalls.count, log: log)
        } catch is ServeEngine.ClientCancelledError {
            log.logEvent(route: "POST /v1/chat/completions", status: 499, detail: "client disconnected")
        } catch {
            let body = OpenAIFormat.encodeError(message: "\(error)", type: "server_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body, allowCrossOrigin: true)
            log.logEvent(route: "POST /v1/chat/completions", status: 500, detail: "\(error)")
        }
    }

    private static func handleAnthropicMessages(
        fd: ServeSocket.Handle,
        req: HTTPRequest,
        engine: ServeEngine,
        allowModelSwap: Bool,
        quiet: Bool,
        palette: Palette,
        log: ServeLog
    ) {
        let msgReq: AnthropicFormat.MessagesRequest
        do {
            msgReq = try AnthropicFormat.parseMessagesRequest(req.body)
        } catch {
            let body = AnthropicFormat.encodeError(message: "Invalid JSON request body: \(error)")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/messages", status: 400, detail: "invalid JSON body")
            return
        }

        guard !msgReq.messages.isEmpty else {
            let body = AnthropicFormat.encodeError(message: "messages must not be empty.")
            sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/messages", status: 400, detail: "empty messages")
            return
        }

        do {
            try engine.ensureModel(requestedID: allowModelSwap ? msgReq.model : nil, quiet: quiet, palette: palette, log: log)
        } catch {
            let body = AnthropicFormat.encodeError(message: "Could not switch model: \(error)", type: "api_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body)
            log.logEvent(route: "POST /v1/messages", status: 500, detail: "model switch failed")
            return
        }

        let snap = engine.currentSnapshot()
        let usesNativeTools = ServeToolCodec.usesNativeToolTemplate(for: snap.loaded.llm.chatFormat)
        let toolDefs: [ServeToolDefinition] = (msgReq.tools ?? []).map {
            ServeToolDefinition(name: $0.name, description: $0.description, parameters: $0.inputSchema)
        }
        let llmMessages = AnthropicFormat.toLLMMessages(msgReq, injectSystemTools: !usesNativeTools)
        let allowedTools: Set<String>? = msgReq.tools.map { Set($0.map(\.name)) }
        let hasTools = !(msgReq.tools?.isEmpty ?? true)
        let msgID = "msg_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
        let modelName = msgReq.model?.isEmpty == false ? msgReq.model! : snap.loaded.modelID
        let maxTokens = msgReq.requestedMaxTokens
        // Match OpenAI's default sampling temperature (0.6) when omitted so thinking models
        // such as Qwen3.5 4B do not loop in greedy hidden thinking on short prompts.
        let temp = msgReq.temperature ?? 0.6
        let extraStops = msgReq.stopSequences ?? []

        if msgReq.stream == true {
            guard writeSSEHeaders(fd: fd) else { return }
            guard writeAll(fd: fd, data: Data(AnthropicFormat.encodeMessageStart(id: msgID, model: modelName).utf8)) else { return }

            do {
                var gate = ToolCallStreamGate(
                    normalizeThinkingTags: true,
                    enableToolHoldback: hasTools,
                    allowedToolNames: allowedTools ?? []
                )
                var thinkFilter = ThinkStreamFilter(hideThink: true, palette: Palette(enabled: false))
                var loopSplitter = OpenAIFormat.ReasoningStreamSplitter()
                let loopDetector = GenerationLoopDetector()
                var openedTextBlock = false
                let clientStillConnected = ServeSocket.keepAliveCheck(fd)
                if !hasTools {
                    guard writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStart(index: 0).utf8)) else { return }
                    openedTextBlock = true
                }

                let result = try engine.generate(
                    messages: llmMessages,
                    maxTokens: maxTokens,
                    temperature: temp,
                    seed: 0,
                    extraStops: extraStops,
                    tools: usesNativeTools ? toolDefs : [],
                    toolChoice: msgReq.toolChoice,
                    reasoningEffort: msgReq.reasoningEffort,
                    isCancelled: { ServeSocket.peerHasClosed(fd) }
                ) { chunk in
                    let gated = gate.push(chunk)
                    guard !gated.isEmpty else { return clientStillConnected() }
                    for seg in loopSplitter.push(gated) {
                        if let r = seg.reasoning, loopDetector.push(channel: .thinking, text: r) != nil {
                            return false
                        }
                        if let c = seg.content, loopDetector.push(channel: .answer, text: c) != nil {
                            return false
                        }
                    }
                    let visible = thinkFilter.push(gated)
                    guard !visible.isEmpty else { return clientStillConnected() }
                    if !openedTextBlock {
                        openedTextBlock = true
                        if !writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStart(index: 0).utf8)) {
                            return false
                        }
                    }
                    let event = AnthropicFormat.encodeTextDelta(visible, index: 0)
                    return writeAll(fd: fd, data: Data(event.utf8))
                }
                let m = result.metrics
                let detectedLoop = loopDetector.detection
                var stopReasonOverride: String? = detectedLoop != nil ? "end_turn" : nil
                var emittedToolCalls = 0

                if detectedLoop != nil {
                    _ = gate.finish(suppressFlush: true)
                    _ = thinkFilter.finish()
                    if openedTextBlock {
                        _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStop(index: 0).utf8))
                    }
                } else if hasTools {
                    let parsed = ServeToolCodec.parseClientToolCalls(
                        from: result.text,
                        allowedToolNames: allowedTools,
                        toolDefinitions: toolDefs,
                        idPrefix: "toolu_"
                    )
                    var blockIdx = 0
                    if parsed.toolCalls.isEmpty {
                        let tail = thinkFilter.push(gate.finish(suppressFlush: false)) + thinkFilter.finish()
                        if !openedTextBlock {
                            openedTextBlock = true
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStart(index: 0).utf8))
                        }
                        if !tail.isEmpty {
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeTextDelta(tail, index: 0).utf8))
                        }
                        _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStop(index: 0).utf8))
                        blockIdx = 1
                    } else {
                        _ = gate.finish(suppressFlush: true)
                        _ = thinkFilter.finish()
                        if !openedTextBlock {
                            let preToolText = ServeToolCodec.stripFramingTokens(
                                from: ThinkStreamFilter.stripThinkBlocks(parsed.content)
                            ).trimmingCharacters(in: .whitespacesAndNewlines)
                            if !preToolText.isEmpty {
                                openedTextBlock = true
                                _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStart(index: 0).utf8))
                                _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeTextDelta(preToolText, index: 0).utf8))
                            }
                        }
                        if openedTextBlock {
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStop(index: 0).utf8))
                            blockIdx = 1
                        }
                        stopReasonOverride = "tool_use"
                        emittedToolCalls = parsed.toolCalls.count
                        for tc in parsed.toolCalls {
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeToolUseBlockStart(index: blockIdx, id: tc.id, name: tc.name).utf8))
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeInputJSONDelta(tc.argumentsJSONString, index: blockIdx).utf8))
                            _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStop(index: blockIdx).utf8))
                            blockIdx += 1
                        }
                    }
                } else {
                    let tail = thinkFilter.push(gate.finish(suppressFlush: false)) + thinkFilter.finish()
                    if !tail.isEmpty {
                        _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeTextDelta(tail, index: 0).utf8))
                    }
                    _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeContentBlockStop(index: 0).utf8))
                }

                _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeMessageDelta(
                    stopped: m.stopped,
                    inputTokens: m.promptTokens,
                    outputTokens: m.generatedTokens,
                    stopReasonOverride: stopReasonOverride,
                    stopSequence: m.matchedStopSequence
                ).utf8))
                _ = writeAll(fd: fd, data: Data(AnthropicFormat.encodeMessageStop().utf8))
                logRequest(route: "POST /v1/messages", stream: true, status: 200, metrics: m, toolCalls: emittedToolCalls, log: log)
            } catch is ServeEngine.ClientCancelledError {
                log.logEvent(route: "POST /v1/messages", status: 499, detail: "client disconnected")
            } catch {
                let errData = AnthropicFormat.encodeError(message: "\(error)", type: "api_error")
                let ev = "event: error\ndata: \(String(data: errData, encoding: .utf8) ?? "{}")\n\n"
                _ = writeAll(fd: fd, data: Data(ev.utf8))
                log.logEvent(route: "POST /v1/messages", status: 500, detail: "\(error)")
            }
            return
        }

        do {
            let result = try engine.generate(
                messages: llmMessages,
                maxTokens: maxTokens,
                temperature: temp,
                seed: 0,
                extraStops: extraStops,
                tools: usesNativeTools ? toolDefs : [],
                toolChoice: msgReq.toolChoice,
                reasoningEffort: msgReq.reasoningEffort,
                isCancelled: { ServeSocket.peerHasClosed(fd) }
            ) { [clientStillConnected = ServeSocket.keepAliveCheck(fd)] _ in clientStillConnected() }

            let parsed: (content: String, toolCalls: [ParsedToolCall]) = hasTools
                ? ServeToolCodec.parseClientToolCalls(
                    from: result.text,
                    allowedToolNames: allowedTools,
                    toolDefinitions: toolDefs,
                    idPrefix: "toolu_"
                )
                : (result.text, [])
            // The streaming path hides thinking, and Messages has no place for it in a text block:
            // a client such as Claude Code would show the raw <think> tags as the answer.
            let body = AnthropicFormat.encodeMessage(
                id: msgID,
                model: modelName,
                content: ServeToolCodec.stripFramingTokens(from: ThinkStreamFilter.stripThinkBlocks(parsed.content)).trimmingCharacters(in: .whitespacesAndNewlines),
                metrics: result.metrics,
                toolCalls: parsed.toolCalls
            )
            sendResponse(fd: fd, status: "200 OK", contentType: "application/json", body: body, allowCrossOrigin: true)
            logRequest(route: "POST /v1/messages", stream: false, status: 200, metrics: result.metrics, toolCalls: parsed.toolCalls.count, log: log)
        } catch is ServeEngine.ClientCancelledError {
            log.logEvent(route: "POST /v1/messages", status: 499, detail: "client disconnected")
        } catch {
            let body = AnthropicFormat.encodeError(message: "\(error)", type: "api_error")
            sendResponse(fd: fd, status: "500 Internal Server Error", contentType: "application/json", body: body, allowCrossOrigin: true)
            log.logEvent(route: "POST /v1/messages", status: 500, detail: "\(error)")
        }
    }

    private static func writeSSEHeaders(fd: ServeSocket.Handle) -> Bool {
        let headers = """
        HTTP/1.1 200 OK\r
        Content-Type: text/event-stream; charset=utf-8\r
        Cache-Control: no-cache\r
        Connection: close\r
        Access-Control-Allow-Origin: *\r
        Access-Control-Allow-Headers: *\r
        Access-Control-Allow-Methods: GET, POST, OPTIONS\r
        \r

        """
        return writeAll(fd: fd, data: Data(headers.utf8))
    }

    /// Headers for a newline-delimited JSON stream, the format Ollama's pull uses. No CORS header: only this
    /// server's own page and non-browser clients may pull.
    private static func writeNDJSONHeaders(fd: ServeSocket.Handle) -> Bool {
        let headers = """
        HTTP/1.1 200 OK\r
        Content-Type: application/x-ndjson\r
        Cache-Control: no-cache\r
        X-Content-Type-Options: nosniff\r
        X-Desert-Ant-Server: 1\r
        Connection: close\r
        \r

        """
        return writeAll(fd: fd, data: Data(headers.utf8))
    }

    /// Largest request body accepted: a 50MB upload plus multipart framing.
    static let maxRequestBodyBytes = 64 * 1024 * 1024

    private static func readHTTPRequest(fd: ServeSocket.Handle) -> HTTPRequest? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 8192)
        let separator = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>? = nil
        let headerDeadline = Date().addingTimeInterval(30)

        while headerEnd == nil {
            if Date() > headerDeadline { return nil }
            let n = ServeSocket.recvBytes(fd, into: &chunk)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            if buffer.count > 1_048_576 { return nil }
            headerEnd = buffer.range(of: separator)
        }

        guard let range = headerEnd,
              let headerText = String(data: buffer[..<range.lowerBound], encoding: .utf8) else {
            return nil
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0])
        let path = String(parts[1])

        var headers: [String: String] = [:]
        let singleValueHeaders: Set<String> = ["host", "origin", "content-length", "sec-fetch-site", "tailscale-user-login"]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if singleValueHeaders.contains(key), headers[key] != nil {
                let msg = OpenAIFormat.encodeError(message: "Duplicate \(key) header.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: msg)
                return nil
            }
            headers[key] = val
        }

        if headers["transfer-encoding"] != nil {
            if headers["content-length"] != nil {
                let msg = OpenAIFormat.encodeError(message: "Conflicting Transfer-Encoding and Content-Length headers.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: msg)
            } else {
                let msg = OpenAIFormat.encodeError(message: "Transfer-Encoding is not supported; send a Content-Length header.")
                sendResponse(fd: fd, status: "501 Not Implemented", contentType: "application/json", body: msg)
            }
            return nil
        }

        var body = Data(buffer[range.upperBound...])
        if let lenStr = headers["content-length"] {
            guard let expected = Int(lenStr), expected >= 0 else {
                let msg = OpenAIFormat.encodeError(message: "Invalid Content-Length header.")
                sendResponse(fd: fd, status: "400 Bad Request", contentType: "application/json", body: msg)
                return nil
            }
            if expected > maxRequestBodyBytes {
                let msg = OpenAIFormat.encodeError(message: "Request body exceeds the 64MB limit.")
                sendResponse(fd: fd, status: "413 Payload Too Large", contentType: "application/json", body: msg)
                return nil
            }
            if let expect = headers["expect"], expect.lowercased() == "100-continue", body.count < expected {
                guard writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)) else { return nil }
            }
            let bodyDeadline = Date().addingTimeInterval(120)
            while body.count < expected {
                if Date() > bodyDeadline { return nil }
                let n = ServeSocket.recvBytes(fd, into: &chunk)
                if n <= 0 { return nil }
                body.append(chunk, count: n)
            }
            if body.count > expected {
                body = body.prefix(expected)
            }
        }

        return HTTPRequest(method: method, path: path, headers: headers, body: body)
    }

    private static func sendResponse(
        fd: ServeSocket.Handle,
        status: String,
        contentType: String,
        body: Data,
        cacheControl: String? = nil,
        extraHeaders: [String] = [],
        allowCrossOrigin: Bool = false
    ) {
        let cacheHeader = cacheControl.map { "Cache-Control: \($0)\r\n" } ?? ""
        let hasCSP = extraHeaders.contains { $0.lowercased().hasPrefix("content-security-policy:") }
        let frameHeader = hasCSP ? "" : "X-Frame-Options: DENY\r\nContent-Security-Policy: frame-ancestors 'none'\r\n"
        let corsHeaders = allowCrossOrigin
            ? "Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
            : ""
        let extra = extraHeaders.map { $0 + "\r\n" }.joined()
        let head = """
        HTTP/1.1 \(status)\r
        Content-Type: \(contentType)\r
        Content-Length: \(body.count)\r
        X-Content-Type-Options: nosniff\r
        X-Desert-Ant-Server: 1\r
        \(frameHeader)\(extra)\(cacheHeader)Connection: close\r
        \(corsHeaders)\r

        """
        _ = writeAll(fd: fd, data: Data(head.utf8))
        if !body.isEmpty {
            _ = writeAll(fd: fd, data: body)
        }
    }

    /// Decodes a query parameter (`+` -> space, rejects `%00` and malformed percent sequences).
    private static func queryParam(_ name: String, in rawPath: String) -> String? {
        guard let qIdx = rawPath.firstIndex(of: "?") else { return nil }
        let rawQuery = rawPath[rawPath.index(after: qIdx)...]
        for pair in rawQuery.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2, kv[0] == name else { continue }
            let plusFixed = String(kv[1]).replacingOccurrences(of: "+", with: "%20")
            guard let decoded = plusFixed.removingPercentEncoding else { return nil }
            if decoded.unicodeScalars.contains(where: { $0.value == 0 }) { return nil }
            return decoded
        }
        return nil
    }

    private static func writeAll(fd: ServeSocket.Handle, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = ServeSocket.sendBytes(fd, base: base.advanced(by: sent), count: raw.count - sent)
                if n <= 0 { return false }
                sent += n
            }
            return true
        }
    }

    private static func encodePermissionsState(workspace: WorkspaceScope?, canConfigure: Bool) -> Data {
        struct RuleDTO: Encodable {
            let kind: String
            let pattern: String
            let display: String
        }
        struct PermsResp: Encodable {
            let canConfigure: Bool
            let workspaceActive: Bool
            let workspaceName: String?
            let workspaceWritable: Bool
            let autoEdit: Bool
            let alwaysAllowWeb: Bool
            let rules: [RuleDTO]
            let protectedPaths: [String]
            let builtInProtected: [String]
        }
        let globalPerms = PermissionStore.loadGlobal()
        let projectPerms = workspace.map { PermissionStore.loadProject(in: $0) } ?? PermissionStore.ProjectSettings()
        let effectiveAutoEdit = (workspace?.writable == true) && projectPerms.autoEdit
        let effectiveAlwaysWeb = globalPerms.alwaysAllowWeb || projectPerms.allowWeb
        let resp = PermsResp(
            canConfigure: canConfigure,
            workspaceActive: workspace != nil,
            workspaceName: workspace?.displayName,
            workspaceWritable: workspace?.writable ?? false,
            autoEdit: effectiveAutoEdit,
            alwaysAllowWeb: effectiveAlwaysWeb,
            rules: projectPerms.rules.map {
                RuleDTO(kind: $0.kind.rawValue, pattern: $0.pattern, display: $0.displayString)
            },
            protectedPaths: projectPerms.protectedPaths,
            builtInProtected: ProtectedPaths.builtInRules.map(\.pattern)
        )
        return OpenAIFormat.encodeJSON(resp)
    }
}
