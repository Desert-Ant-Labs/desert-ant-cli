import Foundation
import LLM
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Generic JSON Value for Tool Schemas & Arguments

enum ToolJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case rawNumber(String)
    case bool(Bool)
    case object([String: ToolJSONValue])
    case array([ToolJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let n = try? c.decode(Double.self) {
            self = .number(n)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([ToolJSONValue].self) {
            self = .array(a)
        } else if let o = try? c.decode([String: ToolJSONValue].self) {
            self = .object(o)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n):
            if n.rounded() == n && abs(n) < 9e15 {
                try c.encode(Int64(n))
            } else {
                try c.encode(n)
            }
        case .rawNumber(let s):
            if let d = Double(s) {
                try c.encode(d)
            } else {
                try c.encode(s)
            }
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }

    func toCompactJSONString(keyOrder: [String] = []) -> String {
        switch self {
        case .null:
            return "null"
        case .bool(let b):
            return b ? "true" : "false"
        case .rawNumber(let s):
            return s
        case .number(let n):
            if n.isFinite && n.rounded() == n && abs(n) < 9e15 {
                return String(Int64(n))
            }
            return String(n)
        case .string(let s):
            let enc = JSONEncoder()
            enc.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? enc.encode(s), let out = String(data: data, encoding: .utf8) else {
                return "\"\""
            }
            return out
        case .array(let arr):
            return "[" + arr.map { $0.toCompactJSONString() }.joined(separator: ",") + "]"
        case .object(let dict):
            let orderedKeys = Self.orderedKeys(for: dict, preference: keyOrder)
            let pairs = orderedKeys.map { k -> String in
                ToolJSONValue.string(k).toCompactJSONString() + ":" + dict[k]!.toCompactJSONString()
            }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    func toJinjaValue(keyOrder: [String] = []) -> LLMJinjaValue {
        switch self {
        case .null: return .null
        case .bool(let b): return .bool(b)
        case .number(let n):
            if n.isFinite && n.rounded() == n && abs(n) < 9e15 {
                return .int(Int(n))
            }
            return .double(n)
        case .rawNumber(let s):
            if let d = Double(s) {
                return .double(d)
            }
            return .string(s)
        case .string(let s): return .string(s)
        case .array(let arr): return .array(arr.map { $0.toJinjaValue() })
        case .object(let dict):
            return .object(Self.orderedKeys(for: dict, preference: keyOrder).map { ($0, dict[$0]!.toJinjaValue()) })
        }
    }

    private static func orderedKeys(for dict: [String: ToolJSONValue], preference: [String]) -> [String] {
        guard !preference.isEmpty else { return dict.keys.sorted() }
        var seen: Set<String> = []
        var out: [String] = []
        out.reserveCapacity(dict.count)
        for k in preference where dict[k] != nil && seen.insert(k).inserted {
            out.append(k)
        }
        if out.count < dict.count {
            for k in dict.keys.sorted() where seen.insert(k).inserted {
                out.append(k)
            }
        }
        return out
    }

    /// Parses raw JSON bytes while preserving exact float lexemes such as `1.0` so tool schemas
    /// serialize identically to upstream templates.
    static func parsePreservingNumbers(_ data: Data) -> ToolJSONValue? {
        var parser = RawJSONParser(Array(data))
        guard let value = parser.parseValue() else { return nil }
        parser.skipWS()
        return parser.atEnd ? value : nil
    }

    /// Extracts top-level JSON object keys in their exact source order so re-rendered tool calls
    /// stay token-identical to what the model generated and preserve the KV prefix cache.
    static func parseOrderedTopLevelKeys(_ data: Data) -> [String] {
        var parser = RawJSONParser(Array(data))
        return parser.parseTopLevelObjectKeys() ?? []
    }
}

private struct RawJSONParser {
    private let bytes: [UInt8]
    private var i: Int = 0

    init(_ bytes: [UInt8]) { self.bytes = bytes }
    var atEnd: Bool { i >= bytes.count }

    mutating func skipWS() {
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { i += 1 } else { break }
        }
    }

    mutating func parseValue() -> ToolJSONValue? {
        skipWS()
        guard i < bytes.count else { return nil }
        switch bytes[i] {
        case 0x7B: return parseObject()
        case 0x5B: return parseArray()
        case 0x22: return parseString().map { .string($0) }
        case 0x74: return consume("true") ? .bool(true) : nil
        case 0x66: return consume("false") ? .bool(false) : nil
        case 0x6E: return consume("null") ? .null : nil
        default: return parseNumber()
        }
    }

    private mutating func consume(_ lit: StaticString) -> Bool {
        let target = Array(lit.description.utf8)
        guard i + target.count <= bytes.count else { return false }
        for k in 0..<target.count where bytes[i + k] != target[k] { return false }
        i += target.count
        return true
    }

    private mutating func parseString() -> String? {
        guard i < bytes.count, bytes[i] == 0x22 else { return nil }
        let start = i
        i += 1
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x5C {
                i += 2
            } else if b == 0x22 {
                i += 1
                let slice = Data(bytes[start..<i])
                return try? JSONDecoder().decode(String.self, from: slice)
            } else {
                i += 1
            }
        }
        return nil
    }

    private mutating func parseNumber() -> ToolJSONValue? {
        let start = i
        if i < bytes.count && bytes[i] == 0x2D { i += 1 }
        let digStart = i
        while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
        guard i > digStart else { return nil }
        var isFloat = false
        if i < bytes.count && bytes[i] == 0x2E {
            isFloat = true
            i += 1
            let fracStart = i
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            guard i > fracStart else { return nil }
        }
        if i < bytes.count && (bytes[i] == 0x65 || bytes[i] == 0x45) {
            isFloat = true
            i += 1
            if i < bytes.count && (bytes[i] == 0x2B || bytes[i] == 0x2D) { i += 1 }
            let expStart = i
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            guard i > expStart else { return nil }
        }
        guard let lex = String(bytes: bytes[start..<i], encoding: .utf8),
              let d = Double(lex) else { return nil }
        if isFloat {
            return .rawNumber(lex)
        }
        return .number(d)
    }

    private mutating func parseArray() -> ToolJSONValue? {
        i += 1 // [
        skipWS()
        var out: [ToolJSONValue] = []
        if i < bytes.count && bytes[i] == 0x5D { i += 1; return .array(out) }
        while i < bytes.count {
            guard let v = parseValue() else { return nil }
            out.append(v)
            skipWS()
            guard i < bytes.count else { return nil }
            if bytes[i] == 0x5D { i += 1; return .array(out) }
            guard bytes[i] == 0x2C else { return nil }
            i += 1
        }
        return nil
    }

    private mutating func parseObject() -> ToolJSONValue? {
        i += 1 // {
        skipWS()
        var out: [String: ToolJSONValue] = [:]
        if i < bytes.count && bytes[i] == 0x7D { i += 1; return .object(out) }
        while i < bytes.count {
            skipWS()
            guard let key = parseString() else { return nil }
            skipWS()
            guard i < bytes.count && bytes[i] == 0x3A else { return nil }
            i += 1
            guard let val = parseValue() else { return nil }
            out[key] = val
            skipWS()
            guard i < bytes.count else { return nil }
            if bytes[i] == 0x7D { i += 1; return .object(out) }
            guard bytes[i] == 0x2C else { return nil }
            i += 1
        }
        return nil
    }

    mutating func parseTopLevelObjectKeys() -> [String]? {
        skipWS()
        guard i < bytes.count, bytes[i] == 0x7B else { return nil }
        i += 1
        skipWS()
        var keys: [String] = []
        if i < bytes.count && bytes[i] == 0x7D { i += 1; return keys }
        while i < bytes.count {
            skipWS()
            guard let key = parseString() else { return nil }
            keys.append(key)
            skipWS()
            guard i < bytes.count && bytes[i] == 0x3A else { return nil }
            i += 1
            guard parseValue() != nil else { return nil }
            skipWS()
            guard i < bytes.count else { return nil }
            if bytes[i] == 0x7D { i += 1; return keys }
            guard bytes[i] == 0x2C else { return nil }
            i += 1
        }
        return nil
    }
}

// MARK: - Unified Tool Definition & Parsed Tool Call

struct ServeToolDefinition: Equatable, Sendable {
    let name: String
    let description: String?
    let parameters: ToolJSONValue?
}

struct ParsedToolCall: Equatable, Sendable {
    let id: String
    let name: String
    let arguments: ToolJSONValue
    let argumentOrder: [String]

    init(id: String, name: String, arguments: ToolJSONValue, argumentOrder: [String] = []) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.argumentOrder = argumentOrder
    }

    static func == (lhs: ParsedToolCall, rhs: ParsedToolCall) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.arguments == rhs.arguments
    }

    var argumentsJSONString: String {
        arguments.toCompactJSONString(keyOrder: argumentOrder)
    }

    /// Accepts argument names other coding tools use (`file_path`/`filePath`/`filename`, `cmd`,
    /// `text`/`file_content`, `pattern`) while preserving parameter order.
    func withStandardPathArgument() -> ParsedToolCall {
        guard case .object(var fields) = arguments else { return self }
        var order = argumentOrder
        var changed = false
        func remap(_ target: String, from aliases: [String]) {
            guard fields[target] == nil, let key = aliases.first(where: { fields[$0] != nil }) else { return }
            fields[target] = fields.removeValue(forKey: key)
            order = order.map { $0 == key ? target : $0 }
            changed = true
        }
        if name.hasPrefix("workspace_"), name.hasSuffix("_file") {
            remap("path", from: ["file_path", "filePath", "filename", "file"])
        }
        if name == "workspace_write_file" {
            remap("content", from: ["contents", "text", "file_content", "body", "data"])
        } else if name == "workspace_edit_file" {
            remap("old_text", from: ["old_string", "oldText", "oldString", "search", "find"])
            remap("new_text", from: ["new_string", "newText", "newString", "replace", "replacement"])
            if case .array(var edits) = fields["edits"] {
                var editsChanged = false
                for i in edits.indices {
                    if case .object(var item) = edits[i] {
                        if item["old_text"] == nil {
                            for alias in ["old_string", "oldText", "oldString", "search", "find"] {
                                if let v = item.removeValue(forKey: alias) {
                                    item["old_text"] = v
                                    editsChanged = true
                                    break
                                }
                            }
                        }
                        if item["new_text"] == nil {
                            for alias in ["new_string", "newText", "newString", "replace", "replacement"] {
                                if let v = item.removeValue(forKey: alias) {
                                    item["new_text"] = v
                                    editsChanged = true
                                    break
                                }
                            }
                        }
                        if editsChanged { edits[i] = .object(item) }
                    }
                }
                if editsChanged {
                    fields["edits"] = .array(edits)
                    changed = true
                }
            }
        } else if name == "workspace_read_file" {
            remap("offset", from: ["start_line", "startLine", "from_line", "line"])
            remap("limit", from: ["max_lines", "maxLines", "num_lines", "lines", "count"])
        } else if name == "workspace_list_files" {
            remap("subdir", from: ["path", "dir", "directory", "folder"])
        } else if name == WorkspaceRunner.toolName {
            remap("command", from: ["cmd", "shell_command", "script"])
        } else if name == "workspace_search_files" {
            remap("query", from: ["pattern", "search", "text", "regex_pattern"])
            remap("subdir", from: ["dir", "directory", "folder"])
        }
        guard changed else { return self }
        return ParsedToolCall(id: id, name: name, arguments: .object(fields), argumentOrder: order)
    }
}

enum ServeToolCodec {
    private static let allowedToolsMarker = "allowed_tools:"
    private static let allowedAutoToolsMarker = "allowed_tools_auto:"

    /// The wire form of OpenAI's `allowed_tools` choice in `required` mode, kept as one string.
    static var textOnlyChoice: String { allowedToolsMarker }

    static func allowedToolsChoice(_ names: [String]) -> String {
        names.isEmpty ? "required" : allowedToolsMarker + names.joined(separator: ",")
    }

    /// The wire form of OpenAI's `allowed_tools` choice in `auto` mode with a non-empty subset of tools:
    /// keeps the full `tools` declaration in message 0 (preserving KV cache) while restricting tool
    /// calls to `names` and still allowing a plain final text reply.
    static func allowedAutoToolsChoice(_ names: [String]) -> String {
        names.isEmpty ? textOnlyChoice : allowedAutoToolsMarker + names.joined(separator: ",")
    }

    static func allowedTools(in toolChoice: String?) -> [String]? {
        guard let toolChoice, toolChoice.hasPrefix(allowedToolsMarker) else { return nil }
        return toolChoice.dropFirst(allowedToolsMarker.count).split(separator: ",").map(String.init)
    }

    static func allowedAutoTools(in toolChoice: String?) -> [String]? {
        guard let toolChoice, toolChoice.hasPrefix(allowedAutoToolsMarker) else { return nil }
        let names = toolChoice.dropFirst(allowedAutoToolsMarker.count).split(separator: ",").map(String.init)
        return names.isEmpty ? nil : names
    }

    /// The start of a tool call that every allowed tool shares, so the model can only continue with one of them.
    static func inklingCallStart(for names: [String]) -> String? {
        guard var start = names.first else { return "<|message_model|><|content_text|>" }
        if names.count == 1 { return "<|message_model|>\(start)<|content_invoke_tool_json|>" }
        for name in names.dropFirst() { start = start.commonPrefix(with: name) }
        // Stop at a whole word, so the model never has to finish half of one.
        guard let end = start.lastIndex(of: "_"), end > start.startIndex else { return nil }
        return "<|message_model|>\(start[..<end])"
    }

    /// The part of an Inkling reply the server wrote itself, which belongs at the front of the generated text.
    static func inklingPrefilledReply(in prompt: String) -> String? {
        guard let end = prompt.range(of: "<|end_message|>", options: .backwards) else { return nil }
        let tail = String(prompt[end.upperBound...])
        return tail.hasPrefix("<|message_model|>") ? tail : nil
    }

    /// The start of a Qwen tool call, after the model's own thoughts. The prompt before it is the one the
    /// model already read, so the server can reuse all of it.
    static func startingQwenCall(names: [String], messages: [LLMMessage], render: ([LLMMessage]) throws -> String) rethrows -> String? {
        var earlier = messages, thought = ""
        if let last = earlier.last, last.role == .assistant {
            thought = extractThinkingText(from: last.content)
            guard ThinkStreamFilter.stripThinkBlocks(last.content).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            earlier.removeLast()
        }
        // Empty `names` means `textOnlyChoice`: close thinking and let the model write a text reply
        // without mutating message 0 or stripping tools from the cached prefix.
        if names.isEmpty {
            var prompt = try render(earlier)
            if ThinkStreamFilter.promptPrefillsThink(prompt) {
                prompt += thought + (prompt.hasSuffix("\n") ? "\n</think>\n\n" : "</think>\n\n")
            }
            return prompt
        }
        guard var name = names.first else { return nil }
        for other in names.dropFirst() { name = name.commonPrefix(with: other) }
        if names.count > 1 {
            guard let end = name.lastIndex(of: "_"), end > name.startIndex else { return nil }
            name = String(name[..<end])
        }
        var prompt = try render(earlier)
        if ThinkStreamFilter.promptPrefillsThink(prompt) {
            prompt += thought + (prompt.hasSuffix("\n") ? "\n</think>\n\n" : "</think>\n\n")
        }
        return prompt + qwenCallOpening + name + (names.count == 1 ? ">\n" : "")
    }

    /// Starts a forced tool call or text-only reply for Muse Glimmer, Gemma 4, and Ministral 3
    /// without mutating message 0, preserving the KV prefix cache.
    static func startingNativeCall(
        chatFormat: LLMChatFormat,
        names: [String],
        messages: [LLMMessage],
        render: ([LLMMessage]) throws -> String
    ) rethrows -> String? {
        guard chatFormat == .museGlimmer || chatFormat == .gemma4 || chatFormat == .mistral else { return nil }
        var earlier = messages, thought = ""
        if let last = earlier.last, last.role == .assistant {
            thought = extractThinkingText(from: last.content)
            guard ThinkStreamFilter.stripThinkBlocks(last.content).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            earlier.removeLast()
        }
        let sharedName: String? = {
            guard var name = names.first else { return nil }
            for other in names.dropFirst() { name = name.commonPrefix(with: other) }
            if names.count > 1 {
                guard let end = name.lastIndex(of: "_"), end > name.startIndex else { return nil }
                name = String(name[..<end])
            }
            return name
        }()
        var prompt = try render(earlier)
        switch chatFormat {
        case .museGlimmer:
            if !thought.isEmpty {
                prompt += " to=self<|message|>\(thought)<|eom|><|start|>assistant"
            }
            if names.isEmpty {
                return prompt + " to=user<|message|>"
            }
            if names.count == 1, let single = names.first {
                return prompt + " to=\(single)<|message|><atem:function_calls>\n<atem:invoke name=\"\(single)\">\n"
            }
            guard let shared = sharedName else { return nil }
            return prompt + " to=\(shared)"
        case .gemma4:
            if !thought.isEmpty {
                if !prompt.hasSuffix("<|channel>thought\n") && !prompt.hasSuffix("<|channel>thought") {
                    prompt += "<|channel>thought\n"
                }
                prompt += thought + "<channel|>"
            } else if prompt.hasSuffix("<|channel>thought\n") || prompt.hasSuffix("<|channel>thought") {
                prompt += "<channel|>"
            }
            if names.isEmpty { return prompt }
            if names.count == 1, let single = names.first {
                return prompt + "<|tool_call>call:\(single){"
            }
            guard let shared = sharedName else { return nil }
            return prompt + "<|tool_call>call:\(shared)"
        case .mistral:
            if names.isEmpty { return prompt }
            if names.count == 1, let single = names.first {
                return prompt + "[TOOL_CALLS]\(single)[ARGS]{"
            }
            return prompt + "[TOOL_CALLS]"
        default:
            return nil
        }
    }

    private static let qwenCallOpening = "<tool_call>\n<function="

    /// The part of a reply that the prompt already contains: an open thought, or the start of a tool call.
    static func startedReply(in prompt: String, chatFormat: LLMChatFormat) -> String? {
        if chatFormat == .inkling { return inklingPrefilledReply(in: prompt) }
        if let tag = ThinkStreamFilter.prefilledThinkOpenTag(prompt) { return tag }
        if chatFormat == .qwen4 || chatFormat == .chatML,
           let start = prompt.range(of: qwenCallOpening, options: .backwards) {
            let tail = String(prompt[start.lowerBound...])
            return tail.contains("</function>") || tail.contains("<|im_end|>") ? nil : tail
        }
        if chatFormat == .museGlimmer,
           let start = prompt.range(of: "<|start|>assistant to=", options: .backwards) {
            let tail = String(prompt[start.upperBound...])
            guard !tail.contains("<|eot|>") && !tail.contains("<|eom|>") else { return nil }
            if tail == "user<|message|>" { return nil }
            return " to=" + tail
        }
        if chatFormat == .gemma4,
           let start = prompt.range(of: "<|tool_call>call:", options: .backwards) {
            let tail = String(prompt[start.lowerBound...])
            return tail.contains("<tool_call|>") || tail.contains("<turn|>") ? nil : tail
        }
        if chatFormat == .mistral,
           let start = prompt.range(of: "[TOOL_CALLS]", options: .backwards) {
            let tail = String(prompt[start.lowerBound...])
            return tail.contains("</s>") ? nil : tail
        }
        return nil
    }

    /// Prepends compact tool definitions and `<tool_call>` instructions into the system prompt
    /// so `ServeEngine`'s prefix snapshot caches the tool schema across multi-turn agent loops.
    static func injectTools(
        into messages: [LLMMessage],
        tools: [ServeToolDefinition],
        toolChoice: String? = nil
    ) -> [LLMMessage] {
        guard !tools.isEmpty else { return messages }
        if toolChoice == "none" { return messages }
        let toolChoice = allowedAutoTools(in: toolChoice) != nil
            ? "auto"
            : (allowedTools(in: toolChoice).map { $0.isEmpty ? "auto" : "required" } ?? toolChoice)

        var block = """
        # Tools
        Call tools with `<tool_call>{"name":"<tool>","arguments":{...}}</tool_call>`. Inspect each `<tool_response>` before replying. Only call tools when needed; answer general writing, coding, and Q&A directly. Never retry a tool that returned `"retryable": false`.
        """
        for tool in tools {
            var entry: [String: ToolJSONValue] = ["name": .string(tool.name)]
            if let desc = tool.description, !desc.isEmpty {
                entry["description"] = .string(desc)
            }
            if let params = tool.parameters {
                entry["parameters"] = params
            }
            block += "\n" + ToolJSONValue.object(entry).toCompactJSONString()
        }
        if let choice = toolChoice, choice == "required" || choice == "any" {
            block += "\n\nYou MUST call at least one tool in your next response."
        } else if let choice = toolChoice, choice != "auto" && !choice.isEmpty {
            block += "\n\nYou MUST call the tool named \"\(choice)\" in your next response."
        }

        var updated = messages
        if let first = updated.first, first.role == .system {
            updated[0] = .system(first.content + "\n\n" + block)
        } else {
            updated.insert(.system(block), at: 0)
        }
        return updated
    }

    static func usesNativeToolTemplate(for chatFormat: LLMChatFormat) -> Bool {
        switch chatFormat {
        case .inkling, .gemma4, .qwen4, .chatML, .mistral, .museGlimmer:
            return true
        case .harmony, .phi4, .plain:
            return false
        }
    }

    /// Renders a chat prompt with native tool declarations, multi-turn tool calls, and tool responses
    /// for families whose upstream Jinja template defines a native tool format (Inkling, Gemma 4 /
    /// DiffusionGemma, Qwen4, Qwen3.5, Ministral 3, and Muse Glimmer 1.5).
    static func renderNativePrompt(
        chatFormat: LLMChatFormat,
        template: LLMChatTemplate? = nil,
        messages: [LLMMessage],
        tools: [ServeToolDefinition] = [],
        toolChoice: String? = nil,
        thinking: Bool? = nil,
        reasoningEffort: String? = nil,
        addGenerationPrompt: Bool = true,
        systemPrefixOnly: Bool = false
    ) throws -> String {
        if chatFormat == .inkling {
            return renderInklingPrompt(
                messages: messages,
                tools: tools,
                toolChoice: toolChoice,
                thinking: thinking,
                reasoningEffort: reasoningEffort,
                addGenerationPrompt: addGenerationPrompt,
                systemPrefixOnly: systemPrefixOnly
            )
        }

        let includeTools = !tools.isEmpty && toolChoice != "none"
        if includeTools, addGenerationPrompt, !systemPrefixOnly,
           let names = allowedTools(in: toolChoice) {
            if chatFormat == .qwen4 || chatFormat == .chatML,
               let started = try startingQwenCall(names: names, messages: messages, render: {
                   try renderNativePrompt(chatFormat: chatFormat, template: template, messages: $0, tools: tools, toolChoice: "auto",
                                          thinking: thinking, reasoningEffort: reasoningEffort)
               }) {
                return started
            }
            if let started = try startingNativeCall(chatFormat: chatFormat, names: names, messages: messages, render: {
                try renderNativePrompt(chatFormat: chatFormat, template: template, messages: $0, tools: tools, toolChoice: "auto",
                                       thinking: thinking, reasoningEffort: reasoningEffort)
            }) {
                return started
            }
        }
        // Formats handled by startingQwenCall/startingNativeCall render their system/history prefix with
        // toolChoice="auto", so non-generation prefix probes (restore points) must do the same.
        let usesPrefixAutoChoice = (!addGenerationPrompt || systemPrefixOnly)
            && (chatFormat == .qwen4 || chatFormat == .chatML || chatFormat == .museGlimmer
                || chatFormat == .gemma4 || chatFormat == .mistral)
        let toolChoice = (allowedAutoTools(in: toolChoice) != nil || (usesPrefixAutoChoice && allowedTools(in: toolChoice) != nil))
            ? "auto"
            : (allowedTools(in: toolChoice).map { $0.isEmpty ? "auto" : "required" } ?? toolChoice)
        let resolvedTemplate = template
            ?? LLMChatTemplate.bundled(for: chatFormat)
            ?? (chatFormat == .museGlimmer ? MuseGlimmerTemplateFallback.template : nil)

        var effectiveMessages = messages
        if includeTools, let choice = toolChoice, !choice.isEmpty, choice != "auto" {
            let directive: String
            if choice == "required" || choice == "any" {
                directive = "You MUST call at least one tool in your next response."
            } else {
                directive = "You MUST call the tool named \"\(choice)\" in your next response."
            }
            if let first = effectiveMessages.first, first.role == .system {
                let merged = first.content.isEmpty ? directive : "\(first.content)\n\n\(directive)"
                effectiveMessages[0] = .system(merged)
            } else {
                effectiveMessages.insert(.system(directive), at: 0)
            }
        }

        let jinjaTools: [LLMJinjaValue]? = includeTools ? tools.map { tool in
            let normalizedParams: ToolJSONValue?
            if let params = tool.parameters {
                if chatFormat == .gemma4 {
                    normalizedParams = normalizeSchemaForGemma4(params)
                } else {
                    normalizedParams = params
                }
            } else {
                normalizedParams = nil
            }
            var fnPairs: [(String, LLMJinjaValue)] = [
                ("description", .string(tool.description ?? "")),
                ("name", .string(tool.name)),
            ]
            if let normalizedParams {
                if case .object(let d) = normalizedParams, d.isEmpty, chatFormat == .gemma4 {
                    // Omit empty parameter schemas on Gemma 4 so declaration closes cleanly.
                } else {
                    fnPairs.append(("parameters", normalizedParams.toJinjaValue()))
                }
            }
            return .object([
                ("function", .object(fnPairs)),
                ("type", .string("function")),
            ])
        } : nil

        let (effectiveThinking, effectiveEffort) = resolveTemplateThinking(
            chatFormat: chatFormat,
            thinking: thinking,
            reasoningEffort: reasoningEffort
        )

        if let resolvedTemplate {
            if systemPrefixOnly {
                let leadingSystems = Array(effectiveMessages.prefix(while: { $0.role == .system }))
                if leadingSystems.isEmpty && !includeTools && chatFormat != .qwen4 && chatFormat != .museGlimmer {
                    return ""
                }
                if chatFormat == .chatML || chatFormat == .mistral {
                    // Qwen3.5 and Ministral 3 require a user turn (and Ministral emits [AVAILABLE_TOOLS]
                    // right before the first user [INST]); render with a sentinel and slice before it.
                    let sentinelMsgs = leadingSystems + [.user("__DAL_PREFIX_SENTINEL__")]
                    let jinjaMsgs = buildJinjaMessages(from: sentinelMsgs)
                    let markerText = chatFormat == .mistral ? "[INST]" : "<|im_start|>user\n"
                    if let full = try? resolvedTemplate.jinja.renderChat(
                        messages: jinjaMsgs,
                        addGenerationPrompt: false,
                        bosToken: resolvedTemplate.bosToken,
                        eosToken: resolvedTemplate.eosToken,
                        enableThinking: effectiveThinking,
                        reasoningEffort: effectiveEffort,
                        tools: jinjaTools
                    ), let marker = full.range(of: markerText) {
                        return String(full[..<marker.lowerBound])
                    }
                    return ""
                }
                let jinjaMsgs = buildJinjaMessages(from: leadingSystems)
                if let prefix = try? resolvedTemplate.jinja.renderChat(
                    messages: jinjaMsgs,
                    addGenerationPrompt: false,
                    bosToken: resolvedTemplate.bosToken,
                    eosToken: resolvedTemplate.eosToken,
                    enableThinking: effectiveThinking,
                    reasoningEffort: effectiveEffort,
                    tools: jinjaTools
                ) {
                    return prefix
                }
                return ""
            }

            let jinjaMsgs = buildJinjaMessages(from: effectiveMessages)
            if let rendered = try? resolvedTemplate.jinja.renderChat(
                messages: jinjaMsgs,
                addGenerationPrompt: addGenerationPrompt,
                bosToken: resolvedTemplate.bosToken,
                eosToken: resolvedTemplate.eosToken,
                enableThinking: effectiveThinking,
                reasoningEffort: effectiveEffort,
                tools: jinjaTools
            ) {
                return rendered
            }
        }

        // Safe fallback if no template is bundled or a custom schema fails Jinja rendering.
        let fallbackMessages = includeTools
            ? injectTools(into: messages, tools: tools, toolChoice: toolChoice)
            : messages
        if systemPrefixOnly {
            guard let first = fallbackMessages.first, first.role == .system else { return "" }
            return chatFormat.format(messages: [first], addGenerationPrompt: false, thinking: effectiveThinking)
        }
        return chatFormat.format(messages: fallbackMessages, addGenerationPrompt: addGenerationPrompt, thinking: effectiveThinking)
    }

    private static func resolveTemplateThinking(
        chatFormat: LLMChatFormat,
        thinking: Bool?,
        reasoningEffort: String?
    ) -> (enableThinking: Bool?, reasoningEffort: String?) {
        switch chatFormat {
        case .qwen4:
            if thinking == false || reasoningEffort == "0" {
                return (false, nil)
            }
            if let eff = reasoningEffort, let val = Double(eff) {
                if val <= 0.3 { return (nil, "low") }
                if val <= 0.9 { return (nil, "high") }
                return (nil, "xhigh")
            }
            return (thinking, nil)
        case .gemma4:
            if let thinking { return (thinking, nil) }
            if let eff = reasoningEffort {
                return (eff != "0", nil)
            }
            return (nil, nil)
        case .chatML:
            if let thinking { return (thinking, nil) }
            if reasoningEffort == "0" { return (false, nil) }
            return (nil, nil)
        case .museGlimmer:
            if thinking == false || reasoningEffort == "0" {
                return (nil, "low")
            }
            if let eff = reasoningEffort?.lowercased() {
                if ["low", "medium", "high", "xhigh"].contains(eff) {
                    return (nil, eff)
                }
                if let val = Double(eff) {
                    if val <= 0.25 { return (nil, "low") }
                    if val <= 0.55 { return (nil, "medium") }
                    if val <= 0.85 { return (nil, "high") }
                    return (nil, "xhigh")
                }
            }
            return (nil, "medium")
        default:
            return (thinking, reasoningEffort)
        }
    }

    /// Normalizes JSON Schema objects for Gemma 4's bundled template, which uppercases `type`
    /// strings and closes `,parameters:{...}` inside `if params['type']`.
    private static func normalizeSchemaForGemma4(_ schema: ToolJSONValue) -> ToolJSONValue {
        guard case .object(var dict) = schema else { return schema }
        if dict.isEmpty { return .object([:]) }
        if dict["type"] == nil {
            dict["type"] = .string("object")
        }
        if case .object(let props) = dict["properties"] {
            var normalizedProps: [String: ToolJSONValue] = [:]
            for (k, v) in props {
                normalizedProps[k] = normalizePropertyForGemma4(v)
            }
            dict["properties"] = .object(normalizedProps)
        }
        return .object(dict)
    }

    private static func normalizePropertyForGemma4(_ value: ToolJSONValue) -> ToolJSONValue {
        guard case .object(var prop) = value else { return value }
        if case .array(let types) = prop["type"] {
            var chosen: String?
            for t in types {
                if case .string(let s) = t {
                    if s.lowercased() == "null" {
                        prop["nullable"] = .bool(true)
                    } else if chosen == nil {
                        chosen = s
                    }
                }
            }
            prop["type"] = .string(chosen ?? "string")
        } else if prop["type"] == nil {
            if case .array(let variants) = prop["anyOf"] ?? prop["oneOf"] {
                var chosenVariant: [String: ToolJSONValue]?
                for v in variants {
                    if case .object(let vo) = v {
                        if case .string(let t) = vo["type"], t.lowercased() == "null" {
                            prop["nullable"] = .bool(true)
                        } else if chosenVariant == nil {
                            chosenVariant = vo
                        }
                    }
                }
                if let chosen = chosenVariant {
                    if let t = chosen["type"] { prop["type"] = t }
                    if prop["properties"] == nil, let p = chosen["properties"] { prop["properties"] = p }
                    if prop["items"] == nil, let it = chosen["items"] { prop["items"] = it }
                    if prop["enum"] == nil, let en = chosen["enum"] { prop["enum"] = en }
                }
            }
            if prop["type"] == nil {
                if prop["properties"] != nil {
                    prop["type"] = .string("object")
                } else if prop["items"] != nil {
                    prop["type"] = .string("array")
                } else {
                    prop["type"] = .string("string")
                }
            }
        }
        if case .object(let nestedProps) = prop["properties"] {
            var out: [String: ToolJSONValue] = [:]
            for (k, v) in nestedProps {
                out[k] = normalizePropertyForGemma4(v)
            }
            prop["properties"] = .object(out)
        }
        if let items = prop["items"] {
            prop["items"] = normalizePropertyForGemma4(items)
        }
        return .object(prop)
    }

    /// Converts internal `[LLMMessage]` history (with `<tool_call>` and `<tool_response>` markers)
    /// into structured OpenAI-style `LLMJinjaValue` messages for upstream Jinja chat templates.
    private static func buildJinjaMessages(from messages: [LLMMessage]) -> [LLMJinjaValue] {
        var out: [LLMJinjaValue] = []
        var callIdToName: [String: String] = [:]
        var lastInvokedNames: [String] = []
        var nextInvokedIndex = 0

        for m in messages {
            switch m.role {
            case .system:
                out.append(.object([
                    ("role", .string("system")),
                    ("content", .string(m.content)),
                ]))

            case .user:
                let toolResponses = parseToolResponses(from: m.content)
                if !toolResponses.isEmpty {
                    for tr in toolResponses {
                        let resolvedName: String = {
                            if let n = tr.name, !n.isEmpty { return n }
                            if let id = tr.id, let mapped = callIdToName[id], !mapped.isEmpty { return mapped }
                            if nextInvokedIndex < lastInvokedNames.count { return lastInvokedNames[nextInvokedIndex] }
                            return ""
                        }()
                        nextInvokedIndex += 1
                        var pairs: [(String, LLMJinjaValue)] = [
                            ("role", .string("tool")),
                            ("content", .string(tr.body)),
                        ]
                        if let id = tr.id, !id.isEmpty {
                            pairs.append(("tool_call_id", .string(id)))
                        }
                        if !resolvedName.isEmpty {
                            pairs.append(("name", .string(resolvedName)))
                        }
                        out.append(.object(pairs))
                    }
                } else if m.hasMultimodalParts {
                    let arr: [LLMJinjaValue] = m.parts.map { part in
                        switch part {
                        case .text(let s):
                            return .object([("type", .string("text")), ("text", .string(s))])
                        case .image:
                            return .object([("type", .string("image"))])
                        }
                    }
                    out.append(.object([
                        ("role", .string("user")),
                        ("content", .array(arr)),
                    ]))
                } else {
                    out.append(.object([
                        ("role", .string("user")),
                        ("content", .string(m.content)),
                    ]))
                }

            case .assistant:
                let thought = extractThinkingText(from: m.content)
                let parsed = parseToolCalls(from: m.content, preserveExplicitIDs: true)
                lastInvokedNames = parsed.toolCalls.map(\.name)
                nextInvokedIndex = 0
                for tc in parsed.toolCalls where !tc.id.isEmpty {
                    callIdToName[tc.id] = tc.name
                }
                var pairs: [(String, LLMJinjaValue)] = [
                    ("role", .string("assistant")),
                    ("content", .string(parsed.content)),
                ]
                if !thought.isEmpty {
                    pairs.append(("reasoning_content", .string(thought)))
                }
                if !parsed.toolCalls.isEmpty {
                    let jinjaCalls: [LLMJinjaValue] = parsed.toolCalls.map { tc in
                        let argsObj: LLMJinjaValue
                        if case .object = tc.arguments {
                            argsObj = tc.arguments.toJinjaValue(keyOrder: tc.argumentOrder)
                        } else {
                            argsObj = .object([])
                        }
                        return .object([
                            ("id", .string(tc.id)),
                            ("type", .string("function")),
                            ("function", .object([
                                ("name", .string(tc.name)),
                                ("arguments", argsObj),
                            ])),
                        ])
                    }
                    pairs.append(("tool_calls", .array(jinjaCalls)))
                }
                out.append(.object(pairs))
            }
        }
        return out
    }

    /// Renders Thinking Machines' canonical Inkling-2 chat and tool template with its native special tokens
    /// (`tool_declare<|content_xml|>`, `<|content_thinking|>`, `<|content_invoke_tool_json|>`, `<|message_tool|>`)
    /// without a trailing newline after `<|end_message|>`.
    static func renderInklingPrompt(
        messages: [LLMMessage],
        tools: [ServeToolDefinition] = [],
        toolChoice: String? = nil,
        thinking: Bool? = nil,
        reasoningEffort: String? = nil,
        addGenerationPrompt: Bool = true,
        systemPrefixOnly: Bool = false
    ) -> String {
        var out = ""
        let includeTools = !tools.isEmpty && toolChoice != "none"
        if includeTools {
            let specs: [ToolJSONValue] = tools.map { tool in
                .object([
                    "description": .string(tool.description ?? ""),
                    "name": .string(tool.name),
                    "parameters": tool.parameters ?? .object([:]),
                    "type": .string("function"),
                ])
            }
            out += "<|message_system|>tool_declare<|content_xml|>"
            out += ToolJSONValue.array(specs).toCompactJSONString()
            out += "<|end_message|>"
        }

        // The guidance stays the same for `allowed_tools`, so the server can reuse the prompt it already read.
        let callStart = includeTools && addGenerationPrompt ? allowedTools(in: toolChoice).flatMap(inklingCallStart) : nil
        let toolChoice = (allowedTools(in: toolChoice) == nil && allowedAutoTools(in: toolChoice) == nil) ? toolChoice : "auto"
        var toolGuidance = ""
        if includeTools {
            if let choice = toolChoice, choice == "required" || choice == "any" {
                toolGuidance = "You MUST call at least one tool in your next response."
            } else if let choice = toolChoice, choice != "auto" && !choice.isEmpty {
                toolGuidance = "You MUST call the tool named \"\(choice)\" in your next response."
            } else {
                toolGuidance = "Only invoke a tool when the user's request specifically needs external data, exact calculation, current time, workspace file operations, or running a specialist model on specific input. Answer writing, editing, critique, coding, and general Q&A requests directly without calling tools. Never retry a tool that returned \"retryable\": false."
            }
        }

        var effectiveMessages = messages
        if !toolGuidance.isEmpty {
            if let first = effectiveMessages.first, first.role == .system {
                let merged = first.content.isEmpty ? toolGuidance : "\(first.content)\n\n\(toolGuidance)"
                effectiveMessages[0] = .system(merged)
            } else {
                effectiveMessages.insert(.system(toolGuidance), at: 0)
            }
        }

        if systemPrefixOnly {
            for m in effectiveMessages {
                guard m.role == .system else { break }
                out += "<|message_system|><|content_text|>\(m.content)<|end_message|>"
            }
            return out
        }

        let effortText = reasoningEffort ?? ((thinking == false) ? "0" : "0.9")
        let effortMsg = "<|message_system|><|content_text|>Thinking effort level: \(effortText)<|end_message|>"
        var effortEmitted = false
        var callIdToName: [String: String] = [:]
        var lastInvokedNames: [String] = []
        var nextInvokedIndex = 0

        for (index, m) in effectiveMessages.enumerated() {
            if !effortEmitted && m.role != .system {
                out += effortMsg
                effortEmitted = true
            }
            switch m.role {
            case .system:
                out += "<|message_system|><|content_text|>\(m.content)<|end_message|>"

            case .user:
                let toolResponses = parseToolResponses(from: m.content)
                if !toolResponses.isEmpty {
                    for tr in toolResponses {
                        let resolvedName: String = {
                            if let n = tr.name, !n.isEmpty { return n }
                            if let id = tr.id, let mapped = callIdToName[id], !mapped.isEmpty { return mapped }
                            if nextInvokedIndex < lastInvokedNames.count { return lastInvokedNames[nextInvokedIndex] }
                            return ""
                        }()
                        nextInvokedIndex += 1
                        out += "<|message_tool|>\(resolvedName)<|content_text|>\(tr.body)<|end_message|>"
                    }
                } else {
                    out += "<|message_user|><|content_text|>\(m.content)<|end_message|>"
                }

            case .assistant:
                let thought = extractThinkingText(from: m.content)
                let parsed = parseToolCalls(from: m.content, preserveExplicitIDs: true)
                lastInvokedNames = parsed.toolCalls.map(\.name)
                nextInvokedIndex = 0
                for tc in parsed.toolCalls where !tc.id.isEmpty {
                    callIdToName[tc.id] = tc.name
                }

                if !thought.isEmpty {
                    out += "<|message_model|><|content_thinking|>\(thought)<|end_message|>"
                }
                if !parsed.content.isEmpty || (parsed.toolCalls.isEmpty && thought.isEmpty) {
                    out += "<|message_model|><|content_text|>\(parsed.content)<|end_message|>"
                }
                for tc in parsed.toolCalls {
                    let nameJSON = ToolJSONValue.string(tc.name).toCompactJSONString()
                    let argsJSON = tc.arguments.toCompactJSONString(keyOrder: tc.argumentOrder)
                    out += "<|message_model|>\(tc.name)<|content_invoke_tool_json|>{\"name\":\(nameJSON),\"args\":\(argsJSON)}<|end_message|>"
                }
                // A forced call continues the last reply instead of starting a new one.
                if callStart == nil || index < effectiveMessages.count - 1 { out += "<|content_model_end_sampling|>" }
            }
        }

        if !effortEmitted {
            out += effortMsg
        }
        if let callStart {
            out += callStart
        } else if thinking == false && includeTools && addGenerationPrompt {
            // An empty closed thinking block, so a tool call comes first. Without tools nothing is prefilled: Inkling
            // reasons at effort 0 and its reasoning is hidden, since opening the answer channel early made it answer
            // before reasoning and then reason after the answer.
            out += "<|message_model|><|content_thinking|><|end_message|>"
        }
        return out
    }

    private struct ExtractedToolResponse {
        let name: String?
        let id: String?
        let body: String
    }

    private static func parseToolResponses(from text: String) -> [ExtractedToolResponse] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<tool_response") else { return [] }
        let pattern = #"<tool_response([^>]*)>\s*([\s\S]*?)\s*</tool_response>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = trimmed as NSString
        let matches = regex.matches(in: trimmed, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [] }

        var results: [ExtractedToolResponse] = []
        let nameRegex = try? NSRegularExpression(pattern: #"name="([^"]+)""#)
        let idRegex = try? NSRegularExpression(pattern: #"id="([^"]+)""#)
        for m in matches {
            let attrPart = ns.substring(with: m.range(at: 1))
            let bodyPart = ns.substring(with: m.range(at: 2))
            let attrNS = attrPart as NSString
            let name = nameRegex?.firstMatch(in: attrPart, range: NSRange(location: 0, length: attrNS.length)).map { attrNS.substring(with: $0.range(at: 1)) }
            let id = idRegex?.firstMatch(in: attrPart, range: NSRange(location: 0, length: attrNS.length)).map { attrNS.substring(with: $0.range(at: 1)) }
            results.append(ExtractedToolResponse(name: name, id: id, body: bodyPart))
        }
        return results
    }

    static func extractThinkingText(from text: String) -> String {
        var chunks: [String] = []
        var remainder = text
        // Handle prompt-prefilled thinking where output starts inside a thought and only emits the closing tag.
        for (openTag, closeTag) in [("<think>", "</think>"), ("<|channel>thought", "<channel|>")] {
            if let closeRange = remainder.range(of: closeTag) {
                let hasEarlierOpen = remainder.range(of: openTag).map { $0.lowerBound < closeRange.lowerBound } ?? false
                if !hasEarlierOpen {
                    let inner = String(remainder[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !inner.isEmpty { chunks.append(inner) }
                    remainder = String(remainder[closeRange.upperBound...])
                }
            }
        }
        let patterns = [
            #"<think>\s*([\s\S]*?)\s*</think>"#,
            #"<\|content_thinking\|>\s*([\s\S]*?)\s*<\|end_message\|>"#,
            #"<\|channel>thought\s*([\s\S]*?)\s*<channel\|>"#,
            #"(?:<\|start\|>assistant)?\s*to=self<\|message\|>\s*([\s\S]*?)\s*<\|eom\|>"#,
        ]
        for pat in patterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: []) else { continue }
            let ns = remainder as NSString
            let matches = regex.matches(in: remainder, range: NSRange(location: 0, length: ns.length))
            for m in matches {
                let inner = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { chunks.append(inner) }
            }
            if !matches.isEmpty {
                remainder = regex.stringByReplacingMatches(
                    in: remainder,
                    range: NSRange(location: 0, length: ns.length),
                    withTemplate: ""
                )
            }
        }
        // Preserve unclosed thinking text when generation hits max_tokens mid-thought.
        for openTag in ["<|content_thinking|>", "<think>", "<|channel>thought", "to=self<|message|>"] {
            if let openRange = remainder.range(of: openTag) {
                let tail = String(remainder[openRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { chunks.append(tail) }
                break
            }
        }
        return chunks.joined(separator: "\n\n")
    }

    /// How a call in a model's own format ends. JSON fences don't count: those can be part of an answer.
    private static let nativeCallEndings = ["</tool_call>", "</function>", gemma4ToolCallClose, "</atem:function_calls>", "</atem:invoke>"]

    /// `parseToolCalls` for a client. A reply that ends on a native call to a tool the client never offered
    /// comes back as that call, so the client can answer that there is no such tool. As text it would look
    /// like the final answer. A tool that was offered but isn't allowed right now stays text.
    static func parseClientToolCalls(
        from rawText: String,
        allowedToolNames: Set<String>?,
        toolDefinitions: [ServeToolDefinition],
        idPrefix: String
    ) -> (content: String, toolCalls: [ParsedToolCall]) {
        let parsed = parseToolCalls(from: rawText, allowedToolNames: allowedToolNames, toolDefinitions: toolDefinitions, idPrefix: idPrefix)
        guard parsed.toolCalls.isEmpty, let allowedToolNames, !allowedToolNames.isEmpty else { return parsed }
        // The parser can take turn-end framing markers off the text it returns.
        let stripTurnEnd: (String) -> String = { s in
            var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            for end in ["<turn|>", "<|end_message|>", "<|im_end|>", "</s>", "<|end|>"] where t.hasSuffix(end) {
                t = String(t.dropLast(end.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return t
        }
        let ends = [rawText, parsed.content].flatMap { [$0.trimmingCharacters(in: .whitespacesAndNewlines), stripTurnEnd($0)] }
        let looksLikeNativeCall = nativeCallEndings.contains(where: { end in ends.contains { $0.hasSuffix(end) } })
            || rawText.contains("<|content_invoke_tool_json|>")
            || (rawText.contains("[TOOL_CALLS]") && rawText.contains("[ARGS]"))
        guard looksLikeNativeCall else { return parsed }
        let any = parseToolCalls(from: rawText, allowedToolNames: nil, toolDefinitions: toolDefinitions, idPrefix: idPrefix)
        let offered = Set(toolDefinitions.map(\.name))
        guard !any.toolCalls.isEmpty, any.toolCalls.allSatisfy({ !offered.contains($0.name) }) else { return parsed }
        return any
    }

    /// Extracts tool calls from assistant text in each model's native format, then from JSON fences and
    /// bare JSON objects when tools were requested. Returns the remaining text alongside the calls.
    static func parseToolCalls(
        from rawText: String,
        allowedToolNames: Set<String>? = nil,
        toolDefinitions: [ServeToolDefinition]? = nil,
        idPrefix: String = "call_",
        preserveExplicitIDs: Bool = false
    ) -> (content: String, toolCalls: [ParsedToolCall]) {
        let stripped = ToolCallRepair.closingTrailingXMLCall(
            ThinkStreamFilter.stripThinkBlocks(ToolCallRepair.closingThoughtBeforeCall(rawText))
        )
        let paramTypes = buildParameterTypeMap(from: toolDefinitions)
        var calls: [ParsedToolCall] = []
        var remainder = stripped

        // 1. Standard `<tool_call>...</tool_call>` tags (Qwen4/Qwen3.5 XML, JSON, Gemma, Inkling, generic)
        let tagPattern = #"<tool_call>\s*([\s\S]*?)\s*</tool_call>"#
        if let regex = try? NSRegularExpression(pattern: tagPattern, options: []) {
            let ns = remainder as NSString
            let matches = regex.matches(in: remainder, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var matchedRanges: [NSRange] = []
                for m in matches {
                    let rawBody = ns.substring(with: m.range(at: 1))
                    let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
                    var found = decodeCalls(
                        fromJSON: body,
                        allowed: allowedToolNames,
                        idPrefix: idPrefix,
                        baseIndex: calls.count,
                        allowFlatArguments: true,
                        preserveExplicitIDs: preserveExplicitIDs
                    )
                    // Qwen4 can close a JSON call with tags from its own XML format, such as
                    // `</parameter></function>`, which fails the decode: read the leading object.
                    if found.isEmpty, body.first == "{",
                       let end = findBalancedJSONObjectEnd(in: body, from: body.startIndex) {
                        found = decodeCalls(
                            fromJSON: String(body[...end]),
                            allowed: allowedToolNames,
                            idPrefix: idPrefix,
                            baseIndex: calls.count,
                            allowFlatArguments: true,
                            preserveExplicitIDs: preserveExplicitIDs
                        )
                    }
                    // Qwen4 / Qwen3.5 native XML format: `<function=name><parameter=key>value</parameter></function>`.
                    if found.isEmpty, rawBody.contains("<function=") {
                        found = decodeQwenXMLCalls(
                            from: rawBody,
                            allowed: allowedToolNames,
                            parameterTypes: paramTypes,
                            idPrefix: idPrefix,
                            baseIndex: calls.count
                        )
                    }
                    if !found.isEmpty {
                        calls.append(contentsOf: found)
                        matchedRanges.append(m.range)
                    }
                }
                if !matchedRanges.isEmpty {
                    let mutable = NSMutableString(string: remainder)
                    for r in matchedRanges.reversed() {
                        mutable.replaceCharacters(in: r, with: "")
                    }
                    remainder = String(mutable).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // 1b. Unclosed `<tool_call>` or bare Qwen4 / Qwen3.5 XML `<function=name>...</function>` blocks
        if remainder.contains("<function=") {
            let extracted = extractQwenXMLCalls(
                from: remainder,
                allowed: allowedToolNames,
                parameterTypes: paramTypes,
                idPrefix: idPrefix,
                baseIndex: calls.count
            )
            if !extracted.calls.isEmpty {
                calls.append(contentsOf: extracted.calls)
                remainder = extracted.remainder
            }
        }

        // 2. Inkling native `<|message_model|><fn><|content_invoke_tool_json|>{...}<|end_message|>`
        if calls.isEmpty, remainder.contains(inklingInvokeMarker) {
            let extracted = extractInklingCalls(from: remainder, allowed: allowedToolNames, idPrefix: idPrefix)
            calls.append(contentsOf: extracted.calls)
            remainder = extracted.remainder
        }

        // 3. Gemma 4 native `<|tool_call>call:name{k:<|"|>v<|"|>}<tool_call|>` (also runs alongside
        // `<tool_call>` blocks when Gemma 4 mixes formats in a parallel call)
        if remainder.contains(gemma4ToolCallOpen) {
            let extracted = extractGemma4Calls(
                from: remainder,
                allowed: allowedToolNames,
                idPrefix: idPrefix,
                baseIndex: calls.count
            )
            if !extracted.calls.isEmpty {
                calls.append(contentsOf: extracted.calls)
                remainder = extracted.remainder
            }
        }

        // 3b. Muse Glimmer 1.5 native `<atem:function_calls><atem:invoke name="..."><atem:parameter name="...">...</atem:parameter></atem:invoke></atem:function_calls>`
        if remainder.contains("<atem:function_calls>") || remainder.contains("<atem:invoke") {
            let extracted = extractMuseGlimmerAtemCalls(
                from: remainder,
                allowed: allowedToolNames,
                parameterTypes: paramTypes,
                idPrefix: idPrefix,
                baseIndex: calls.count
            )
            if !extracted.calls.isEmpty {
                calls.append(contentsOf: extracted.calls)
                remainder = extracted.remainder
            }
        }

        // 4. Mistral `[TOOL_CALLS]name[ARGS]{...}` (Ministral 3) and legacy `[TOOL_CALLS] [...]` native formats
        if calls.isEmpty, remainder.contains("[TOOL_CALLS]") {
            let extracted = extractMistralCalls(
                from: remainder,
                allowed: allowedToolNames,
                idPrefix: idPrefix,
                baseIndex: calls.count,
                preserveExplicitIDs: preserveExplicitIDs
            )
            if !extracted.calls.isEmpty {
                calls.append(contentsOf: extracted.calls)
                remainder = extracted.remainder
            }
        }

        // 5. Fallback: fenced ```json {"name": ..., "arguments": ...} ``` when tools were explicitly requested
        if calls.isEmpty, let allowed = allowedToolNames, !allowed.isEmpty {
            let fencePattern = #"```(?:json)?\s*([\s\S]*?)\s*```"#
            if let regex = try? NSRegularExpression(pattern: fencePattern, options: []) {
                let ns = remainder as NSString
                let matches = regex.matches(in: remainder, range: NSRange(location: 0, length: ns.length))
                var matchedRanges: [NSRange] = []
                for m in matches {
                    let body = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    let found = decodeCalls(
                        fromJSON: body,
                        allowed: allowed,
                        idPrefix: idPrefix,
                        baseIndex: calls.count,
                        preserveExplicitIDs: preserveExplicitIDs
                    )
                    if !found.isEmpty {
                        calls.append(contentsOf: found)
                        matchedRanges.append(m.range)
                    }
                }
                if !matchedRanges.isEmpty {
                    let mutable = NSMutableString(string: remainder)
                    for r in matchedRanges.reversed() {
                        mutable.replaceCharacters(in: r, with: "")
                    }
                    remainder = String(mutable).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // 6. Fallback: bare top-level JSON object {"name": "<allowed_tool>", "arguments": {...}}
        if calls.isEmpty, let allowed = allowedToolNames, !allowed.isEmpty {
            let extracted = extractBareJSONCalls(
                from: remainder,
                allowed: allowed,
                idPrefix: idPrefix,
                preserveExplicitIDs: preserveExplicitIDs
            )
            if !extracted.calls.isEmpty {
                calls.append(contentsOf: extracted.calls)
                remainder = extracted.remainder
            }
        }

        // A call the fallbacks found can leave its wrapper behind, such as an unclosed `<tool_call>`
        // followed by `</invoke>`. Those tags are not part of the reply.
        if !calls.isEmpty {
            remainder = remainder.replacingOccurrences(
                of: #"</?(?:tool_call|function|parameter|invoke)(?:=[^>]*)?>"#,
                with: "",
                options: .regularExpression
            )
        }
        remainder = stripFramingTokens(from: remainder).trimmingCharacters(in: .whitespacesAndNewlines)
        return (remainder, calls)
    }

    private static func buildParameterTypeMap(from definitions: [ServeToolDefinition]?) -> [String: [String: String]] {
        guard let definitions else { return [:] }
        var map: [String: [String: String]] = [:]
        for def in definitions {
            guard case .object(let params) = def.parameters,
                  case .object(let props) = params["properties"] else { continue }
            var propTypes: [String: String] = [:]
            for (k, v) in props {
                guard case .object(let propObj) = v else { continue }
                if case .string(let t) = propObj["type"] {
                    propTypes[k] = t.lowercased()
                } else if case .array(let types) = propObj["type"] {
                    for item in types {
                        if case .string(let s) = item, s.lowercased() != "null" {
                            propTypes[k] = s.lowercased()
                            break
                        }
                    }
                }
            }
            if !propTypes.isEmpty {
                map[def.name] = propTypes
            }
        }
        return map
    }

    /// Parses Ministral 3 `[TOOL_CALLS]fn_name[ARGS]{...}` (single or consecutive) and falls back
    /// to legacy Mistral `[TOOL_CALLS] [{"name": ..., "arguments": ...}]` JSON arrays.
    private static func extractMistralCalls(
        from text: String,
        allowed: Set<String>?,
        idPrefix: String,
        baseIndex: Int,
        preserveExplicitIDs: Bool
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        if text.contains("[ARGS]") {
            var calls: [ParsedToolCall] = []
            var removals: [Range<String.Index>] = []
            var searchFrom = text.startIndex
            while let open = text.range(of: "[TOOL_CALLS]", range: searchFrom..<text.endIndex) {
                guard let argsTag = text.range(of: "[ARGS]", range: open.upperBound..<text.endIndex) else {
                    break
                }
                if let nextOpen = text.range(of: "[TOOL_CALLS]", range: open.upperBound..<argsTag.lowerBound) {
                    searchFrom = nextOpen.lowerBound
                    continue
                }
                let fnName = String(text[open.upperBound..<argsTag.lowerBound])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                var cursor = argsTag.upperBound
                while cursor < text.endIndex, text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
                guard !fnName.isEmpty,
                      !fnName.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" }),
                      cursor < text.endIndex,
                      text[cursor] == "{" else {
                    searchFrom = argsTag.upperBound
                    continue
                }
                let nextCallStart = text.range(of: "[TOOL_CALLS]", range: cursor..<text.endIndex)?.lowerBound ?? text.endIndex
                let rawObj: String
                let afterObj: String.Index
                if let objEnd = findBalancedJSONObjectEnd(in: text, from: cursor), objEnd < nextCallStart {
                    rawObj = String(text[cursor...objEnd])
                    afterObj = text.index(after: objEnd)
                } else {
                    rawObj = String(text[cursor..<nextCallStart]).trimmingCharacters(in: .whitespacesAndNewlines)
                    afterObj = nextCallStart
                }
                searchFrom = afterObj

                if let allowed, !allowed.contains(fnName) {
                    continue
                }
                let repaired = ToolCallRepair.repairingJSONObject(rawObj)
                let parsedData: Data
                let parsedVal: ToolJSONValue
                if let direct = ToolJSONValue.parsePreservingNumbers(Data(rawObj.utf8)), case .object = direct {
                    parsedData = Data(rawObj.utf8)
                    parsedVal = direct
                } else if let fixed = ToolJSONValue.parsePreservingNumbers(Data(repaired.utf8)), case .object = fixed {
                    parsedData = Data(repaired.utf8)
                    parsedVal = fixed
                } else {
                    continue
                }
                let uid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
                calls.append(ParsedToolCall(
                    id: "\(idPrefix)\(uid)_\(baseIndex + calls.count)",
                    name: fnName,
                    arguments: parsedVal,
                    argumentOrder: ToolJSONValue.parseOrderedTopLevelKeys(parsedData)
                ))
                removals.append(open.lowerBound..<afterObj)
            }
            if !calls.isEmpty {
                var rebuilt = text
                for r in removals.reversed() {
                    rebuilt.removeSubrange(r)
                }
                return (rebuilt.trimmingCharacters(in: .whitespacesAndNewlines), calls)
            }
        }

        guard let range = text.range(of: "[TOOL_CALLS]") else { return (text, []) }
        let after = String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed = decodeCalls(
            fromJSON: after,
            allowed: allowed,
            idPrefix: idPrefix,
            baseIndex: baseIndex,
            allowFlatArguments: true,
            preserveExplicitIDs: preserveExplicitIDs
        )
        guard !parsed.isEmpty else { return (text, []) }
        return (String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines), parsed)
    }

    /// Parses Muse Glimmer 1.5 `<atem:function_calls><atem:invoke name="..."><atem:parameter name="...">...</atem:parameter></atem:invoke></atem:function_calls>` blocks.
    private static func extractMuseGlimmerAtemCalls(
        from text: String,
        allowed: Set<String>?,
        parameterTypes: [String: [String: String]],
        idPrefix: String,
        baseIndex: Int
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        let invokePattern = #"<atem:invoke\s+name="([^"]+)"\s*>([\s\S]*?)</atem:invoke>"#
        let paramPattern = #"<atem:parameter\s+name="([^"]+)"\s*>([\s\S]*?)</atem:parameter>"#
        guard let invokeRegex = try? NSRegularExpression(pattern: invokePattern, options: []),
              let paramRegex = try? NSRegularExpression(pattern: paramPattern, options: []) else {
            return (text, [])
        }
        let ns = text as NSString
        let matches = invokeRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return (text, []) }

        var calls: [ParsedToolCall] = []
        var matchedRanges: [NSRange] = []

        for m in matches {
            let written = unescapeAtemAttr(ns.substring(with: m.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !written.isEmpty, let fnName = ToolCallRepair.toolName(written, allowed: allowed) else { continue }
            let body = ns.substring(with: m.range(at: 2))
            let bodyNS = body as NSString
            let pMatches = paramRegex.matches(in: body, range: NSRange(location: 0, length: bodyNS.length))
            let leftover = paramRegex.stringByReplacingMatches(
                in: body,
                range: NSRange(location: 0, length: bodyNS.length),
                withTemplate: ""
            )
            if leftover.contains("<atem:parameter") || leftover.contains("</atem:parameter>") {
                continue
            }
            var args: [String: ToolJSONValue] = [:]
            var argOrder: [String] = []
            let schemaTypes = parameterTypes[fnName] ?? [:]
            var valid = true
            for pm in pMatches {
                let key = unescapeAtemAttr(bodyNS.substring(with: pm.range(at: 1))).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else { valid = false; break }
                // Upstream Muse Glimmer template explicitly preserves spaces inside parameter strings.
                let rawVal = bodyNS.substring(with: pm.range(at: 2))
                if args[key] == nil { argOrder.append(key) }
                args[key] = decodeXMLParameterValue(rawVal, expectedType: schemaTypes[key])
            }
            guard valid else { continue }
            let uid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            calls.append(ParsedToolCall(
                id: "\(idPrefix)\(uid)_\(baseIndex + calls.count)",
                name: fnName,
                arguments: .object(args),
                argumentOrder: argOrder
            ))
            matchedRanges.append(m.range)
        }

        guard !calls.isEmpty else { return (text, []) }
        let mutable = NSMutableString(string: text)
        for r in matchedRanges.reversed() {
            mutable.replaceCharacters(in: r, with: "")
        }
        var cleaned = String(mutable)
        if let emptyWrapper = try? NSRegularExpression(pattern: #"<atem:function_calls>\s*</atem:function_calls>"#) {
            let cNS = cleaned as NSString
            cleaned = emptyWrapper.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(location: 0, length: cNS.length),
                withTemplate: ""
            )
        }
        if let recipientHeader = try? NSRegularExpression(pattern: #"(?:<\|start\|>assistant)?\s*to=[^\s<]+<\|message\|>"#) {
            let cNS = cleaned as NSString
            cleaned = recipientHeader.stringByReplacingMatches(
                in: cleaned,
                range: NSRange(location: 0, length: cNS.length),
                withTemplate: ""
            )
        }
        return (cleaned.trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }

    private static func unescapeAtemAttr(_ raw: String) -> String {
        raw.replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    /// Parses one or more Qwen4 / Qwen3.5 `<function=name><parameter=k>v</parameter></function>` blocks.
    private static func decodeQwenXMLCalls(
        from text: String,
        allowed: Set<String>?,
        parameterTypes: [String: [String: String]],
        idPrefix: String,
        baseIndex: Int
    ) -> [ParsedToolCall] {
        extractQwenXMLCalls(
            from: text,
            allowed: allowed,
            parameterTypes: parameterTypes,
            idPrefix: idPrefix,
            baseIndex: baseIndex
        ).calls
    }

    private static func extractQwenXMLCalls(
        from text: String,
        allowed: Set<String>?,
        parameterTypes: [String: [String: String]],
        idPrefix: String,
        baseIndex: Int
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        let fnPattern = #"<function=([^>\r\n]+)>([\s\S]*?)</function>"#
        let paramPattern = #"<parameter=([^>\r\n]+)>([\s\S]*?)</parameter>"#
        guard let fnRegex = try? NSRegularExpression(pattern: fnPattern, options: []),
              let paramRegex = try? NSRegularExpression(pattern: paramPattern, options: []) else {
            return (text, [])
        }
        let ns = text as NSString
        let fnMatches = fnRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !fnMatches.isEmpty else { return (text, []) }

        var calls: [ParsedToolCall] = []
        var matchedRanges: [NSRange] = []

        for fnMatch in fnMatches {
            let fnName = ns.substring(with: fnMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fnName.isEmpty else { continue }
            if let allowed, !allowed.contains(fnName) {
                continue
            }
            var fnBody = ns.substring(with: fnMatch.range(at: 2))
            var fnBodyNS = fnBody as NSString
            var paramMatches = paramRegex.matches(in: fnBody, range: NSRange(location: 0, length: fnBodyNS.length))

            // Reject malformed calls with an unclosed `<parameter=` tag inside `</function>`.
            var leftover = paramRegex.stringByReplacingMatches(
                in: fnBody,
                range: NSRange(location: 0, length: fnBodyNS.length),
                withTemplate: ""
            )
            // Fallback repair: Qwen occasionally drops `<parameter=` at line start (`content>\n...\n</parameter>`).
            // Only touch unmatched spans outside already-parsed `<parameter=...>...</parameter>` values so valid
            // file content containing lines like `disabled>` or `Sendable>` is never altered.
            if leftover.contains("</parameter>"), !leftover.contains("<parameter="),
               let droppedParamRegex = try? NSRegularExpression(pattern: #"(?m)^([a-zA-Z_][a-zA-Z0-9_]*)>\s*$"#) {
                var repaired = ""
                var cursor = 0
                for pm in paramMatches {
                    if pm.range.location > cursor {
                        let gapRange = NSRange(location: cursor, length: pm.range.location - cursor)
                        let gap = fnBodyNS.substring(with: gapRange)
                        repaired += droppedParamRegex.stringByReplacingMatches(
                            in: gap,
                            range: NSRange(location: 0, length: (gap as NSString).length),
                            withTemplate: "<parameter=$1>"
                        )
                    }
                    repaired += fnBodyNS.substring(with: pm.range)
                    cursor = pm.range.location + pm.range.length
                }
                if cursor < fnBodyNS.length {
                    let tail = fnBodyNS.substring(from: cursor)
                    repaired += droppedParamRegex.stringByReplacingMatches(
                        in: tail,
                        range: NSRange(location: 0, length: (tail as NSString).length),
                        withTemplate: "<parameter=$1>"
                    )
                }
                if repaired != fnBody {
                    fnBody = repaired
                    fnBodyNS = fnBody as NSString
                    paramMatches = paramRegex.matches(in: fnBody, range: NSRange(location: 0, length: fnBodyNS.length))
                    leftover = paramRegex.stringByReplacingMatches(
                        in: fnBody,
                        range: NSRange(location: 0, length: fnBodyNS.length),
                        withTemplate: ""
                    )
                }
            }
            if leftover.contains("<parameter=") || leftover.contains("</parameter>") {
                continue
            }

            var args: [String: ToolJSONValue] = [:]
            var argOrder: [String] = []
            let schemaTypes = parameterTypes[fnName] ?? [:]
            var validParams = true
            for pm in paramMatches {
                let paramName = fnBodyNS.substring(with: pm.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !paramName.isEmpty else {
                    validParams = false
                    break
                }
                let rawVal = stripSingleEdgeNewlines(fnBodyNS.substring(with: pm.range(at: 2)))
                if args[paramName] == nil { argOrder.append(paramName) }
                args[paramName] = decodeXMLParameterValue(rawVal, expectedType: schemaTypes[paramName])
            }
            guard validParams else { continue }

            let uid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            calls.append(ParsedToolCall(
                id: "\(idPrefix)\(uid)_\(baseIndex + calls.count)",
                name: fnName,
                arguments: .object(args),
                argumentOrder: argOrder
            ))
            matchedRanges.append(fnMatch.range)
        }

        guard !calls.isEmpty else { return (text, []) }
        let mutable = NSMutableString(string: text)
        for r in matchedRanges.reversed() {
            mutable.replaceCharacters(in: r, with: "")
        }
        return (String(mutable).trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }

    /// Strips at most one template newline right after `<parameter=name>` and one right before
    /// `</parameter>` so multi-line values keep their internal indentation and blank lines.
    private static func stripSingleEdgeNewlines(_ raw: String) -> String {
        var s = raw[...]
        if s.hasPrefix("\r\n") {
            s = s.dropFirst(2)
        } else if s.hasPrefix("\n") {
            s = s.dropFirst(1)
        }
        if s.hasSuffix("\r\n") {
            s = s.dropLast(2)
        } else if s.hasSuffix("\n") {
            s = s.dropLast(1)
        }
        return String(s)
    }

    private static func isStrictJSONNumber(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let bytes = Array(s.utf8)
        var i = 0
        if bytes[i] == 0x2D { // '-'
            i += 1
            guard i < bytes.count else { return false }
        }
        if bytes[i] == 0x30 { // '0' must not be followed by another digit (preserves zip codes like "02138")
            i += 1
            if i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 {
                return false
            }
        } else if bytes[i] >= 0x31 && bytes[i] <= 0x39 {
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
        } else {
            return false
        }
        if i < bytes.count && bytes[i] == 0x2E { // '.'
            i += 1
            let fracStart = i
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            guard i > fracStart else { return false }
        }
        if i < bytes.count && (bytes[i] == 0x65 || bytes[i] == 0x45) { // 'e'/'E'
            i += 1
            if i < bytes.count && (bytes[i] == 0x2B || bytes[i] == 0x2D) { i += 1 }
            let expStart = i
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 { i += 1 }
            guard i > expStart else { return false }
        }
        return i == bytes.count
    }

    private static func decodeXMLParameterValue(_ raw: String, expectedType: String?) -> ToolJSONValue {
        if expectedType == "string" {
            return .string(raw)
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "true" { return .bool(true) }
        if trimmed == "false" { return .bool(false) }
        if expectedType == "boolean" {
            if trimmed.lowercased() == "true" { return .bool(true) }
            if trimmed.lowercased() == "false" { return .bool(false) }
        }
        if trimmed == "null" { return .null }
        if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}")) || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            if let data = trimmed.data(using: .utf8),
               let parsed = ToolJSONValue.parsePreservingNumbers(data) {
                return parsed
            }
        }
        if isStrictJSONNumber(trimmed),
           let data = trimmed.data(using: .utf8),
           let parsed = ToolJSONValue.parsePreservingNumbers(data) {
            return parsed
        }
        return .string(raw)
    }

    static let framingTokens: [String] = [
        "<|start|>assistant<|channel|>final<|message|>",
        "<|channel|>final<|message|>",
        "<|start|>assistant to=user<|message|>",
        "<|start|>assistant to=commentary<|message|>",
        " to=user<|message|>",
        "to=user<|message|>",
        " to=commentary<|message|>",
        "to=commentary<|message|>",
        "<|start|>assistant",
        "<|message_model|><|content_text|>",
        "<|message_model|>",
        "<|content_text|>",
        "<|end_message|>",
        "<|content_model_end_sampling|>",
        "<|im_end|>",
        "<|endoftext|>",
        "<|end_of_text|>",
        "<|eot|>",
        "<|eom|>",
        "<turn|>",
        "<eos>",
        "</s>",
        "<|end|>",
        "<|return|>",
        "<|call|>",
        "<|tool_response>",
        "<tool_response|>",
        "<tool_call|>",
    ]

    /// Returns true only for structured tool identifiers (containing `_`, `.`, or `-`, such as
    /// `workspace_read_file`, `run_specialist`, `web_search`, or `context_expand`) so plain single-word
    /// answers like `"clear."` or `"who."` are never mistakenly dropped when a specialist tool shares
    /// a common English word.
    static func isSuppressibleBareToolName(_ name: String) -> Bool {
        name.contains("_") || name.contains(".") || name.contains("-")
    }

    /// Returns true when a model's entire visible reply is just a bare structured tool name
    /// (with optional whitespace, backticks, or trailing `:` / `.` / `()`), such as
    /// `"workspace_read_file"` or `` "`workspace_list_files`" ``.
    /// Small models occasionally echo a tool name without JSON arguments; dropping these
    /// bare fragments keeps stdout, transcripts, and conversation history clean.
    static func isBareToolNameReply(_ text: String, allowedToolNames: Set<String>) -> Bool {
        guard !allowedToolNames.isEmpty else { return false }
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\n") else { return false }
        while trimmed.hasPrefix("`") && trimmed.hasSuffix("`") && trimmed.count >= 2 {
            trimmed = String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if trimmed.hasSuffix("()") {
            trimmed = String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        while let last = trimmed.last, last == ":" || last == "." || last == ";" {
            trimmed.removeLast()
        }
        trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, isSuppressibleBareToolName(trimmed) else { return false }
        return allowedToolNames.contains(trimmed)
    }

    static func stripFramingTokens(from text: String) -> String {
        var out = text
        for tok in framingTokens where out.contains(tok) {
            out = out.replacingOccurrences(of: tok, with: "")
        }
        return out
    }

    private static let inklingInvokeMarker = "<|content_invoke_tool_json|>"
    private static let gemma4ToolCallOpen = "<|tool_call>"
    private static let gemma4ToolCallClose = "<tool_call|>"
    private static let gemma4StringDelimiter = "<|\"|>"

    /// Scans Gemma 4 native calls (`<|tool_call>call:name{k:<|"|>v<|"|>}<tool_call|>`), allowing
    /// nested objects, whitespace before `{`, standard or `<|"|>` string delimiters, and an omitted
    /// closing `<tool_call|>` when the turn ends right after `}`.
    private static func extractGemma4Calls(
        from text: String,
        allowed: Set<String>?,
        idPrefix: String,
        baseIndex: Int = 0
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        var calls: [ParsedToolCall] = []
        var removals: [Range<String.Index>] = []
        var searchFrom = text.startIndex
        while let open = text.range(of: gemma4ToolCallOpen, range: searchFrom..<text.endIndex) {
            var cursor = open.upperBound
            while cursor < text.endIndex, text[cursor].isWhitespace {
                cursor = text.index(after: cursor)
            }
            var strippedCallUnderscore = false
            if text[cursor...].hasPrefix("call:") {
                cursor = text.index(cursor, offsetBy: 5)
                while cursor < text.endIndex, text[cursor].isWhitespace {
                    cursor = text.index(after: cursor)
                }
            } else if text[cursor...].hasPrefix("call_") {
                strippedCallUnderscore = true
                cursor = text.index(cursor, offsetBy: 5)
            } else {
                searchFrom = open.upperBound
                continue
            }
            let nameStart = cursor
            while cursor < text.endIndex {
                let ch = text[cursor]
                guard ch.isLetter || ch.isNumber || ch == "_" || ch == "." || ch == "-" || ch == ":" else { break }
                cursor = text.index(after: cursor)
            }
            var fnName = String(text[nameStart..<cursor])
            if fnName.hasPrefix("default_api:") {
                let unprefixed = String(fnName.dropFirst("default_api:".count))
                if !unprefixed.isEmpty && (allowed == nil || !(allowed!.contains(fnName))) {
                    fnName = unprefixed
                }
            }
            if strippedCallUnderscore, let allowed, !allowed.isEmpty,
               !allowed.contains(fnName), allowed.contains("call_" + fnName) {
                fnName = "call_" + fnName
            }
            guard !fnName.isEmpty else {
                searchFrom = open.upperBound
                continue
            }
            while cursor < text.endIndex, text[cursor].isWhitespace || text[cursor] == "," {
                cursor = text.index(after: cursor)
            }
            guard cursor < text.endIndex, text[cursor] == "{",
                  let objEnd = findBalancedGemma4ObjectEnd(in: text, from: cursor) else {
                searchFrom = open.upperBound
                continue
            }
            var afterObj = text.index(after: objEnd)
            var trimCursor = afterObj
            while trimCursor < text.endIndex, text[trimCursor].isWhitespace {
                trimCursor = text.index(after: trimCursor)
            }
            if text[trimCursor...].hasPrefix(gemma4ToolCallClose) {
                afterObj = text.index(trimCursor, offsetBy: gemma4ToolCallClose.count)
            }
            searchFrom = afterObj

            if let allowed, !allowed.contains(fnName) {
                continue
            }
            let rawObj = String(text[cursor...objEnd])
            guard let argsVal = decodeGemma4Arguments(rawObj) else {
                continue
            }
            let uid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            calls.append(ParsedToolCall(
                id: "\(idPrefix)\(uid)_\(baseIndex + calls.count)",
                name: fnName,
                arguments: argsVal
            ))
            removals.append(open.lowerBound..<afterObj)
        }
        guard !calls.isEmpty else { return (text, []) }
        var rebuilt = text
        for r in removals.reversed() {
            rebuilt.removeSubrange(r)
        }
        return (rebuilt.trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }

    private static func findBalancedGemma4ObjectEnd(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var inStdString = false
        var inGemmaString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            if inGemmaString {
                if text[i...].hasPrefix(gemma4StringDelimiter) {
                    inGemmaString = false
                    i = text.index(i, offsetBy: gemma4StringDelimiter.count)
                    continue
                }
                i = text.index(after: i)
                continue
            }
            if inStdString {
                let ch = text[i]
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inStdString = false
                }
                i = text.index(after: i)
                continue
            }
            if text[i...].hasPrefix(gemma4StringDelimiter) {
                inGemmaString = true
                i = text.index(i, offsetBy: gemma4StringDelimiter.count)
                continue
            }
            let ch = text[i]
            if ch == "\"" {
                inStdString = true
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 { return i }
            }
            i = text.index(after: i)
        }
        return nil
    }

    /// Converts Gemma 4's unquoted-key, `<|"|>`-delimited object literal into strict JSON and decodes it.
    static func decodeGemma4Arguments(_ raw: String) -> ToolJSONValue? {
        var json = ""
        json.reserveCapacity(raw.count + 32)
        var i = raw.startIndex
        var expectKey = false
        var containers: [Character] = []

        func isKeyStart(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_"
        }
        func isKeyBody(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "." || c == "-"
        }
        func appendJSONString(_ s: Substring) {
            json.append("\"")
            for ch in s {
                switch ch {
                case "\"": json.append("\\\"")
                case "\\": json.append("\\\\")
                case "\n": json.append("\\n")
                case "\r": json.append("\\r")
                case "\t": json.append("\\t")
                default:
                    if let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1, scalar.value < 0x20 {
                        json.append(String(format: "\\u%04x", scalar.value))
                    } else {
                        json.append(ch)
                    }
                }
            }
            json.append("\"")
        }

        while i < raw.endIndex {
            if raw[i...].hasPrefix(gemma4StringDelimiter) {
                let contentStart = raw.index(i, offsetBy: gemma4StringDelimiter.count)
                guard let close = raw.range(of: gemma4StringDelimiter, range: contentStart..<raw.endIndex) else {
                    return nil
                }
                appendJSONString(raw[contentStart..<close.lowerBound])
                i = close.upperBound
                expectKey = false
                continue
            }
            let ch = raw[i]
            if ch == "\"" {
                json.append(ch)
                i = raw.index(after: i)
                var escaped = false
                while i < raw.endIndex {
                    let sc = raw[i]
                    i = raw.index(after: i)
                    if escaped {
                        json.append(sc)
                        escaped = false
                    } else if sc == "\\" {
                        json.append(sc)
                        escaped = true
                    } else if sc == "\"" {
                        json.append(sc)
                        break
                    } else if sc == "\n" {
                        json.append("\\n")
                    } else if sc == "\r" {
                        json.append("\\r")
                    } else if sc == "\t" {
                        json.append("\\t")
                    } else {
                        json.append(sc)
                    }
                }
                expectKey = false
                continue
            }
            if expectKey && isKeyStart(ch) {
                let keyStart = i
                var k = i
                while k < raw.endIndex, isKeyBody(raw[k]) {
                    k = raw.index(after: k)
                }
                var afterKey = k
                while afterKey < raw.endIndex, raw[afterKey].isWhitespace {
                    afterKey = raw.index(after: afterKey)
                }
                if afterKey < raw.endIndex, raw[afterKey] == ":" {
                    appendJSONString(raw[keyStart..<k])
                    i = k
                    expectKey = false
                    continue
                }
            }
            // Drop trailing commas right before `}` or `]`.
            if ch == "," {
                var look = raw.index(after: i)
                while look < raw.endIndex, raw[look].isWhitespace {
                    look = raw.index(after: look)
                }
                if look < raw.endIndex, (raw[look] == "}" || raw[look] == "]") {
                    i = raw.index(after: i)
                    continue
                }
            }
            json.append(ch)
            switch ch {
            case "{":
                containers.append("{")
                expectKey = true
            case "[":
                containers.append("[")
                expectKey = false
            case "}":
                if containers.last == "{" { containers.removeLast() }
                expectKey = false
            case "]":
                if containers.last == "[" { containers.removeLast() }
                expectKey = false
            case ",":
                expectKey = (containers.last == "{")
            case ":":
                expectKey = false
            default:
                if !ch.isWhitespace {
                    expectKey = false
                }
            }
            i = raw.index(after: i)
        }

        guard let data = json.data(using: .utf8),
              let val = ToolJSONValue.parsePreservingNumbers(data) ?? (try? JSONDecoder().decode(ToolJSONValue.self, from: data)) else {
            return nil
        }
        return val
    }

    /// stripThinkBlocks has already dropped Inkling's `<|message_model|>` and `<|end_message|>`, so its
    /// calls arrive back to back as `name<|content_invoke_tool_json|>{...}name<|content_invoke_tool_json|>{...}`.
    /// Each call runs from the name in front of the marker to the end of its JSON object, and is removed
    /// whole, so neither the name nor the marker is left in the reply.
    private static func extractInklingCalls(
        from text: String,
        allowed: Set<String>?,
        idPrefix: String
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        var calls: [ParsedToolCall] = []
        var removals: [Range<String.Index>] = []
        var searchFrom = text.startIndex
        while let marker = text.range(of: inklingInvokeMarker, range: searchFrom..<text.endIndex) {
            let allowDot = allowed?.contains(where: { $0.contains(".") }) ?? false
            var nameStart = marker.lowerBound
            while nameStart > text.startIndex {
                let prev = text[text.index(before: nameStart)]
                guard prev.isLetter || prev.isNumber || prev == "_" || prev == "-" || (allowDot && prev == ".") else { break }
                nameStart = text.index(before: nameStart)
            }
            let prefixName = String(text[nameStart..<marker.lowerBound])
            var jsonStart = marker.upperBound
            while jsonStart < text.endIndex, text[jsonStart].isWhitespace {
                jsonStart = text.index(after: jsonStart)
            }
            let rawJSON: String
            let spanEnd: String.Index
            if jsonStart < text.endIndex, text[jsonStart] == "{",
               let end = findBalancedJSONObjectEnd(in: text, from: jsonStart) {
                rawJSON = String(text[jsonStart...end])
                spanEnd = text.index(after: end)
            } else if jsonStart < text.endIndex, text[jsonStart] == "{" {
                let nextMarker = text.range(of: inklingInvokeMarker, range: jsonStart..<text.endIndex)?.lowerBound ?? text.endIndex
                rawJSON = String(text[jsonStart..<nextMarker]).trimmingCharacters(in: .whitespacesAndNewlines)
                spanEnd = nextMarker
            } else {
                removals.append(nameStart..<marker.upperBound)
                searchFrom = marker.upperBound
                continue
            }
            var found = decodeCalls(fromJSON: rawJSON, allowed: allowed, idPrefix: idPrefix, baseIndex: calls.count)
            // Inkling sometimes puts the offered tool name before `<|content_invoke_tool_json|>` and repeats
            // the first parameter name in JSON `"name"`. Recover the prefix name when it matches an offered tool.
            if found.isEmpty, let allowed, !allowed.isEmpty, !prefixName.isEmpty {
                let recoveredName: String? = allowed.contains(prefixName)
                    ? prefixName
                    : allowed.filter { prefixName.hasSuffix($0) }.max(by: { $0.count < $1.count })
                if let recoveredName {
                    let unfiltered = decodeCalls(fromJSON: rawJSON, allowed: nil, idPrefix: idPrefix, baseIndex: calls.count)
                    found = unfiltered.map {
                        ParsedToolCall(id: $0.id, name: recoveredName, arguments: $0.arguments, argumentOrder: $0.argumentOrder)
                    }
                }
            }
            var removeStart = nameStart
            if let callName = found.first?.name, !callName.isEmpty, prefixName.hasSuffix(callName) {
                // Only trim the tool name (including accidental repeats like `fnfn`) and preserve any prose before it.
                var trimmed = prefixName
                while trimmed.hasSuffix(callName) {
                    trimmed.removeLast(callName.count)
                }
                removeStart = text.index(nameStart, offsetBy: trimmed.count)
            }
            if !found.isEmpty {
                calls.append(contentsOf: found)
            }
            // Remove the native invocation span even when an unoffered tool is rejected so raw
            // `<|content_invoke_tool_json|>` markers never leak into assistant prose.
            removals.append(removeStart..<spanEnd)
            searchFrom = spanEnd
        }
        guard !removals.isEmpty else { return (text, []) }
        var rebuilt = text
        for r in removals.reversed() {
            rebuilt.removeSubrange(r)
        }
        return (rebuilt.trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }

    private static func extractBareJSONCalls(
        from text: String,
        allowed: Set<String>,
        idPrefix: String,
        preserveExplicitIDs: Bool = false
    ) -> (remainder: String, calls: [ParsedToolCall]) {
        var calls: [ParsedToolCall] = []
        var rangesToRemove: [Range<String.Index>] = []
        var idx = text.startIndex
        while idx < text.endIndex {
            guard text[idx] == "{" else {
                idx = text.index(after: idx)
                continue
            }
            if let endIdx = findBalancedJSONObjectEnd(in: text, from: idx) {
                let candidate = String(text[idx...endIdx])
                if candidate.contains("\"name\"") {
                    let found = decodeCalls(
                        fromJSON: candidate,
                        allowed: allowed,
                        idPrefix: idPrefix,
                        baseIndex: calls.count,
                        preserveExplicitIDs: preserveExplicitIDs
                    )
                    if !found.isEmpty {
                        calls.append(contentsOf: found)
                        rangesToRemove.append(idx..<text.index(after: endIdx))
                        idx = text.index(after: endIdx)
                        continue
                    }
                }
            }
            idx = text.index(after: idx)
        }
        guard !calls.isEmpty else { return (text, []) }
        var rebuilt = text
        for r in rangesToRemove.reversed() {
            rebuilt.removeSubrange(r)
        }
        return (rebuilt.trimmingCharacters(in: .whitespacesAndNewlines), calls)
    }

    private static func findBalancedJSONObjectEnd(in text: String, from start: String.Index) -> String.Index? {
        var depth = 0
        var inString = false
        var escaped = false
        var i = start
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else {
                if ch == "\"" {
                    inString = true
                } else if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 { return i }
                }
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func decodeCalls(
        fromJSON raw: String,
        allowed: Set<String>?,
        idPrefix: String,
        baseIndex: Int,
        allowFlatArguments: Bool = false,
        preserveExplicitIDs: Bool = false
    ) -> [ParsedToolCall] {
        let parsedVal: ToolJSONValue
        let sourceText: String
        if let data = raw.data(using: .utf8),
           let direct = ToolJSONValue.parsePreservingNumbers(data) ?? (try? JSONDecoder().decode(ToolJSONValue.self, from: data)) {
            parsedVal = direct
            sourceText = raw
        } else {
            let repaired = ToolCallRepair.repairingJSONObject(raw)
            guard let data = repaired.data(using: .utf8),
                  let fixed = ToolJSONValue.parsePreservingNumbers(data) ?? (try? JSONDecoder().decode(ToolJSONValue.self, from: data)) else {
                return []
            }
            parsedVal = fixed
            sourceText = repaired
        }
        var items: [ToolJSONValue] = []
        switch parsedVal {
        case .array(let arr): items = arr
        case .object: items = [parsedVal]
        default: return []
        }

        // Preserve argument key order for single-object tool calls (standard in `<tool_call>` and Inkling).
        let singleObjectArgOrder: [String] = {
            guard items.count == 1 else { return [] }
            if let range = sourceText.range(of: #""(?:arguments|args|input|parameters)"\s*:\s*\{"#, options: .regularExpression) {
                let braceStart = sourceText.index(before: range.upperBound)
                if let braceEnd = findBalancedJSONObjectEnd(in: sourceText, from: braceStart) {
                    return ToolJSONValue.parseOrderedTopLevelKeys(Data(sourceText[braceStart...braceEnd].utf8))
                }
            }
            return ToolJSONValue.parseOrderedTopLevelKeys(Data(sourceText.utf8))
        }()

        var out: [ParsedToolCall] = []
        for (offset, item) in items.enumerated() {
            guard case .object(let obj) = item,
                  case .string(let name) = obj["name"],
                  !name.isEmpty else {
                continue
            }
            if let allowed, !allowed.contains(name) {
                continue
            }
            let argsVal: ToolJSONValue
            var argOrder = items.count == 1 ? singleObjectArgOrder : []
            if let rawArgs = obj["arguments"] ?? obj["args"] ?? obj["input"] ?? obj["parameters"] {
                if case .string(let argStr) = rawArgs {
                    let argData = Data(argStr.utf8)
                    let repairedArgStr = ToolCallRepair.repairingJSONObject(argStr)
                    if let parsedObj = ToolJSONValue.parsePreservingNumbers(argData) ?? (try? JSONDecoder().decode(ToolJSONValue.self, from: argData)) {
                        argsVal = parsedObj
                        argOrder = ToolJSONValue.parseOrderedTopLevelKeys(argData)
                    } else if let fixedObj = ToolJSONValue.parsePreservingNumbers(Data(repairedArgStr.utf8)) {
                        argsVal = fixedObj
                        argOrder = ToolJSONValue.parseOrderedTopLevelKeys(Data(repairedArgStr.utf8))
                    } else {
                        argsVal = rawArgs
                    }
                } else {
                    argsVal = rawArgs
                }
            } else if allowFlatArguments {
                let isEnvelope = (obj["type"] == .string("function"))
                let extraKeys = obj.filter { key, _ in
                    if key == "name" { return false }
                    if isEnvelope && (key == "id" || key == "type") { return false }
                    return true
                }
                argsVal = .object(extraKeys)
                argOrder = argOrder.filter { extraKeys[$0] != nil }
            } else if obj.count == 1 {
                argsVal = .object([:])
            } else {
                continue
            }
            let explicitID: String? = {
                guard preserveExplicitIDs, case .string(let s) = obj["id"], !s.isEmpty else { return nil }
                return s
            }()
            let uid = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
            out.append(ParsedToolCall(
                id: explicitID ?? "\(idPrefix)\(uid)_\(baseIndex + offset)",
                name: name,
                arguments: argsVal,
                argumentOrder: argOrder
            ))
        }
        return out
    }
}

// MARK: - Live Streaming Gate for Tool-Enabled Responses

/// Streams normal prose and reasoning blocks live token-by-token while holding back
/// `<tool_call>`, `[TOOL_CALLS]`, ```json tool fences, and bare `{"name": ...}` tool calls
/// so tool JSON never flashes in chat prose. Also normalizes model-specific thinking tags
/// (`<|content_thinking|>...<|end_message|>`, `<|channel>thought...<channel|>`) to `<think>...</think>`
/// and strips raw framing control tokens.
struct ToolCallStreamGate {
    private static let thinkPairs: [(open: String, close: String)] = [
        ("<think>", "</think>"),
        ("<|channel>thought", "<channel|>"),
        ("<|start|>assistant<|channel|>analysis<|message|>", "<|end|>"),
        ("<|channel|>analysis<|message|>", "<|end|>"),
        ("<|start|>assistant to=self<|message|>", "<|eom|>"),
        (" to=self<|message|>", "<|eom|>"),
        ("to=self<|message|>", "<|eom|>"),
        ("<|message_model|><|content_thinking|>", "<|end_message|>"),
        ("<|content_thinking|>", "<|end_message|>"),
    ]

    private static let toolStartMarkers: [String] = [
        "<tool_call>",
        "<function=",
        "<|tool_call>",
        "<|content_invoke_tool_json|>",
        "<atem:function_calls>",
        "<atem:invoke",
        "[TOOL_CALLS]",
    ]

    let normalizeThinkingTags: Bool
    let enableToolHoldback: Bool
    let allowedToolNames: Set<String>
    private let suppressibleToolNames: Set<String>
    private var buffer: String = ""
    private var activeThinkClose: String? = nil
    private var atMessageBoundary: Bool = true
    private var suppressedForToolCall: Bool = false
    private var emittedAnyVisibleProse: Bool = false
    private var bareToolHoldback: String = ""
    /// Text held back because it opened like a JSON tool call. Released as prose when the
    /// caller finds no tool call in it, so ordinary JSON in an answer isn't lost.
    private var heldJSON: String? = nil

    init(
        normalizeThinkingTags: Bool = true,
        enableToolHoldback: Bool = true,
        allowedToolNames: Set<String> = []
    ) {
        self.normalizeThinkingTags = normalizeThinkingTags
        self.enableToolHoldback = enableToolHoldback
        self.allowedToolNames = allowedToolNames
        self.suppressibleToolNames = Set(allowedToolNames.filter(ServeToolCodec.isSuppressibleBareToolName))
    }

    var sawToolCallPrefix: Bool { suppressedForToolCall }

    mutating func push(_ chunk: String) -> String {
        guard !chunk.isEmpty else { return "" }
        if suppressedForToolCall {
            heldJSON? += chunk
            return ""
        }
        buffer += chunk
        let drained = drain(isFinal: false)
        return filterLeadingBareToolName(drained, isFinal: false)
    }

    mutating func finish(suppressFlush: Bool = false) -> String {
        defer {
            heldJSON = nil
            bareToolHoldback = ""
        }
        if suppressFlush {
            buffer = ""
            return ""
        }
        if suppressedForToolCall {
            buffer = ""
            guard let held = heldJSON else { return "" }
            var plain = ToolCallStreamGate(
                normalizeThinkingTags: normalizeThinkingTags,
                enableToolHoldback: false,
                allowedToolNames: allowedToolNames
            )
            let flushed = plain.push(held) + plain.finish()
            return filterLeadingBareToolName(flushed, isFinal: true)
        }
        let drained = drain(isFinal: true)
        return filterLeadingBareToolName(drained, isFinal: true)
    }

    /// Holds back a leading visible prefix while it could still turn out to be a bare tool-name-only
    /// reply (for example `workspace_read_file` with optional backticks/whitespace). Once any
    /// non-matching text arrives, flushes immediately; if the stream finishes as ONLY a bare tool
    /// name, drops it silently.
    private mutating func filterLeadingBareToolName(_ chunk: String, isFinal: Bool) -> String {
        guard enableToolHoldback, !suppressibleToolNames.isEmpty else {
            return chunk
        }
        if emittedAnyVisibleProse {
            return chunk
        }
        // Pass <think>...</think> blocks through immediately, but split on the final `</think>`
        // so any trailing visible text (such as `</think>\nworkspace_read_file`) still enters
        // the bare-tool holdback buffer instead of leaking straight out.
        if let closeRange = chunk.range(of: "</think>", options: .backwards) {
            let prefix = bareToolHoldback + String(chunk[..<closeRange.upperBound])
            bareToolHoldback = ""
            let trailing = String(chunk[closeRange.upperBound...])
            if trailing.isEmpty && !isFinal {
                return prefix
            }
            return prefix + filterVisibleBareToolCandidate(trailing, isFinal: isFinal)
        }
        if chunk.contains("<think>") || activeThinkClose != nil {
            if !bareToolHoldback.isEmpty {
                let prefix = bareToolHoldback
                bareToolHoldback = ""
                return prefix + chunk
            }
            return chunk
        }
        return filterVisibleBareToolCandidate(chunk, isFinal: isFinal)
    }

    private mutating func filterVisibleBareToolCandidate(_ chunk: String, isFinal: Bool) -> String {
        bareToolHoldback += chunk
        let candidate = bareToolHoldback
        if isFinal {
            bareToolHoldback = ""
            if ServeToolCodec.isBareToolNameReply(candidate, allowedToolNames: suppressibleToolNames) {
                return ""
            }
            if !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                emittedAnyVisibleProse = true
            }
            return candidate
        }

        let trimmedLead = candidate.drop(while: { $0.isWhitespace || $0 == "`" })
        if trimmedLead.isEmpty {
            return ""
        }
        let body = String(trimmedLead)
        if !body.contains("\n") {
            let cleanBody = body.trimmingCharacters(in: CharacterSet(charactersIn: "` :.;() \t"))
            let couldBeBareTool = suppressibleToolNames.contains { name in
                name.hasPrefix(cleanBody) || cleanBody == name
            }
            if couldBeBareTool && body.count <= 96 {
                return ""
            }
        }
        bareToolHoldback = ""
        emittedAnyVisibleProse = true
        return candidate
    }

    private mutating func drain(isFinal: Bool) -> String {
        var out = ""
        while !buffer.isEmpty && !suppressedForToolCall {
            if let closeTag = activeThinkClose {
                if let r = buffer.range(of: closeTag) {
                    let body = String(buffer[..<r.lowerBound])
                    buffer.removeSubrange(..<r.upperBound)
                    out += body + (normalizeThinkingTags ? "</think>" : closeTag)
                    activeThinkClose = nil
                    if closeTag == "<|eom|>" { atMessageBoundary = true }
                    continue
                }
                let keep = isFinal ? 0 : Self.partialSuffixLength(buffer, tag: closeTag)
                let emitLen = buffer.count - keep
                guard emitLen > 0 else { return out }
                let idx = buffer.index(buffer.startIndex, offsetBy: emitLen)
                out += String(buffer[..<idx])
                buffer.removeSubrange(..<idx)
                return out
            }

            // 1b. At a Muse Glimmer message boundary (start of turn, or immediately after
            // `<|start|>assistant` / `<|eom|>`), inspect `to=<recipient><|message|>` headers
            // before emitting text so dynamic tool recipients (`to=run_bash<|message|>`) never flash.
            if atMessageBoundary {
                let boundaryPrefix = buffer.hasPrefix(" to=") ? " to=" : (buffer.hasPrefix("to=") ? "to=" : nil)
                if let bp = boundaryPrefix {
                    let afterEq = buffer.index(buffer.startIndex, offsetBy: bp.count)
                    if let msgRange = buffer.range(of: "<|message|>", range: afterEq..<buffer.endIndex) {
                        let recipient = String(buffer[afterEq..<msgRange.lowerBound])
                        let validRecipient = !recipient.isEmpty
                            && recipient.count <= 256
                            && !recipient.contains(where: { $0.isWhitespace || $0 == "<" || $0 == ">" })
                        if validRecipient {
                            if recipient == "self" {
                                buffer.removeSubrange(..<msgRange.upperBound)
                                out += normalizeThinkingTags ? "<think>" : "\(bp)self<|message|>"
                                activeThinkClose = "<|eom|>"
                                atMessageBoundary = false
                                continue
                            } else if recipient == "user" || recipient == "commentary" {
                                buffer.removeSubrange(..<msgRange.upperBound)
                                atMessageBoundary = false
                                continue
                            } else {
                                if enableToolHoldback {
                                    suppressedForToolCall = true
                                    heldJSON = buffer
                                    buffer = ""
                                    return out
                                } else {
                                    buffer.removeSubrange(..<msgRange.upperBound)
                                    atMessageBoundary = false
                                    continue
                                }
                            }
                        }
                    } else if !isFinal {
                        let rest = buffer[afterEq...]
                        let partialHeader = rest.count <= 268
                            && !rest.contains(where: { $0.isWhitespace })
                        if partialHeader {
                            return out
                        }
                    }
                } else if !isFinal && (" to=".hasPrefix(buffer) || "to=".hasPrefix(buffer)) {
                    return out
                }
            }

            guard let advanced = stripEarliestFramingOrAdvance(&out, isFinal: isFinal), advanced else {
                return out
            }
        }
        return out
    }

    private mutating func stripEarliestFramingOrAdvance(_ out: inout String, isFinal: Bool) -> Bool? {
        enum Event {
            case thinkOpen(Range<String.Index>, close: String, rawOpen: String)
            case toolStart(Range<String.Index>)
            case framing(Range<String.Index>)
            case maybeFence(Range<String.Index>)
            case maybeBareJSON(Range<String.Index>)
        }

        var best: (pos: String.Index, event: Event)? = nil
        func consider(_ pos: String.Index, _ ev: Event) {
            if best == nil || pos < best!.pos {
                best = (pos, ev)
            }
        }

        for pair in Self.thinkPairs {
            if let r = buffer.range(of: pair.open) {
                consider(r.lowerBound, .thinkOpen(r, close: pair.close, rawOpen: pair.open))
            }
        }
        if enableToolHoldback {
            for marker in Self.toolStartMarkers {
                if let r = buffer.range(of: marker) {
                    consider(r.lowerBound, .toolStart(r))
                }
            }
            if let r = buffer.range(of: "```json") {
                consider(r.lowerBound, .maybeFence(r))
            }
            if let r = Self.findLineLeadingBrace(in: buffer) {
                consider(r.lowerBound, .maybeBareJSON(r))
            }
        }
        for tok in ServeToolCodec.framingTokens {
            if let r = buffer.range(of: tok) {
                consider(r.lowerBound, .framing(r))
            }
        }

        if let found = best {
            let prefix = String(buffer[..<found.pos])
            if !prefix.isEmpty {
                out += prefix
                atMessageBoundary = false
                buffer.removeSubrange(..<found.pos)
                return true
            }
            switch found.event {
            case .thinkOpen(let r, let close, let rawOpen):
                buffer.removeSubrange(..<r.upperBound)
                out += normalizeThinkingTags ? "<think>" : rawOpen
                activeThinkClose = close
                atMessageBoundary = false
                return true

            case .toolStart:
                suppressedForToolCall = true
                heldJSON = buffer
                buffer = ""
                return false

            case .framing(let r):
                let matched = String(buffer[r])
                // A call after some text is `<|message_model|>name<|content_invoke_tool_json|>`: hold the
                // name until it's clear, or it ends up in the reply.
                if enableToolHoldback, !isFinal, matched == "<|message_model|>" {
                    let after = buffer[r.upperBound...]
                    let name = after.prefix { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
                    let rest = after[name.endIndex...]
                    let marker = "<|content_invoke_tool_json|>"
                    if name.count <= 96, marker.hasPrefix(rest) || rest.hasPrefix(marker) {
                        guard rest.hasPrefix(marker) else { return nil }
                        suppressedForToolCall = true
                        heldJSON = buffer
                        buffer = ""
                        return false
                    }
                }
                buffer.removeSubrange(..<r.upperBound)
                if matched == "<|start|>assistant" || matched == "<|eom|>" {
                    atMessageBoundary = true
                } else {
                    atMessageBoundary = false
                }
                return true

            case .maybeFence:
                var after = buffer.dropFirst("```json".count).drop(while: \.isWhitespace)
                if after.isEmpty && !isFinal {
                    return nil
                }
                if after.first == "[" {
                    after = after.dropFirst().drop(while: \.isWhitespace)
                    if after.isEmpty && !isFinal { return nil }
                }
                if after.first == "{" {
                    after = after.dropFirst().drop(while: \.isWhitespace)
                    if after.isEmpty && !isFinal { return nil }
                    let sample = String(after.prefix(12))
                    if sample.hasPrefix("\"name\"") {
                        suppressedForToolCall = true
                        heldJSON = buffer
                        buffer = ""
                        return false
                    }
                    if !isFinal && "\"name\"".hasPrefix(sample) {
                        return nil
                    }
                }
                let idx = buffer.index(buffer.startIndex, offsetBy: "```json".count)
                out += String(buffer[..<idx])
                buffer.removeSubrange(..<idx)
                return true

            case .maybeBareJSON:
                let after = buffer.dropFirst().drop(while: \.isWhitespace)
                if after.isEmpty && !isFinal {
                    return nil
                }
                let sample = String(after.prefix(12))
                if sample.hasPrefix("\"name\"") {
                    suppressedForToolCall = true
                    heldJSON = buffer
                    buffer = ""
                    return false
                }
                if !isFinal && "\"name\"".hasPrefix(sample) {
                    return nil
                }
                let idx = buffer.index(after: buffer.startIndex)
                out += String(buffer[..<idx])
                buffer.removeSubrange(..<idx)
                return true
            }
        }

        var keep = 0
        if !isFinal {
            var allTags = Self.thinkPairs.map(\.open) + ServeToolCodec.framingTokens
            if enableToolHoldback {
                allTags += Self.toolStartMarkers + ["```json"]
            }
            keep = allTags.map { Self.partialSuffixLength(buffer, tag: $0) }.max() ?? 0
            if enableToolHoldback && buffer.last == "{" {
                keep = max(keep, 1)
            }
        }
        let emitLen = buffer.count - keep
        guard emitLen > 0 else { return nil }
        let idx = buffer.index(buffer.startIndex, offsetBy: emitLen)
        out += String(buffer[..<idx])
        atMessageBoundary = false
        buffer.removeSubrange(..<idx)
        return nil
    }

    private static func findLineLeadingBrace(in text: String) -> Range<String.Index>? {
        var i = text.startIndex
        var atLineStart = true
        while i < text.endIndex {
            let ch = text[i]
            if ch == "\n" || ch == "\r" {
                atLineStart = true
            } else if ch == " " || ch == "\t" {
                // keep atLineStart unchanged
            } else if ch == "{" && atLineStart {
                return i..<text.index(after: i)
            } else {
                atLineStart = false
            }
            i = text.index(after: i)
        }
        return nil
    }

    private static func partialSuffixLength(_ text: String, tag: String) -> Int {
        let maxLen = min(text.count, tag.count - 1)
        guard maxLen > 0 else { return 0 }
        for len in stride(from: maxLen, through: 1, by: -1) {
            if text.hasSuffix(String(tag.prefix(len))) {
                return len
            }
        }
        return 0
    }
}

// MARK: - Coding-Agent Harness Configuration (Pi & Goose)

enum HarnessConfig {
    #if os(Windows)
    private static let defaultIsWindows = true
    #else
    private static let defaultIsWindows = false
    #endif

    static func defaultPiModelsPath() -> String {
        // Pi resolves ~ from $HOME, as Node does.
        let home = userHomeDirectory()
        return ((home as NSString)
            .appendingPathComponent(".pi/agent") as NSString)
            .appendingPathComponent("models.json")
    }

    /// Resolves Goose's custom provider file path for `desert-ant.json`:
    /// - `GOOSE_PATH_ROOT` (when absolute): `<root>/config/custom_providers/desert-ant.json`
    /// - Windows: `%APPDATA%\Block\goose\config\custom_providers\desert-ant.json`
    /// - macOS / Linux: `${XDG_CONFIG_HOME:-~/.config}/goose/custom_providers/desert-ant.json`
    static func defaultGooseProviderPath(
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = userHomeDirectory(),
        isWindows: Bool = defaultIsWindows
    ) -> String {
        let sep = isWindows ? "\\" : "/"
        func join(_ base: String, _ parts: [String]) -> String {
            var out = base
            while out.count > 1 && (out.hasSuffix("/") || out.hasSuffix("\\")) {
                out.removeLast()
            }
            for part in parts {
                out += sep + part
            }
            return out
        }
        func isAbsolutePath(_ raw: String) -> Bool {
            if isWindows {
                if raw.hasPrefix("\\\\") { return true }
                let chars = Array(raw)
                return chars.count >= 3
                    && chars[0].isASCII && chars[0].isLetter
                    && chars[1] == ":"
                    && (chars[2] == "\\" || chars[2] == "/")
            }
            return raw.hasPrefix("/")
        }

        if let root = env["GOOSE_PATH_ROOT"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !root.isEmpty,
           isAbsolutePath(root) {
            return join(root, ["config", "custom_providers", "desert-ant.json"])
        }
        if isWindows {
            let appData = env["APPDATA"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = (appData?.isEmpty == false) ? appData! : join(homeDirectory, ["AppData", "Roaming"])
            return join(base, ["Block", "goose", "config", "custom_providers", "desert-ant.json"])
        }
        let xdg = env["XDG_CONFIG_HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let configBase: String
        if let xdg, !xdg.isEmpty, isAbsolutePath(xdg) {
            configBase = xdg
        } else {
            configBase = join(homeDirectory, [".config"])
        }
        return join(configBase, ["goose", "custom_providers", "desert-ant.json"])
    }

    /// Writes or updates the `"desert-ant"` custom OpenAI-compatible provider in `~/.pi/agent/models.json`
    /// while preserving all other providers already configured by the user.
    @discardableResult
    static func configurePi(
        baseURL: String,
        activeModelID: String,
        contextWindow: Int,
        extraDir: String? = nil,
        modelsFilePath: String = defaultPiModelsPath()
    ) throws -> String {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: modelsFilePath).resolvingSymlinksInPath()
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        var root = try JSONConfigFile.loadObject(at: target.path)
        var providers = (root["providers"] as? [String: Any]) ?? [:]

        // List active model first plus all other cached curated models so Pi's model switcher sees them.
        var modelEntries: [[String: Any]] = []
        var seen: Set<String> = []
        func appendModel(id: String, name: String, ctx: Int, reasoning: Bool) {
            guard !seen.contains(id) else { return }
            seen.insert(id)
            modelEntries.append([
                "id": id,
                "name": "\(name) (local)",
                "reasoning": reasoning,
                "input": ["text"],
                "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0],
                "contextWindow": ctx,
                "maxTokens": LLMRuntime.usableContextBudget(ctx),
            ])
        }

        let activeEntry = LLMCatalog.resolve(activeModelID)
        appendModel(
            id: activeModelID,
            name: activeEntry?.displayName ?? activeModelID,
            ctx: contextWindow,
            reasoning: activeModelID.contains("qwen") || activeModelID.contains("gemma") || activeModelID.contains("inkling") || activeModelID.contains("glimmer")
        )
        for (entry, _) in LLMCatalog.cachedModels(extraDir: extraDir) {
            appendModel(
                id: entry.id,
                name: entry.displayName,
                ctx: contextWindow,
                reasoning: entry.id.contains("qwen") || entry.id.contains("gemma") || entry.id.contains("inkling") || entry.id.contains("glimmer")
            )
        }

        let cleanBase = trimTrailingSlash(baseURL)
        providers["desert-ant"] = [
            "baseUrl": "\(cleanBase)/v1",
            "apiKey": "local",
            "api": "openai-completions",
            "compat": [
                "supportsStore": false,
                "supportsDeveloperRole": false,
                "supportsReasoningEffort": false,
                "maxTokensField": "max_tokens",
            ],
            "models": modelEntries,
        ]
        root["providers"] = providers

        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try WorkspaceScope.writeAtomically(data, to: target)
        return modelsFilePath
    }

    /// Writes or updates Goose's declarative custom provider file (`desert-ant.json`) in
    /// `~/.config/goose/custom_providers/` (or `%APPDATA%\Block\goose\config\custom_providers\`
    /// on Windows) without touching any other provider file.
    @discardableResult
    static func configureGoose(
        baseURL: String,
        activeModelID: String,
        contextWindow: Int,
        extraDir: String? = nil,
        providerFilePath: String = defaultGooseProviderPath()
    ) throws -> String {
        let fm = FileManager.default
        let target = URL(fileURLWithPath: providerFilePath).resolvingSymlinksInPath()
        try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)

        var root = try JSONConfigFile.loadObject(at: target.path)

        // List active model first plus cached curated models with context_limit so Goose has
        // context windows ready immediately alongside dynamic /v1/models discovery.
        var modelEntries: [[String: Any]] = []
        var seen: Set<String> = []
        func appendModel(id: String, ctx: Int) {
            guard !seen.contains(id) else { return }
            seen.insert(id)
            var item: [String: Any] = ["name": id]
            if ctx > 0 {
                item["context_limit"] = ctx
            }
            modelEntries.append(item)
        }

        appendModel(id: activeModelID, ctx: contextWindow)
        for (entry, _) in LLMCatalog.cachedModels(extraDir: extraDir) {
            appendModel(id: entry.id, ctx: contextWindow)
        }

        let cleanBase = trimTrailingSlash(baseURL)
        root["name"] = "desert-ant"
        root["engine"] = "openai"
        root["display_name"] = "Desert Ant"
        root["description"] = "Local models running on device with Desert Ant CLI"
        root["api_key_env"] = ""
        root["base_url"] = "\(cleanBase)/v1/chat/completions"
        root["requires_auth"] = false
        root["dynamic_models"] = true
        root["supports_streaming"] = true
        root["skip_canonical_filtering"] = true
        root["models"] = modelEntries

        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writePrivateAtomically(data, to: target)
        return providerFilePath
    }

    /// Returns true only for plain HTTP URLs whose host is strictly loopback (`127.x.y.z`,
    /// `localhost`, or `::1`), rejecting LAN, Tailscale, and lookalike DNS hosts.
    static func isLoopbackURL(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "http",
              var host = comps.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        if host == "localhost" || host == "::1" {
            return true
        }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4,
           let first = UInt8(octets[0]), first == 127,
           UInt8(octets[1]) != nil,
           UInt8(octets[2]) != nil,
           UInt8(octets[3]) != nil {
            return true
        }
        return false
    }

    static func healthURL(forLoopbackURL rawURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLoopbackURL(trimmed), var comps = URLComponents(string: trimmed) else {
            return nil
        }
        comps.path = "/health"
        comps.query = nil
        comps.fragment = nil
        return comps.url
    }

    static func isLoopbackDesertAntServerAlive(_ rawURL: String, timeout: TimeInterval = 0.25) -> Bool {
        guard let url = healthURL(forLoopbackURL: rawURL) else { return false }
        let timeout = timeout.asURLTimeout
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        final class ProbeBox: @unchecked Sendable {
            var alive = false
        }
        let box = ProbeBox()
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: request) { _, response, _ in
            if let http = response as? HTTPURLResponse,
               http.statusCode == 200,
               http.value(forHTTPHeaderField: "X-Desert-Ant-Server") == "1" {
                box.alive = true
            }
            sem.signal()
        }
        task.resume()
        if sem.wait(timeout: .now() + timeout + 0.05) == .timedOut {
            task.cancel()
            return false
        }
        return box.alive
    }

    /// Refreshes only the `baseUrl` / `base_url` field in already-existing local loopback
    /// Desert Ant entries for Pi and Goose when `da serve` binds a loopback port.
    /// Never creates missing files, never touches other providers, never hijacks a port
    /// where a Desert Ant server is still answering `/health`, and never overwrites
    /// custom LAN, Tailscale, or remote URLs.
    @discardableResult
    static func syncLoopbackConfigs(
        baseURL: String,
        syncPi: Bool = true,
        syncGoose: Bool = true,
        piModelsPath: String = defaultPiModelsPath(),
        gooseProviderPath: String = defaultGooseProviderPath(),
        isServerAlive: (String) -> Bool = { isLoopbackDesertAntServerAlive($0) }
    ) -> [String] {
        guard isLoopbackURL(baseURL) else { return [] }
        let cleanBase = trimTrailingSlash(baseURL)
        var probeCache: [String: Bool] = [:]
        let cachedProbe: (String) -> Bool = { rawURL in
            let key = healthURL(forLoopbackURL: rawURL)?.absoluteString ?? rawURL
            if let cached = probeCache[key] { return cached }
            let alive = isServerAlive(rawURL)
            probeCache[key] = alive
            return alive
        }
        var updated: [String] = []

        if syncPi, syncPiLoopbackURL(
            targetBaseURL: "\(cleanBase)/v1",
            modelsFilePath: piModelsPath,
            isServerAlive: cachedProbe
        ) {
            updated.append("Pi")
        }
        if syncGoose, syncGooseLoopbackURL(
            targetBaseURL: "\(cleanBase)/v1/chat/completions",
            providerFilePath: gooseProviderPath,
            isServerAlive: cachedProbe
        ) {
            updated.append("Goose")
        }
        return updated
    }

    private static func syncPiLoopbackURL(
        targetBaseURL: String,
        modelsFilePath: String,
        isServerAlive: (String) -> Bool
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: modelsFilePath) else { return false }
        let target = URL(fileURLWithPath: modelsFilePath).resolvingSymlinksInPath()
        guard fm.isWritableFile(atPath: target.path),
              fm.isWritableFile(atPath: target.deletingLastPathComponent().path),
              let data = fm.contents(atPath: target.path),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var providers = root["providers"] as? [String: Any],
              var desertAnt = providers["desert-ant"] as? [String: Any],
              let currentURL = desertAnt["baseUrl"] as? String,
              isLoopbackURL(currentURL),
              currentURL != targetBaseURL else {
            return false
        }
        if loopbackPort(currentURL) != loopbackPort(targetBaseURL), isServerAlive(currentURL) {
            return false
        }
        desertAnt["baseUrl"] = targetBaseURL
        providers["desert-ant"] = desertAnt
        root["providers"] = providers
        guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return false
        }
        do {
            try WorkspaceScope.writeAtomically(encoded, to: target)
            return true
        } catch {
            return false
        }
    }

    private static func syncGooseLoopbackURL(
        targetBaseURL: String,
        providerFilePath: String,
        isServerAlive: (String) -> Bool
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: providerFilePath) else { return false }
        let target = URL(fileURLWithPath: providerFilePath).resolvingSymlinksInPath()
        guard fm.isWritableFile(atPath: target.path),
              fm.isWritableFile(atPath: target.deletingLastPathComponent().path),
              let data = fm.contents(atPath: target.path),
              var root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let currentURL = root["base_url"] as? String,
              isLoopbackURL(currentURL),
              currentURL != targetBaseURL else {
            return false
        }
        if loopbackPort(currentURL) != loopbackPort(targetBaseURL), isServerAlive(currentURL) {
            return false
        }
        root["base_url"] = targetBaseURL
        guard let encoded = try? JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return false
        }
        do {
            try writePrivateAtomically(encoded, to: target)
            return true
        } catch {
            return false
        }
    }

    private static func loopbackPort(_ rawURL: String) -> Int? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isLoopbackURL(trimmed), let comps = URLComponents(string: trimmed) else {
            return nil
        }
        return comps.port ?? 80
    }

    private static func trimTrailingSlash(_ raw: String) -> String {
        var out = raw
        while out.hasSuffix("/") {
            out.removeLast()
        }
        return out
    }

    /// Writes `data` atomically with `0o600` permissions from file creation onward (zero
    /// world-readable window on POSIX) and resolves symlinks before writing so dotfile
    /// manager links stay intact.
    static func writePrivateAtomically(_ data: Data, to url: URL) throws {
        let target = url.resolvingSymlinksInPath()
        #if os(Windows)
        try data.write(to: target, options: .atomic)
        #else
        let parentDir = target.deletingLastPathComponent()
        let tmpName = ".\(target.lastPathComponent).tmp.\(UUID().uuidString)"
        let tmpPath = parentDir.appendingPathComponent(tmpName).path
        let targetPath = target.path

        func posixError(_ code: Int32) -> NSError {
            NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))]
            )
        }

        let fd = open(tmpPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            throw posixError(errno)
        }

        var closed = false
        var renamed = false
        defer {
            if !closed { _ = close(fd) }
            if !renamed { _ = unlink(tmpPath) }
        }

        // Enforce 0o600 regardless of process umask.
        _ = fchmod(fd, mode_t(0o600))

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count > 0 else { return }
            var written = 0
            while written < raw.count {
                #if canImport(Darwin)
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                #else
                let n = Glibc.write(fd, base.advanced(by: written), raw.count - written)
                #endif
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw posixError(err)
                }
                if n == 0 {
                    throw posixError(EIO)
                }
                written += n
            }
        }

        if close(fd) != 0 {
            closed = true
            throw posixError(errno)
        }
        closed = true

        if rename(tmpPath, targetPath) != 0 {
            throw posixError(errno)
        }
        renamed = true
        #endif
    }
}
