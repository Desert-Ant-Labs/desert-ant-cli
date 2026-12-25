import XCTest
@testable import DesertAntCLI

final class ToolCallRepairTests: XCTestCase {
    private func calls(_ text: String, _ tools: Set<String> = ["bash", "read", "write"]) -> [ParsedToolCall] {
        ServeToolCodec.parseToolCalls(from: text, allowedToolNames: tools).toolCalls
    }

    func testMuseNamespaces() {
        for name in ["bash", "bash.exec", "bash.bash", "functions.bash"] {
            let text = "Reading first.<atem:function_calls>\n<atem:invoke name=\"\(name)\">\n<atem:parameter name=\"command\">ls -la</atem:parameter>\n</atem:invoke>\n</atem:function_calls>"
            XCTAssertEqual(calls(text).map(\.name), ["bash"], name)
        }
        XCTAssertEqual(ToolCallRepair.toolName("shell.exec", allowed: ["bash"]), nil)
        XCTAssertEqual(ToolCallRepair.toolName("files.read", allowed: ["files.read", "read"]), "files.read")
    }

    func testMinistralLineBreaks() throws {
        let found = calls("[TOOL_CALLS]write[ARGS]{\"path\": \"memo.md\", \"content\": \"# Memo\n\nSay \\\"yes\\\".\tDone\"}")
        guard case .object(let fields)? = found.first?.arguments, case .string(let content)? = fields["content"] else { return XCTFail("no call") }
        XCTAssertEqual(content, "# Memo\n\nSay \"yes\".\tDone")
    }

    func testAThoughtThatEndsInACall() {
        let call = "<|tool_call>call:read{path:<|\"|>SPEC.md<|\"|>}<tool_call|>"
        XCTAssertEqual(calls("<|channel>thought\nLet's read it.\n\(call)<|tool_response>").map(\.name), ["read"])
        XCTAssertEqual(calls("<|channel>thought\nBoth.\n\(call)\n\(call)").count, 2)
        XCTAssertEqual(calls("<|channel>thought\nI could write \(call) but I won't.").count, 0)
        XCTAssertEqual(calls("<|channel>thought\nRead.<channel|>\(call)").count, 1)
    }

    func testRepairsUnescapedQuotesTrailingCommaAndMissingBraceInMinistral() throws {
        let unescaped = #"[TOOL_CALLS]bash[ARGS]{"command": "python3 -c "print(1)"",}"#
        let parsed1 = calls(unescaped)
        XCTAssertEqual(parsed1.count, 1)
        if case .object(let fields)? = parsed1.first?.arguments, case .string(let cmd)? = fields["command"] {
            XCTAssertEqual(cmd, #"python3 -c "print(1)""#)
        } else {
            XCTFail("expected command string")
        }

        let missingBrace = #"[TOOL_CALLS]write[ARGS]{"path": "a.txt", "content": "hi""#
        let parsed2 = calls(missingBrace)
        XCTAssertEqual(parsed2.count, 1)
        XCTAssertEqual(parsed2.first?.argumentOrder, ["path", "content"])
    }

    func testClosesUnclosedQwenFunctionAndPreservesArgumentOrder() {
        let raw = "<tool_call>\n<function=write>\n<parameter=path>\na.py\n</parameter>\n<parameter=content>\nprint(1)\n</parameter>\n</tool_call>"
        let parsed = calls(raw)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.argumentOrder, ["path", "content"])
        XCTAssertEqual(parsed.first?.argumentsJSONString, #"{"path":"a.py","content":"print(1)"}"#)
    }

    func testRepairsQwenDroppedParameterPrefix() {
        let raw = "<tool_call>\n<function=write>\ncontent>\n# Memo\nHello\n</parameter>\n<parameter=path>\nmemo.md\n</parameter>\n</function>\n</tool_call>"
        let parsed = calls(raw)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "write")
        if case .object(let fields)? = parsed.first?.arguments,
           case .string(let path)? = fields["path"],
           case .string(let content)? = fields["content"] {
            XCTAssertEqual(path, "memo.md")
            XCTAssertEqual(content, "# Memo\nHello")
        } else {
            XCTFail("expected path and content")
        }
    }

    func testQwenDroppedParameterRepairDoesNotCorruptValidFileContent() {
        let raw = """
        <tool_call>
        <function=write>
        <parameter=path>
        Component.tsx
        </parameter>
        <parameter=content>
        <button
        disabled>
        struct Box<
        Sendable>
        </parameter>
        </function>
        </tool_call>
        """
        let parsed = calls(raw)
        XCTAssertEqual(parsed.count, 1)
        if case .object(let fields)? = parsed.first?.arguments,
           case .string(let content)? = fields["content"] {
            XCTAssertTrue(content.contains("disabled>"), "must preserve HTML attribute line verbatim: \(content)")
            XCTAssertTrue(content.contains("Sendable>"), "must preserve generic closing line verbatim: \(content)")
            XCTAssertFalse(content.contains("<parameter=disabled>"))
            XCTAssertFalse(content.contains("<parameter=Sendable>"))
        } else {
            XCTFail("expected content")
        }
    }

    func testEmptyAllowedToolSetDeniesAllToolCalls() {
        let raw = "<tool_call>\n<function=write>\n<parameter=path>a.txt</parameter>\n</function>\n</tool_call>"
        XCTAssertEqual(ServeToolCodec.parseToolCalls(from: raw, allowedToolNames: []).toolCalls.count, 0)
        XCTAssertNil(ToolCallRepair.toolName("write", allowed: []))
    }

    func testClosingTrailingXMLCallIgnoresProseAfterTruncatedExample() {
        let raw = "Example truncated call:\n<function=write>\n<parameter=path>a.py</parameter>\nNotice it has no closing tag."
        XCTAssertEqual(ToolCallRepair.closingTrailingXMLCall(raw), raw)
        XCTAssertEqual(calls(raw).count, 0)
    }

    func testPreservesMuseAtemArgumentOrder() {
        let raw = "<atem:function_calls>\n<atem:invoke name=\"write\">\n<atem:parameter name=\"path\">a.md</atem:parameter>\n<atem:parameter name=\"content\">hi</atem:parameter>\n</atem:invoke>\n</atem:function_calls>"
        let parsed = calls(raw)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.argumentOrder, ["path", "content"])
        XCTAssertEqual(parsed.first?.argumentsJSONString, #"{"path":"a.md","content":"hi"}"#)
    }
}
