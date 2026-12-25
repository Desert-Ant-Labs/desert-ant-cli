import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LLM

/// Streaming OpenAI-compatible chat completions client used by `da chat` when sharing
/// a running `da serve` instance. All tools, workspace edits, approvals, and JSONL
/// transcript writes still run locally inside `da chat`.
enum ServeChatClient {
    /// Raised when the connection to `da serve` fails or drops (or a proxy reports 502/503
    /// while the server restarts). `hadPartialOutput` tells callers whether any reply text
    /// was already streamed before the drop.
    struct ConnectionLostError: Error, CustomStringConvertible, Equatable, Sendable {
        let hadPartialOutput: Bool
        let reason: String

        var description: String {
            "Lost connection to Desert Ant server: \(reason)"
        }
    }

    struct StreamResult: Sendable {
        let content: String
        let reasoning: String
        let toolCalls: [ParsedToolCall]
        let finishReason: String
        let metrics: LLMGenerationMetrics
        let cancelled: Bool
        let loopDetected: GenerationLoopDetector.Detection?

        init(
            content: String,
            reasoning: String,
            toolCalls: [ParsedToolCall],
            finishReason: String,
            metrics: LLMGenerationMetrics,
            cancelled: Bool,
            loopDetected: GenerationLoopDetector.Detection? = nil
        ) {
            self.content = content
            self.reasoning = reasoning
            self.toolCalls = toolCalls
            self.finishReason = finishReason
            self.metrics = metrics
            self.cancelled = cancelled
            self.loopDetected = loopDetected
        }
    }

    struct EncodedToolCall: Encodable, Sendable {
        struct Fn: Encodable, Sendable {
            let name: String
            let arguments: String
        }
        let id: String
        let type: String
        let function: Fn
    }

    struct WireImageURL: Encodable, Sendable {
        let url: String
    }

    struct WireContentPart: Encodable, Sendable {
        let type: String
        let text: String?
        let image_url: WireImageURL?

        static func text(_ value: String) -> WireContentPart {
            WireContentPart(type: "text", text: value, image_url: nil)
        }

        static func imageURL(_ dataURL: String) -> WireContentPart {
            WireContentPart(type: "image_url", text: nil, image_url: WireImageURL(url: dataURL))
        }
    }

    enum WireContent: Encodable, Sendable {
        case text(String)
        case parts([WireContentPart])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let s):
                try container.encode(s)
            case .parts(let parts):
                try container.encode(parts)
            }
        }
    }

    struct WireMessage: Encodable, Sendable {
        let role: String
        let content: WireContent?
        let tool_call_id: String?
        let name: String?
        let tool_calls: [EncodedToolCall]?
    }

    private struct WireTool: Encodable {
        struct Fn: Encodable {
            let name: String
            let description: String?
            let parameters: ToolJSONValue?
        }
        let type: String
        let function: Fn
    }

    private static func toolChoice(
        _ plain: String?,
        mustCallOneOf: [String],
        allowedToolsAuto: [String],
        replyWithText: Bool,
        supportsAllowedTools: Bool
    ) -> WireToolChoice {
        if !mustCallOneOf.isEmpty || replyWithText {
            if supportsAllowedTools { return .allowed(names: mustCallOneOf, required: !mustCallOneOf.isEmpty) }
            return .named(mustCallOneOf.isEmpty ? "none" : "required")
        }
        if !allowedToolsAuto.isEmpty && supportsAllowedTools {
            return .allowed(names: allowedToolsAuto, required: false)
        }
        return .named(plain ?? "auto")
    }

    /// Either a plain choice such as `auto`, or an OpenAI `allowed_tools` restriction (`required` or `auto`).
    private enum WireToolChoice: Encodable {
        case named(String)
        case allowed(names: [String], required: Bool)

        func encode(to encoder: Encoder) throws {
            switch self {
            case .named(let name):
                var c = encoder.singleValueContainer()
                try c.encode(name)
            case .allowed(let names, let required):
                struct Body: Encodable {
                    struct Allowed: Encodable {
                        struct Tool: Encodable {
                            struct Fn: Encodable { let name: String }
                            var type = "function"
                            let function: Fn
                        }
                        let mode: String
                        let tools: [Tool]
                    }
                    var type = "allowed_tools"
                    let allowed_tools: Allowed
                }
                let mode = (required && !names.isEmpty) ? "required" : "auto"
                try Body(allowed_tools: .init(mode: mode, tools: names.map { .init(function: .init(name: $0)) })).encode(to: encoder)
            }
        }
    }

    private struct ChatCompletionBody: Encodable {
        let model: String
        let messages: [WireMessage]
        let stream: Bool
        let temperature: Float
        let seed: UInt64
        let max_tokens: Int?
        let tools: [WireTool]?
        let tool_choice: WireToolChoice?
        let reasoning_effort: String?
        let max_reasoning_tokens: Int?
        let prompt_only: Bool?
    }

    private struct SSEChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                struct ToolCallDelta: Decodable {
                    struct FunctionDelta: Decodable {
                        let name: String?
                        let arguments: String?
                    }
                    let index: Int?
                    let id: String?
                    let function: FunctionDelta?
                }
                let content: String?
                let reasoning_content: String?
                let tool_calls: [ToolCallDelta]?
            }
            let delta: Delta?
            let finish_reason: String?
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let total_tokens: Int?
        }
        struct Timings: Decodable {
            let tok_per_sec: Double?
            let prompt_tok_per_sec: Double?
            let ttft_ms: Double?
            let dirty_memory_bytes: UInt64?
        }
        struct ErrorObj: Decodable {
            let message: String?
        }
        let choices: [Choice]?
        let usage: Usage?
        let timings: Timings?
        let error: ErrorObj?
    }

    /// A server reads a message that starts with a tool result as only that result, and drops the text behind it.
    /// So a note for the model goes in a message of its own.
    static func withoutTrailingText(_ message: LLMMessage) -> [LLMMessage] {
        let close = "</tool_response>"
        guard message.role == .user, message.content.hasPrefix("<tool_response"),
              let end = message.content.range(of: close, options: .backwards) else { return [message] }
        let note = message.content[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return note.isEmpty ? [message] : [.user(String(message.content[..<end.upperBound])), .user(note)]
    }

    /// Converts local `LLMMessage` history into OpenAI wire messages.
    /// Coalesces adjacent `.user` messages so strict alternating templates (Gemma, Ministral)
    /// never receive two user messages in a row. When `latestUserImages` is non-empty, encodes
    /// the newest user message as multimodal `[{"type":"text",...}, {"type":"image_url",...}]`.
    static func toWireMessages(
        _ messages: [LLMMessage],
        latestUserImages: [ChatImageAttachments.DetectedImage] = []
    ) -> [WireMessage] {
        var coalesced: [LLMMessage] = []
        coalesced.reserveCapacity(messages.count)
        for msg in messages {
            if msg.role == .user, let last = coalesced.last, last.role == .user {
                let joined = last.content.isEmpty ? msg.content
                    : (msg.content.isEmpty ? last.content : "\(last.content)\n\n\(msg.content)")
                coalesced[coalesced.count - 1] = .user(joined)
            } else {
                coalesced.append(msg)
            }
        }

        coalesced = coalesced.flatMap(Self.withoutTrailingText)

        let lastUserIdx = latestUserImages.isEmpty
            ? nil
            : coalesced.lastIndex(where: { $0.role == .user && !$0.content.hasPrefix("<tool_response") })

        return coalesced.enumerated().map { idx, msg in
            let role: String
            switch msg.role {
            case .system: role = "system"
            case .user: role = "user"
            case .assistant: role = "assistant"
            }

            let wireContent: WireContent
            if idx == lastUserIdx, !latestUserImages.isEmpty {
                var parts: [WireContentPart] = [.text(msg.content)]
                for img in latestUserImages {
                    if let url = img.dataURL() {
                        parts.append(.imageURL(url))
                    }
                }
                wireContent = parts.count > 1 ? .parts(parts) : .text(msg.content)
            } else {
                wireContent = .text(msg.content)
            }

            return WireMessage(
                role: role,
                content: wireContent,
                tool_call_id: nil,
                name: nil,
                tool_calls: nil
            )
        }
    }

    /// Streams one completion round from `POST <baseURL>/v1/chat/completions`.
    /// Cancels the underlying HTTP task promptly when `isCancelled()` becomes true.
    static func streamCompletion(
        baseURL: String,
        modelSpec: String,
        messages: [WireMessage],
        tools: [ServeToolDefinition],
        toolChoice: String? = nil,
        mustCallOneOf: [String] = [],
        allowedToolsAuto: [String] = [],
        replyWithText: Bool = false,
        supportsAllowedTools: Bool = true,
        maxTokens: Int?,
        temperature: Float,
        seed: UInt64,
        noThink: Bool,
        reasoningEffort: String? = nil,
        maxReasoningTokens: Int? = nil,
        promptOnly: Bool = false,
        backendName: String,
        isCancelled: @escaping @Sendable () -> Bool,
        onPhase: (@Sendable (String) -> Void)? = nil,
        onLoopDetected: (@Sendable (GenerationLoopDetector.Detection) -> Void)? = nil,
        onReasoningDelta: @escaping @Sendable (String) -> Void,
        onContentDelta: @escaping @Sendable (String) -> Void
    ) async throws -> StreamResult {
        guard let url = URL(string: "\(baseURL)/v1/chat/completions") else {
            throw RunError("Invalid server URL: \(baseURL)")
        }

        let wireTools: [WireTool]? = tools.isEmpty ? nil : tools.map {
            WireTool(
                type: "function",
                function: .init(name: $0.name, description: $0.description, parameters: $0.parameters)
            )
        }
        let body = ChatCompletionBody(
            model: modelSpec,
            messages: messages,
            stream: true,
            temperature: temperature,
            seed: seed,
            max_tokens: maxTokens,
            tools: wireTools,
            tool_choice: wireTools == nil ? nil : Self.toolChoice(
                toolChoice,
                mustCallOneOf: mustCallOneOf,
                allowedToolsAuto: allowedToolsAuto,
                replyWithText: replyWithText,
                supportsAllowedTools: supportsAllowedTools
            ),
            reasoning_effort: noThink ? "none" : reasoningEffort,
            max_reasoning_tokens: maxReasoningTokens,
            prompt_only: promptOnly ? true : nil
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.withoutEscapingSlashes]
        let encodedBody = try enc.encode(body)

        var request = URLRequest(url: url, timeoutInterval: 600)
        request.httpMethod = "POST"
        request.httpBody = encodedBody
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let delegate = SSEStreamDelegate(
            backendName: backendName,
            isCancelled: isCancelled,
            onPhase: onPhase,
            onLoopDetected: onLoopDetected,
            onReasoningDelta: onReasoningDelta,
            onContentDelta: onContentDelta
        )
        return try await delegate.run(request: request)
    }

    private final class SSEStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let backendName: String
        private let isCancelledCheck: @Sendable () -> Bool
        private let onPhase: (@Sendable (String) -> Void)?
        private let onLoopDetected: (@Sendable (GenerationLoopDetector.Detection) -> Void)?
        private let onReasoningDelta: @Sendable (String) -> Void
        private let onContentDelta: @Sendable (String) -> Void

        private var continuation: CheckedContinuation<StreamResult, Error>?
        private var session: URLSession?
        private var task: URLSessionDataTask?
        private var cancelPollTimer: DispatchSourceTimer?
        private var statusCode: Int = 200
        private var errorBody = Data()
        private var lineBuffer = Data()
        private var contentText = ""
        private var reasoningText = ""
        private var finishReason = "stop"
        private var sawStreamEnd = false
        private var promptTokens = 0
        private var completionTokens = 0
        private var decodeTokPerSec = 0.0
        private var promptTokPerSec = 0.0
        private var ttftMs = 0.0
        private var dirtyMemoryBytes: UInt64 = 0
        private var streamError: String?
        private var cancelledByUser = false
        private var detectedLoop: GenerationLoopDetector.Detection?
        private var startedAt = Date().timeIntervalSinceReferenceDate
        private var firstTokenAt: TimeInterval?

        private struct PartialToolCall {
            var id: String = ""
            var name: String = ""
            var arguments: String = ""
        }
        private var partialToolCalls: [Int: PartialToolCall] = [:]

        init(
            backendName: String,
            isCancelled: @escaping @Sendable () -> Bool,
            onPhase: (@Sendable (String) -> Void)? = nil,
            onLoopDetected: (@Sendable (GenerationLoopDetector.Detection) -> Void)? = nil,
            onReasoningDelta: @escaping @Sendable (String) -> Void,
            onContentDelta: @escaping @Sendable (String) -> Void
        ) {
            self.backendName = backendName
            self.isCancelledCheck = isCancelled
            self.onPhase = onPhase
            self.onLoopDetected = onLoopDetected
            self.onReasoningDelta = onReasoningDelta
            self.onContentDelta = onContentDelta
        }

        func run(request: URLRequest) async throws -> StreamResult {
            try await withCheckedThrowingContinuation { cont in
                lock.withLock {
                    continuation = cont
                    startedAt = Date().timeIntervalSinceReferenceDate
                }
                if LocalHTTPStream.canSend(request) {
                    Thread.detachNewThread { self.runLocally(request) }
                    return
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 600
                config.timeoutIntervalForResource = 3600
                let s = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                let t = s.dataTask(with: request)
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
                timer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    if self.isCancelledCheck() {
                        self.cancelFromUser()
                    }
                }
                lock.withLock {
                    session = s
                    task = t
                    cancelPollTimer = timer
                }
                timer.resume()
                t.resume()
            }
        }

        private func runLocally(_ request: URLRequest) {
            do {
                try LocalHTTPStream.run(
                    request,
                    isCancelled: isCancelledCheck,
                    onStatus: { status in lock.withLock { statusCode = status } },
                    onData: receive
                )
                if isCancelledCheck() { cancelFromUser() }
                finish(error: nil)
            } catch {
                if isCancelledCheck() {
                    cancelFromUser()
                    finish(error: nil)
                } else {
                    finish(error: error)
                }
            }
        }

        private func cancelFromUser() {
            let activeTask: URLSessionDataTask? = lock.withLock {
                if cancelledByUser { return nil }
                cancelledByUser = true
                return task
            }
            activeTask?.cancel()
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
        ) {
            if let http = response as? HTTPURLResponse {
                lock.withLock { statusCode = http.statusCode }
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) { receive(data) }

        private func receive(_ data: Data) {
            if isCancelledCheck() {
                cancelFromUser()
                return
            }
            let status = lock.withLock { statusCode }
            if status != 200 {
                lock.withLock { errorBody.append(data) }
                return
            }

            var linesToProcess: [String] = []
            lock.withLock {
                lineBuffer.append(data)
                while let nl = lineBuffer.firstIndex(of: 0x0A) {
                    let lineData = lineBuffer[..<nl]
                    lineBuffer.removeSubrange(...nl)
                    if let line = String(data: lineData, encoding: .utf8) {
                        linesToProcess.append(line.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
                    }
                }
            }

            for line in linesToProcess {
                processSSELine(line)
            }
        }

        private func processSSELine(_ line: String) {
            if line.hasPrefix(": da-phase:") {
                let phase = line.dropFirst(": da-phase:".count).trimmingCharacters(in: .whitespaces)
                if !phase.isEmpty {
                    onPhase?(phase)
                }
                return
            }
            if line.hasPrefix(GenerationLoopDetector.sseCommentPrefix) {
                let payload = String(line.dropFirst(GenerationLoopDetector.sseCommentPrefix.count))
                if let det = GenerationLoopDetector.parseSSEComment(payload) {
                    lock.withLock {
                        detectedLoop = det
                        sawStreamEnd = true
                    }
                    onLoopDetected?(det)
                }
                return
            }
            guard line.hasPrefix("data:") else { return }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard !payload.isEmpty else { return }
            if payload == "[DONE]" {
                lock.withLock { sawStreamEnd = true }
                return
            }
            guard let chunk = try? JSONDecoder().decode(SSEChunk.self, from: Data(payload.utf8)) else {
                return
            }

            if let errMsg = chunk.error?.message, !errMsg.isEmpty {
                lock.withLock { streamError = errMsg }
                return
            }

            if let u = chunk.usage {
                lock.withLock {
                    if let p = u.prompt_tokens { promptTokens = p }
                    if let c = u.completion_tokens { completionTokens = c }
                }
            }
            if let t = chunk.timings {
                lock.withLock {
                    if let v = t.tok_per_sec { decodeTokPerSec = v }
                    if let v = t.prompt_tok_per_sec { promptTokPerSec = v }
                    if let v = t.ttft_ms { ttftMs = v }
                    if let v = t.dirty_memory_bytes { dirtyMemoryBytes = v }
                }
            }

            guard let choice = chunk.choices?.first else { return }
            if let fr = choice.finish_reason, !fr.isEmpty {
                lock.withLock {
                    finishReason = fr
                    sawStreamEnd = true
                }
            }
            guard let delta = choice.delta else { return }
            if let r = delta.reasoning_content, !r.isEmpty {
                lock.withLock {
                    if firstTokenAt == nil { firstTokenAt = Date().timeIntervalSinceReferenceDate }
                    reasoningText += r
                }
                onReasoningDelta(r)
                if isCancelledCheck() {
                    cancelFromUser()
                    return
                }
            }
            if let c = delta.content, !c.isEmpty {
                lock.withLock {
                    if firstTokenAt == nil { firstTokenAt = Date().timeIntervalSinceReferenceDate }
                    contentText += c
                }
                onContentDelta(c)
                if isCancelledCheck() {
                    cancelFromUser()
                    return
                }
            }
            if let tcs = delta.tool_calls {
                lock.withLock {
                    for tc in tcs {
                        let idx = tc.index ?? 0
                        var cur = partialToolCalls[idx] ?? PartialToolCall()
                        if let id = tc.id, !id.isEmpty { cur.id = id }
                        if let name = tc.function?.name, !name.isEmpty { cur.name += name }
                        if let args = tc.function?.arguments, !args.isEmpty { cur.arguments += args }
                        partialToolCalls[idx] = cur
                    }
                }
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish(error: error) }

        private func finish(error: Error?) {
            let (cont, timer, sess, result) = lock.withLock { () -> (CheckedContinuation<StreamResult, Error>?, DispatchSourceTimer?, URLSession?, Result<StreamResult, Error>) in
                let c = continuation
                continuation = nil
                let tm = cancelPollTimer
                cancelPollTimer = nil
                let s = self.session
                self.session = nil
                self.task = nil

                if !lineBuffer.isEmpty, let tail = String(data: lineBuffer, encoding: .utf8) {
                    lineBuffer.removeAll()
                    let trimmed = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("data:") {
                        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" {
                            sawStreamEnd = true
                        } else if !payload.isEmpty,
                           let chunk = try? JSONDecoder().decode(SSEChunk.self, from: Data(payload.utf8)) {
                            if let u = chunk.usage {
                                if let p = u.prompt_tokens { promptTokens = p }
                                if let g = u.completion_tokens { completionTokens = g }
                            }
                            if let t = chunk.timings {
                                if let v = t.tok_per_sec { decodeTokPerSec = v }
                                if let v = t.prompt_tok_per_sec { promptTokPerSec = v }
                                if let v = t.ttft_ms { ttftMs = v }
                                if let v = t.dirty_memory_bytes { dirtyMemoryBytes = v }
                            }
                            if let fr = chunk.choices?.first?.finish_reason, !fr.isEmpty {
                                finishReason = fr
                                sawStreamEnd = true
                            }
                        }
                    }
                }

                let hadPartial = !contentText.isEmpty || !reasoningText.isEmpty

                if statusCode != 200 {
                    let bodyStr = String(data: errorBody, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let msg = Self.extractErrorMessage(from: bodyStr) ?? "Server returned HTTP \(statusCode)."
                    if statusCode == 502 || statusCode == 503 {
                        return (c, tm, s, .failure(ConnectionLostError(hadPartialOutput: hadPartial, reason: msg)))
                    }
                    return (c, tm, s, .failure(RunError(msg)))
                }

                if let streamErr = streamError {
                    return (c, tm, s, .failure(RunError(streamErr)))
                }

                if let err = error, !cancelledByUser {
                    return (c, tm, s, .failure(ConnectionLostError(hadPartialOutput: hadPartial, reason: (err as? RunError)?.description ?? err.localizedDescription)))
                }

                if !cancelledByUser && !sawStreamEnd {
                    return (c, tm, s, .failure(ConnectionLostError(hadPartialOutput: hadPartial, reason: "Server closed the connection before finishing the response.")))
                }

                let now = Date().timeIntervalSinceReferenceDate
                let elapsed = max(0.001, now - startedAt)
                let computedTTFT = ttftMs > 0 ? ttftMs : ((firstTokenAt ?? now) - startedAt) * 1000.0
                let estCompletion = completionTokens > 0
                    ? completionTokens
                    : max(0, (contentText.count + reasoningText.count) / 4)
                let computedSpeed = decodeTokPerSec > 0 ? decodeTokPerSec : Double(estCompletion) / elapsed

                let parsedCalls: [ParsedToolCall] = partialToolCalls.keys.sorted().compactMap { idx -> ParsedToolCall? in
                    guard let tc = partialToolCalls[idx], !tc.name.isEmpty else { return nil }
                    let callID = tc.id.isEmpty ? "call_\(UUID().uuidString.prefix(8))" : tc.id
                    let argData = Data(tc.arguments.utf8)
                    let argValue = ToolJSONValue.parsePreservingNumbers(argData) ?? .object([:])
                    let argOrder = ToolJSONValue.parseOrderedTopLevelKeys(argData)
                    return ParsedToolCall(id: callID, name: tc.name, arguments: argValue, argumentOrder: argOrder)
                }

                let metrics = LLMGenerationMetrics(
                    promptTokens: promptTokens,
                    generatedTokens: estCompletion,
                    prefillSeconds: max(0, computedTTFT / 1000.0),
                    decodeSeconds: elapsed,
                    ttftMs: computedTTFT,
                    promptTokPerSec: promptTokPerSec,
                    decodeTokPerSec: computedSpeed,
                    dirtyMemoryBytes: dirtyMemoryBytes,
                    stopped: cancelledByUser || finishReason == "stop" || finishReason == "tool_calls",
                    speculative: false,
                    backend: backendName
                )

                return (c, tm, s, .success(StreamResult(
                    content: contentText,
                    reasoning: reasoningText,
                    toolCalls: parsedCalls,
                    finishReason: cancelledByUser ? "stopped" : finishReason,
                    metrics: metrics,
                    cancelled: cancelledByUser,
                    loopDetected: detectedLoop
                )))
            }

            timer?.cancel()
            sess?.finishTasksAndInvalidate()
            cont?.resume(with: result)
        }

        private static func extractErrorMessage(from body: String) -> String? {
            guard !body.isEmpty else { return nil }
            if let data = body.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty {
                return msg
            }
            return body
        }
    }
}
