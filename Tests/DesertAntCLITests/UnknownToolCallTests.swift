import XCTest
@testable import DesertAntCLI

final class UnknownToolCallTests: XCTestCase {
    private let offered = [
        ServeToolDefinition(name: "shell", description: nil, parameters: nil),
        ServeToolDefinition(name: "write", description: nil, parameters: nil)
    ]

    private func parse(_ text: String, allowed: Set<String> = ["shell", "write"]) -> (content: String, toolCalls: [ParsedToolCall]) {
        ServeToolCodec.parseClientToolCalls(from: text, allowedToolNames: allowed, toolDefinitions: offered, idPrefix: "call_")
    }

    func testACallToAToolThatWasNotOfferedStaysACall() {
        let xml = "I'll read the file.\n\n<tool_call>\n<function=read>\n<parameter=path>\nnotes.md\n</parameter>\n</function>\n</tool_call>"
        let parsed = parse(xml)
        XCTAssertEqual(parsed.toolCalls.map(\.name), ["read"])
        XCTAssertEqual(parsed.content, "I'll read the file.")
        XCTAssertEqual(parse(#"<tool_call>{"name":"read","arguments":{"path":"notes.md"}}</tool_call>"#).toolCalls.map(\.name), ["read"])
        XCTAssertEqual(parse(#"<|tool_call>call:read{path:<|"|>notes.md<|"|>}<tool_call|>"#).toolCalls.map(\.name), ["read"])
    }

    func testOfferedToolsWorkAsBefore() {
        let xml = "<tool_call>\n<function=shell>\n<parameter=command>\nls\n</parameter>\n</function>\n</tool_call>"
        XCTAssertEqual(parse(xml).toolCalls.map(\.name), ["shell"])
        XCTAssertTrue(parse(xml, allowed: ["write"]).toolCalls.isEmpty)
    }

    func testAnAnswerThatMentionsACallStaysText() {
        let answer = "Write it as <tool_call><function=read><parameter=path>a.md</parameter></function></tool_call> in your prompt."
        XCTAssertTrue(parse(answer).toolCalls.isEmpty)
        XCTAssertEqual(parse(answer).content, answer)
        XCTAssertTrue(parse("```json\n{\"name\": \"read\", \"arguments\": {}}\n```").toolCalls.isEmpty)
    }
}
