import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import DesertAntCLI

final class MCPServerTests: XCTestCase {

    // MARK: - Helpers

    private func decodeJSON(_ text: String) throws -> [String: ToolJSONValue] {
        let parsed = try XCTUnwrap(ToolJSONValue.fromJSONString(text), "Invalid JSON: \(text)")
        return try XCTUnwrap(parsed.objectValue, "Expected JSON object: \(text)")
    }

    private func decodeJSONArray(_ text: String) throws -> [ToolJSONValue] {
        let parsed = try XCTUnwrap(ToolJSONValue.fromJSONString(text), "Invalid JSON: \(text)")
        return try XCTUnwrap(parsed.arrayValue, "Expected JSON array: \(text)")
    }

    private func send(_ server: MCPServer, _ line: String) async throws -> [String: ToolJSONValue] {
        let raw = await server.handleLine(line)
        return try decodeJSON(try XCTUnwrap(raw, "Expected non-nil JSON-RPC response for: \(line)"))
    }

    private func sendArray(_ server: MCPServer, _ line: String) async throws -> [ToolJSONValue] {
        let raw = await server.handleLine(line)
        return try decodeJSONArray(try XCTUnwrap(raw, "Expected non-nil JSON-RPC batch response for: \(line)"))
    }

    // MARK: - Protocol Negotiation & Version-Gated Wire Output

    func testInitializeNegotiatesSupportedVersionsAndFallsBackToLatest() async throws {
        // 1. Client asks for 2024-11-05 -> server honors 2024-11-05 and omits 2025+ fields.
        let s2024 = MCPServerConfiguration().makeServer()
        let r2024 = try await send(s2024, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#)
        let res2024 = try XCTUnwrap(r2024["result"]?.objectValue)
        XCTAssertEqual(res2024["protocolVersion"]?.stringValue, "2024-11-05")
        XCTAssertNil(res2024["serverInfo"]?.objectValue?["title"])

        let list2024 = try await send(s2024, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let tools2024 = try XCTUnwrap(list2024["result"]?.objectValue?["tools"]?.arrayValue)
        let modelsTool2024 = try XCTUnwrap(tools2024.first { $0.objectValue?["name"]?.stringValue == "desertant_models" }?.objectValue)
        XCTAssertNil(modelsTool2024["annotations"])
        XCTAssertNil(modelsTool2024["title"])

        let call2024 = try await send(s2024, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desertant_models","arguments":{}}}"#)
        XCTAssertNil(call2024["result"]?.objectValue?["structuredContent"])

        // 2. Client asks for 2025-03-26 -> includes annotations, omits structuredContent.
        let s202503 = MCPServerConfiguration().makeServer()
        let r202503 = try await send(s202503, #"{"jsonrpc":"2.0","id":"init-1","method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#)
        XCTAssertEqual(r202503["id"]?.stringValue, "init-1")
        XCTAssertEqual(r202503["result"]?.objectValue?["protocolVersion"]?.stringValue, "2025-03-26")

        let list202503 = try await send(s202503, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let modelsTool202503 = try XCTUnwrap(
            list202503["result"]?.objectValue?["tools"]?.arrayValue?.first {
                $0.objectValue?["name"]?.stringValue == "desertant_models"
            }?.objectValue
        )
        XCTAssertEqual(modelsTool202503["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, true)
        XCTAssertEqual(modelsTool202503["annotations"]?.objectValue?["openWorldHint"]?.boolValue, false)

        // 3. Unknown future version -> falls back to latest (2025-06-18) with structuredContent & titles.
        let sLatest = MCPServerConfiguration().makeServer()
        let rLatest = try await send(sLatest, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2099-01-01"}}"#)
        let resLatest = try XCTUnwrap(rLatest["result"]?.objectValue)
        XCTAssertEqual(resLatest["protocolVersion"]?.stringValue, MCPProtocolVersion.latest)
        XCTAssertEqual(resLatest["serverInfo"]?.objectValue?["title"]?.stringValue, "Desert Ant Local AI")
        XCTAssertNotNil(resLatest["instructions"]?.stringValue)

        let callLatest = try await send(sLatest, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_models","arguments":{}}}"#)
        let structured = try XCTUnwrap(callLatest["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertNotNil(structured["hardware"]?.stringValue)
        XCTAssertNotNil(structured["llms"]?.arrayValue)
        XCTAssertNotNil(structured["specialists"]?.arrayValue)
    }

    // MARK: - JSON-RPC 2.0 Compliance & Edge Cases

    func testJSONRPCErrorCodesNotificationsAndBatches() async throws {
        let server = MCPServerConfiguration().makeServer()

        // Parse error (-32700)
        let parseErr = try await send(server, "{not valid json")
        XCTAssertEqual(parseErr["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.parseError)
        XCTAssertEqual(parseErr["id"], .null)

        // Non-object (-32600)
        let scalarErr = try await send(server, "123")
        XCTAssertEqual(scalarErr["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)

        // Empty batch (-32600)
        let emptyBatchErr = try await send(server, "[]")
        XCTAssertEqual(emptyBatchErr["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)

        // Wrong, numeric, or missing jsonrpc version (-32600)
        let badVersion = try await send(server, #"{"jsonrpc":"1.0","id":7,"method":"ping"}"#)
        XCTAssertEqual(badVersion["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)
        XCTAssertEqual(badVersion["id"]?.intValue, 7)

        let missingVersion = try await send(server, #"{"id":71,"method":"ping"}"#)
        XCTAssertEqual(missingVersion["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)
        XCTAssertEqual(missingVersion["id"]?.intValue, 71)

        let numericVersion = try await send(server, #"{"jsonrpc":2,"id":72,"method":"ping"}"#)
        XCTAssertEqual(numericVersion["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)
        XCTAssertEqual(numericVersion["id"]?.intValue, 72)

        // Notification with an id is an Invalid Request (-32600), not silent.
        let notifWithID = try await send(server, #"{"jsonrpc":"2.0","id":73,"method":"notifications/initialized"}"#)
        XCTAssertEqual(notifWithID["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)
        XCTAssertEqual(notifWithID["id"]?.intValue, 73)

        // Invalid id type (bool -> -32600)
        let badID = try await send(server, #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#)
        XCTAssertEqual(badID["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidRequest)

        // Unknown method (-32601)
        let unknownMethod = try await send(server, #"{"jsonrpc":"2.0","id":"abc","method":"bogus/method"}"#)
        XCTAssertEqual(unknownMethod["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.methodNotFound)
        XCTAssertEqual(unknownMethod["id"]?.stringValue, "abc")

        // Unknown tool (-32602)
        let unknownTool = try await send(server, #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"does_not_exist","arguments":{}}}"#)
        XCTAssertEqual(unknownTool["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        // Non-object arguments (-32602)
        let badArgs = try await send(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"desertant_models","arguments":"nope"}}"#)
        XCTAssertEqual(badArgs["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        // Incoming JSON-RPC response from client is silently ignored.
        let clientResp = await server.handleLine(#"{"jsonrpc":"2.0","id":99,"result":{}}"#)
        XCTAssertNil(clientResp)

        // Notifications are silent.
        let cancelNotif = await server.handleLine(
            #"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":5}}"#
        )
        XCTAssertNil(cancelNotif)

        // Mixed batch returns only non-notification responses in order.
        let batch = try await sendArray(server, """
        [
            {"jsonrpc":"2.0","id":10,"method":"ping"},
            {"jsonrpc":"2.0","method":"notifications/initialized"},
            {"jsonrpc":"2.0","id":"b","method":"ping"}
        ]
        """)
        XCTAssertEqual(batch.count, 2)
        XCTAssertEqual(batch[0].objectValue?["id"]?.intValue, 10)
        XCTAssertEqual(batch[1].objectValue?["id"]?.stringValue, "b")
        let initialized = await server.isInitialized
        XCTAssertTrue(initialized)

        // Batch of notifications returns nil.
        let notifBatch = await server.handleLine(#"[{"jsonrpc":"2.0","method":"notifications/initialized"}]"#)
        XCTAssertNil(notifBatch)
    }

    // MARK: - Provider Extensibility & Registry Validation

    func testCustomToolProviderRegistersAndRoutesCleanly() async throws {
        let custom = MCPStaticToolProvider([
            .init(
                descriptor: MCPToolDescriptor(
                    name: "desertant_echo",
                    title: "Echo",
                    description: "Echoes the input string.",
                    inputSchema: .object([
                        "type": .string("object"),
                        "properties": .object(["msg": .object(["type": .string("string")])]),
                        "required": .array([.string("msg")]),
                    ]),
                    annotations: MCPToolAnnotations(readOnlyHint: true, openWorldHint: false)
                ),
                handler: { args, _ in
                    let msg = args.objectValue?["msg"]?.stringValue ?? ""
                    return .json(.object(["echo": .string(msg)]))
                }
            ),
        ])

        let registry = MCPRegistry(toolProviders: [custom])
        try await registry.validate()
        let server = MCPServer(registry: registry)

        // Capabilities omit resources & prompts when none are registered.
        let initResp = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        let caps = try XCTUnwrap(initResp["result"]?.objectValue?["capabilities"]?.objectValue)
        XCTAssertNotNil(caps["tools"])
        XCTAssertNil(caps["resources"])
        XCTAssertNil(caps["prompts"])

        let callResp = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_echo","arguments":{"msg":"hello"}}}"#)
        XCTAssertEqual(callResp["result"]?.objectValue?["isError"]?.boolValue, false)
        XCTAssertEqual(callResp["result"]?.objectValue?["structuredContent"]?.objectValue?["echo"]?.stringValue, "hello")
    }

    func testRegistryDetectsDuplicateToolNames() async {
        let entry = MCPStaticToolProvider.Entry(
            descriptor: MCPToolDescriptor(name: "dup_tool", description: "dup", inputSchema: .object(["type": .string("object")])),
            handler: { _, _ in .text("ok") }
        )
        let registry = MCPRegistry(toolProviders: [MCPStaticToolProvider([entry]), MCPStaticToolProvider([entry])])
        do {
            try await registry.validate()
            XCTFail("Expected duplicate tool validation failure.")
        } catch {
            XCTAssertTrue("\(error)".contains("Duplicate MCP tool"))
        }
    }

    // MARK: - Tool Filtering & Security Controls

    func testToolFilterAllowlistDenylistAndNoLLM() async throws {
        let config = MCPServerConfiguration(
            includeTools: ["voz", "redact", "desertant_models"],
            excludeTools: ["redact"],
            includeLLMTool: false
        )
        let server = config.makeServer()
        try await server.registry.validate()

        let listResp = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let names = try XCTUnwrap(listResp["result"]?.objectValue?["tools"]?.arrayValue)
            .compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertEqual(Set(names), ["desertant_voz", "desertant_models"])

        // Blocked tool cannot be invoked directly either.
        let blocked = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_redact","arguments":{"text":"hi"}}}"#)
        XCTAssertEqual(blocked["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        // Unknown filter token fails validation loudly.
        let badConfig = MCPServerConfiguration(includeTools: ["nonexistent_model_xyz"])
        let badServer = badConfig.makeServer()
        do {
            try await badServer.registry.validate()
            XCTFail("Expected unknown filter validation error.")
        } catch {
            XCTAssertTrue("\(error)".contains("Unknown MCP tool filter"))
        }
    }

    func testReadOnlyModeAndWorkspaceConfinement() async throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-mcp-ws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // Normal (writable) mode: pure-analysis specialists are readOnlyHint=true, file-writing specialists are readOnlyHint=false.
        let normalServer = MCPServerConfiguration().makeServer()
        let normalList = try await send(normalServer, #"{"jsonrpc":"2.0","id":0,"method":"tools/list"}"#)
        let normalTools = try XCTUnwrap(normalList["result"]?.objectValue?["tools"]?.arrayValue)
        let redactNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_redact" }?.objectValue)
        let clearNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_clear" }?.objectValue)
        let vozNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_voz" }?.objectValue)
        let eyeNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_eye" }?.objectValue)
        let clipsNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_clips" }?.objectValue)
        XCTAssertEqual(redactNormal["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, true)
        XCTAssertEqual(clearNormal["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, false)
        XCTAssertEqual(vozNormal["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, false)
        XCTAssertEqual(eyeNormal["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, false)
        XCTAssertEqual(clipsNormal["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, false)
        // Specialist options accept string, number, or boolean values in schema.
        let emoNormal = try XCTUnwrap(normalTools.first { $0.objectValue?["name"]?.stringValue == "desertant_emo" }?.objectValue)
        let limitType = emoNormal["inputSchema"]?.objectValue?["properties"]?.objectValue?["limit"]?.objectValue?["type"]?.arrayValue
        XCTAssertEqual(limitType, [.string("string"), .string("number"), .string("boolean")])

        // Non-writable workspace (even without explicit --read-only) enforces effectiveReadOnly.
        let ws = try WorkspaceScope(directory: tmp.path, writable: false)
        let config = MCPServerConfiguration(workspace: ws, readOnly: false)
        let server = config.makeServer()

        // Always-writing tool `desertant_clear` is omitted from tools/list and rejected on call.
        let listResp = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let tools = try XCTUnwrap(listResp["result"]?.objectValue?["tools"]?.arrayValue)
        XCTAssertNil(tools.first { $0.objectValue?["name"]?.stringValue == "desertant_clear" })

        let clearCall = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_clear","arguments":{"path":"clip.wav"}}}"#)
        XCTAssertEqual(clearCall["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        // Implicit sibling-file writers (voz srt/vtt/txt, eye crop/thumbnail, clips select-only=false) are stripped and blocked.
        let vozRO = try XCTUnwrap(tools.first { $0.objectValue?["name"]?.stringValue == "desertant_voz" }?.objectValue)
        XCTAssertEqual(vozRO["annotations"]?.objectValue?["readOnlyHint"]?.boolValue, true)
        XCTAssertNil(vozRO["inputSchema"]?.objectValue?["properties"]?.objectValue?["srt"])
        XCTAssertNil(vozRO["inputSchema"]?.objectValue?["properties"]?.objectValue?["output"])

        let vozSrtAttempt = try await send(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desertant_voz","arguments":{"path":"talk.wav","srt":true}}}"#)
        XCTAssertEqual(vozSrtAttempt["result"]?.objectValue?["isError"]?.boolValue, true)
        XCTAssertTrue(
            vozSrtAttempt["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue?.contains("read-only") == true
        )

        let eyeCropAttempt = try await send(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"desertant_eye","arguments":{"path":"photo.jpg","crop":"1:1"}}}"#)
        XCTAssertEqual(eyeCropAttempt["result"]?.objectValue?["isError"]?.boolValue, true)

        let clipsCutAttempt = try await send(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"desertant_clips","arguments":{"path":"talk.mp4","select-only":false}}}"#)
        XCTAssertEqual(clipsCutAttempt["result"]?.objectValue?["isError"]?.boolValue, true)

        // Escaping workspace returns an error result without running the specialist.
        let escapeAttempt = try await send(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"desertant_voz","arguments":{"path":"../../etc/passwd"}}}"#)
        XCTAssertEqual(escapeAttempt["result"]?.objectValue?["isError"]?.boolValue, true)
        XCTAssertTrue(
            escapeAttempt["result"]?.objectValue?["content"]?.arrayValue?.first?.objectValue?["text"]?.stringValue?.contains("outside") == true
        )
    }

    func testLLMToolArgumentValidation() async throws {
        let server = MCPServerConfiguration().makeServer()

        // Missing prompt & messages
        let missing = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"desertant_llm","arguments":{}}}"#)
        XCTAssertEqual(missing["result"]?.objectValue?["isError"]?.boolValue, true)

        // Invalid role in messages
        let badRole = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"desertant_llm","arguments":{"messages":[{"role":"tool","content":"x"}]}}}"#)
        XCTAssertEqual(badRole["result"]?.objectValue?["isError"]?.boolValue, true)

        // Invalid max_tokens
        let badMax = try await send(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"desertant_llm","arguments":{"prompt":"hi","model":"qwen3.5-4b","max_tokens":0}}}"#)
        XCTAssertEqual(badMax["result"]?.objectValue?["isError"]?.boolValue, true)

        // Invalid negative temperature
        let badTemp = try await send(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"desertant_llm","arguments":{"prompt":"hi","model":"qwen3.5-4b","temperature":-0.5}}}"#)
        XCTAssertEqual(badTemp["result"]?.objectValue?["isError"]?.boolValue, true)
    }

    // MARK: - Resources, Prompts, and Logging

    func testResourcesPromptsAndLoggingSetLevel() async throws {
        let capturedLogs = LockedLines()
        let logger = MCPLogger(minLevel: .error) { line in capturedLogs.append(line) }
        let server = MCPServerConfiguration().makeServer(logger: logger)

        // resources/list
        let resList = try await send(server, #"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#)
        let uris = try XCTUnwrap(resList["result"]?.objectValue?["resources"]?.arrayValue)
            .compactMap { $0.objectValue?["uri"]?.stringValue }
        XCTAssertTrue(uris.contains("desertant://models"))
        XCTAssertTrue(uris.contains("desertant://docs/llm"))

        // resources/read (models JSON)
        let readModels = try await send(server, #"{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"desertant://models"}}"#)
        let modelsText = try XCTUnwrap(readModels["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        XCTAssertTrue(modelsText.contains("qwen4-35b-a3b"))

        // resources/read (docs markdown)
        let readDoc = try await send(server, #"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"desertant://docs/llm"}}"#)
        let docText = try XCTUnwrap(readDoc["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        XCTAssertFalse(docText.isEmpty)

        // resources/read unknown -> -32002
        let missingRes = try await send(server, #"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"desertant://does-not-exist"}}"#)
        XCTAssertEqual(missingRes["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.resourceNotFound)

        // prompts/list & prompts/get
        let promptList = try await send(server, #"{"jsonrpc":"2.0","id":5,"method":"prompts/list"}"#)
        let promptNames = try XCTUnwrap(promptList["result"]?.objectValue?["prompts"]?.arrayValue)
            .compactMap { $0.objectValue?["name"]?.stringValue }
        XCTAssertTrue(promptNames.contains("redact_before_cloud"))
        XCTAssertTrue(promptNames.contains("transcribe_and_summarize"))

        let promptGet = try await send(server, #"{"jsonrpc":"2.0","id":6,"method":"prompts/get","params":{"name":"redact_before_cloud","arguments":{"text":"Call Anna at 555-0100"}}}"#)
        let promptMsg = try XCTUnwrap(
            promptGet["result"]?.objectValue?["messages"]?.arrayValue?.first?.objectValue?["content"]?.objectValue?["text"]?.stringValue
        )
        XCTAssertTrue(promptMsg.contains("desertant_redact"))
        XCTAssertTrue(promptMsg.contains("Call Anna"))

        // Missing required prompt arg -> -32602
        let badPrompt = try await send(server, #"{"jsonrpc":"2.0","id":7,"method":"prompts/get","params":{"name":"redact_before_cloud","arguments":{}}}"#)
        XCTAssertEqual(badPrompt["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)

        // logging/setLevel
        let setLog = try await send(server, #"{"jsonrpc":"2.0","id":8,"method":"logging/setLevel","params":{"level":"debug"}}"#)
        XCTAssertNil(setLog["error"])
        XCTAssertEqual(logger.currentLevel(), .debug)
        logger.log(.debug, "probe")
        XCTAssertTrue(capturedLogs.all().contains { $0.contains("probe") })

        let badLog = try await send(server, #"{"jsonrpc":"2.0","id":9,"method":"logging/setLevel","params":{"level":"loud"}}"#)
        XCTAssertEqual(badLog["error"]?.objectValue?["code"]?.intValue, JSONRPCErrorCode.invalidParams)
    }

    // MARK: - Transport & End-to-End Pipe Framing

    func testMemoryTransportFullSessionLoop() async throws {
        let transport = MCPMemoryTransport(messages: [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
            #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#,
            #"{"jsonrpc":"2.0","id":3,"method":"tools/list"}"#,
        ])
        let server = MCPServerConfiguration().makeServer()
        try await server.run(transport: transport)

        let sent = await transport.sentStrings()
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(try decodeJSON(sent[0])["id"]?.intValue, 1)
        XCTAssertEqual(try decodeJSON(sent[1])["id"]?.intValue, 2)
        XCTAssertEqual(try decodeJSON(sent[2])["id"]?.intValue, 3)
    }

    #if !os(Windows)
    func testStdioTransportOverPOSIXPipesHandlesNDJSONCRLFContentLengthAndLargePayloads() async throws {
        var inPipe: [Int32] = [0, 0]
        var outPipe: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&inPipe), 0)
        XCTAssertEqual(pipe(&outPipe), 0)
        let inReadFD = inPipe[0]
        let inWriteFD = inPipe[1]
        let outReadFD = outPipe[0]
        let outWriteFD = outPipe[1]
        defer {
            close(inReadFD)
            close(outReadFD)
        }

        // Write NDJSON with CRLF, blank lines, Content-Type-before-Content-Length frame, and a >100 KiB payload.
        let largeText = String(repeating: "a", count: 110_000)
        let largeReq = #"{"jsonrpc":"2.0","id":"big","method":"tools/call","params":{"name":"desertant_echo","arguments":{"msg":"\#(largeText)"}}}"#
        let clBody = #"{"jsonrpc":"2.0","id":2,"method":"ping"}"#
        let wireInput =
            "\r\n" +
            #"{"jsonrpc":"2.0","id":1,"method":"ping"}"# + "\r\n" +
            "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n" +
            "Content-Length: \(clBody.utf8.count)\r\n\r\n" + clBody + "\n" +
            largeReq + "\n"

        let writerTask = Task.detached { [wireInput, inWriteFD] in
            let bytes = Array(wireInput.utf8)
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let n = write(inWriteFD, base.advanced(by: offset), raw.count - offset)
                    if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { break }
                }
            }
            close(inWriteFD)
        }

        let echo = MCPStaticToolProvider([
            .init(
                descriptor: MCPToolDescriptor(name: "desertant_echo", description: "echo", inputSchema: .object(["type": .string("object")])),
                handler: { args, _ in
                    let len = args.objectValue?["msg"]?.stringValue?.count ?? 0
                    return .json(.object(["len": .rawNumber(String(len))]))
                }
            ),
        ])
        let server = MCPServer(registry: MCPRegistry(toolProviders: [echo]))
        let transport = MCPStdioTransport(readFD: inReadFD, writeFD: outWriteFD, ownsWriteFD: true)

        try await server.run(transport: transport)
        await writerTask.value

        var outputData = Data()
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while outputData.filter({ $0 == 0x0A }).count < 3 {
            let n = read(outReadFD, &chunk, chunk.count)
            if n > 0 {
                outputData.append(contentsOf: chunk[..<n])
            } else {
                break
            }
        }

        let outputText = try XCTUnwrap(String(data: outputData, encoding: .utf8))
        let lines = outputText.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(try decodeJSON(lines[0])["id"]?.intValue, 1)
        XCTAssertEqual(try decodeJSON(lines[1])["id"]?.intValue, 2)
        let bigResp = try decodeJSON(lines[2])
        XCTAssertEqual(bigResp["id"]?.stringValue, "big")
        XCTAssertEqual(bigResp["result"]?.objectValue?["structuredContent"]?.objectValue?["len"]?.intValue, 110_000)
    }
    #endif

    // MARK: - CLI Flag Parsing

    func testMCPCommandParsesAllFlags() async throws {
        let cmd = try XCTUnwrap(try DesertAnt.parseAsRoot([
            "mcp",
            "--model", "qwen4-35b-a3b",
            "--backend", "metal",
            "--tools", "voz,redact,models",
            "--exclude-tools", "llm",
            "--no-llm",
            "--no-download",
            "--read-only",
            "--verbose",
        ]) as? MCPCommand)
        XCTAssertEqual(cmd.model, "qwen4-35b-a3b")
        XCTAssertEqual(cmd.backend, .metal)
        XCTAssertEqual(cmd.tools, "voz,redact,models")
        XCTAssertEqual(cmd.excludeTools, "llm")
        XCTAssertTrue(cmd.noLLM)
        XCTAssertTrue(cmd.noDownload)
        XCTAssertTrue(cmd.readOnly)
        XCTAssertTrue(cmd.verbose)

        let config = try cmd.makeConfiguration()
        XCTAssertEqual(config.includeTools, ["voz", "redact", "models"])
        XCTAssertEqual(config.excludeTools, ["llm"])
        XCTAssertFalse(config.includeLLMTool)
        XCTAssertFalse(config.allowDownload)
        XCTAssertTrue(config.readOnly)
        XCTAssertEqual(config.logLevel, .debug)
        try await config.makeServer().registry.validate()
    }
}

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
