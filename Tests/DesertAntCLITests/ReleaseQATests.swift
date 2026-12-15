import XCTest
@testable import DesertAntCLI

/// Edge cases found in the 1.0.0 release pass: typos, conflicting flags, and bad schemas.
final class ReleaseQATests: XCTestCase {
    func testMistypedCommandSuggestsTheClosestOne() {
        let message = CommandSuggestion.message(for: ["modles"], commands: DesertAnt.configuration.subcommands)
        XCTAssertEqual(message?.contains("Did you mean 'models'?"), true)
        let chat = CommandSuggestion.message(for: ["chta", "qwen3.5-4b"], commands: DesertAnt.configuration.subcommands)
        XCTAssertEqual(chat?.contains("Did you mean 'chat'?"), true)
    }

    func testKnownCommandsAndOptionsAreLeftToTheParser() {
        let all = DesertAnt.configuration.subcommands
        XCTAssertNil(CommandSuggestion.message(for: ["models", "--json"], commands: all))
        XCTAssertNil(CommandSuggestion.message(for: ["help", "run"], commands: all))
        XCTAssertNil(CommandSuggestion.message(for: ["--version"], commands: all))
        XCTAssertNil(CommandSuggestion.message(for: [], commands: all))
        // Hidden commands still run.
        XCTAssertNil(CommandSuggestion.message(for: ["home"], commands: all))
        XCTAssertNil(CommandSuggestion.message(for: ["reset", "--help"], commands: all))
    }

    func testModelNameWhereACommandBelongsPointsAtRun() {
        let message = CommandSuggestion.message(for: ["qwen3.5-4b", "hi"], commands: DesertAnt.configuration.subcommands)
        XCTAssertEqual(message?.contains("desertant run qwen3.5-4b"), true)
    }

    func testUnrelatedWordGetsNoGuess() {
        let message = CommandSuggestion.message(for: ["xylophone"], commands: DesertAnt.configuration.subcommands)
        XCTAssertNotNil(message)
        XCTAssertEqual(message?.contains("Did you mean"), false)
    }

    func testDistanceCountsATranspositionAsOneEdit() {
        XCTAssertEqual(CommandSuggestion.distance("chta", "chat"), 1)
        XCTAssertEqual(CommandSuggestion.distance("serve", "serve"), 0)
        XCTAssertEqual(CommandSuggestion.distance("", "abc"), 3)
    }

    func testConflictingThinkFlagsAreRejected() {
        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["run", "qwen3.5-4b", "hi", "--think", "--no-think"]))
        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["chat", "qwen3.5-4b", "--think", "--no-think"]))
        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["chat", "--dir", ".", "--no-dir"]))
        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["run", "qwen3.5-4b", "hi", "--read-only"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["run", "qwen3.5-4b", "hi", "--dir", ".", "--read-only"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["chat", "--read-only"]))
    }

    func testJSONSchemaMustExistAndParse() throws {
        XCTAssertThrowsError(try LLMRun.resolveJSONSchemaInstruction("missing-schema-file.json"))
        XCTAssertThrowsError(try LLMRun.resolveJSONSchemaInstruction("{nope"))
        let bad = FileManager.default.temporaryDirectory.appendingPathComponent("da-bad-\(UUID()).json")
        try "{nope".write(to: bad, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: bad) }
        XCTAssertThrowsError(try LLMRun.resolveJSONSchemaInstruction(bad.path))
        let inline = try LLMRun.resolveJSONSchemaInstruction(#"{"type":"object"}"#)
        XCTAssertEqual(inline?.contains(#"{"type":"object"}"#), true)
        XCTAssertNil(try LLMRun.resolveJSONSchemaInstruction(nil))
    }
}

final class ReleaseQAArgumentTests: XCTestCase {
    func testCodeLanguageTakesCommonNames() {
        XCTAssertEqual(CodeLanguage(argument: "ts"), .js)
        XCTAssertEqual(CodeLanguage(argument: "TypeScript"), .js)
        XCTAssertEqual(CodeLanguage(argument: "py"), .python)
        XCTAssertEqual(CodeLanguage(argument: "curl"), .curl)
        XCTAssertNil(CodeLanguage(argument: "cobol"))
    }

    func testClearTakesShortOutputFlag() {
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["clear", "talk.wav", "-o", "clean.wav"]))
    }
}

final class ReleaseQATranscriptionTests: XCTestCase {
    private let payload = #"{"text":"Hello there.","captions":[{"start":0.08,"end":3.7,"text":"Hello there."}]}"#

    func testTranscriptionFormats() throws {
        let srt = try XCTUnwrap(Serve.renderTranscription(payload, format: "srt"))
        XCTAssertTrue(srt.body.hasPrefix("1\n00:00:00,080 --> 00:00:03,700\nHello there."), srt.body)
        let vtt = try XCTUnwrap(Serve.renderTranscription(payload, format: "vtt"))
        XCTAssertTrue(vtt.body.hasPrefix("WEBVTT"))
        XCTAssertEqual(Serve.renderTranscription(payload, format: "text")?.body, "Hello there.\n")
        XCTAssertNil(Serve.renderTranscription(payload, format: "json"))
    }

    func testMultipartFieldReadsResponseFormat() {
        let body = Data("--XB\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\nsrt\r\n--XB\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n\r\nRIFF\r\n--XB--\r\n".utf8)
        XCTAssertEqual(Serve.multipartField("response_format", body: body, contentType: "multipart/form-data; boundary=XB"), "srt")
        XCTAssertNil(Serve.multipartField("model", body: body, contentType: "multipart/form-data; boundary=XB"))
    }
}

final class ReleaseQATextVerbTests: XCTestCase {
    func testTextVerbsTakeUnquotedWords() throws {
        let parsed = try DesertAnt.parseAsRoot(["emo", "pay", "my", "bills"])
        XCTAssertEqual((parsed as? EmoVerb)?.text, "pay my bills")
        let quoted = try DesertAnt.parseAsRoot(["redact", "Call Anna"])
        XCTAssertEqual((quoted as? RedactVerb)?.text, "Call Anna")
        let none = try DesertAnt.parseAsRoot(["tongue"])
        XCTAssertNil((none as? TongueVerb)?.text)
    }
}

final class ReleaseQAVersionTests: XCTestCase {
    func testTagFromReleaseRedirect() {
        XCTAssertEqual(Release.tag(fromReleaseURL: URL(string: "https://github.com/o/r/releases/tag/v1.2.3")), "1.2.3")
        XCTAssertNil(Release.tag(fromReleaseURL: URL(string: "https://github.com/o/r/releases")))
        XCTAssertNil(Release.tag(fromReleaseURL: nil))
    }
}

final class ReleaseQAThinkingTests: XCTestCase {
    func testInklingThinkingIsNormalizedForJSON() {
        let raw = "<|message_model|><|content_thinking|>Count the ones that stay.<|end_message|><|message_model|>9"
        let text = LLMRun.normalizedThinking(raw)
        XCTAssertFalse(text.contains("<|"), text)
        XCTAssertTrue(text.contains("<think>Count the ones that stay.</think>"), text)
        XCTAssertTrue(text.hasSuffix("9"), text)
    }
}
