import XCTest
@testable import DesertAntCLI

final class PromptContinuationTests: XCTestCase {
    private let call = "<|message_model|>edit<|content_invoke_tool_json|>"

    func testContinuesTheSameText() {
        XCTAssertEqual(PromptContinuation.rest(of: "abc def", after: "abc"), " def")
        XCTAssertNil(PromptContinuation.rest(of: "abd def", after: "abc"))
    }

    func testKeyOrderAndSpacesDontMatter() {
        let held = "Hi<|end_message|>\(call){\"name\": \"edit\", \"args\": {\"old\": \"a\", \"new\": \"b\"}}<|end_message|>"
        let wanted = "Hi<|end_message|>\(call){\"name\":\"edit\",\"args\":{\"new\":\"b\",\"old\":\"a\"}}<|end_message|><|message_tool|>edit"
        XCTAssertEqual(PromptContinuation.rest(of: wanted, after: held), "<|message_tool|>edit")
        XCTAssertNil(PromptContinuation.rest(of: wanted.replacingOccurrences(of: "\"b\"", with: "\"c\""), after: held))
    }

    func testContinuesAThoughtThatWasCutOff() {
        XCTAssertEqual(PromptContinuation.rest(of: "<|content_thinking|>One. Two.<|end_message|>", after: "<|content_thinking|>One."), " Two.<|end_message|>")
        XCTAssertNil(PromptContinuation.rest(of: "<|content_thinking|>One.", after: "<|content_thinking|>One.<|end_message|>x"))
    }

    func testACallAfterTextDoesntLeakItsName() {
        for size in [1, 3, 200] {
            var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true, allowedToolNames: ["workspace_run"])
            let raw = "<|message_model|><|content_text|>I'll test.<|end_message|><|message_model|>workspace_run<|content_invoke_tool_json|>{\"name\":\"workspace_run\",\"args\":{}}<|end_message|>"
            var out = "", rest = Substring(raw)
            while !rest.isEmpty { out += gate.push(String(rest.prefix(size))); rest = rest.dropFirst(size) }
            XCTAssertEqual(out + gate.finish(suppressFlush: true), "I'll test.")
        }
    }

    private func muse(_ parameters: String, name: String = "write") -> String {
        "<|start|>assistant to=\(name)<|message|><atem:function_calls>\n<atem:invoke name=\"\(name)\">\n\(parameters)</atem:invoke>\n</atem:function_calls>"
    }

    func testParametersInAnotherOrderAreTheSameCall() {
        let path = "<atem:parameter name=\"path\">a.md</atem:parameter>\n", content = "<atem:parameter name=\"content\"># A\n\ntext </atem:parameter>\n"
        XCTAssertEqual(PromptContinuation.rest(of: muse(content + path) + "<|eot|>next", after: muse(path + content)), "<|eot|>next")
        let old = "<atem:parameter name=\"edits\">[{\"old\": \"a\", \"new\": \"b\"}]</atem:parameter>\n"
        let new = "<atem:parameter name=\"edits\">[{\"new\":\"b\",\"old\":\"a\"}]</atem:parameter>\n"
        XCTAssertEqual(PromptContinuation.rest(of: muse(new + path) + "<|eot|>", after: muse(path + old)), "<|eot|>")
        let qwen = { (a: String, b: String) in "<|im_start|>assistant\n<tool_call>\n<function=write>\n\(a)\n\(b)\n</function>\n</tool_call>" }
        let x = "<parameter=path>\na.md\n</parameter>", y = "<parameter=content>\n# A\n</parameter>"
        XCTAssertEqual(PromptContinuation.rest(of: qwen(y, x) + "<|im_end|>", after: qwen(x, y)), "<|im_end|>")
        let was = "<parameter=edits>\n[{\"old\": \"a\", \"new\": \"b\"}]\n</parameter>", now = "<parameter=edits>\n[{\"new\": \"b\", \"old\": \"a\"}]\n</parameter>"
        XCTAssertEqual(PromptContinuation.rest(of: qwen(x, now) + "<|im_end|>", after: qwen(x, was)), "<|im_end|>")
        XCTAssertNil(PromptContinuation.rest(of: qwen(x, now.replacingOccurrences(of: "\"b\"", with: "\"c\"")) + "<|im_end|>", after: qwen(x, was)))
    }

    func testDifferentCallsAreNotTheSame() {
        let path = "<atem:parameter name=\"path\">a.md</atem:parameter>\n", other = "<atem:parameter name=\"path\">b.md</atem:parameter>\n"
        let content = "<atem:parameter name=\"content\">x</atem:parameter>\n", spaced = "<atem:parameter name=\"content\">x </atem:parameter>\n"
        XCTAssertNil(PromptContinuation.rest(of: muse(content + other) + "<|eot|>", after: muse(path + content)))
        XCTAssertNil(PromptContinuation.rest(of: muse(spaced + path) + "<|eot|>", after: muse(path + content)))
        XCTAssertNil(PromptContinuation.rest(of: muse(content) + "<|eot|>", after: muse(path + content)))
        let two = { (a: String, b: String) in "<|message|><atem:invoke name=\"w\">\(a)</atem:invoke><atem:invoke name=\"w\">\(b)</atem:invoke>" }
        XCTAssertNil(PromptContinuation.rest(of: two(other, path) + "<|eot|>", after: two(path, other)))
    }
}
