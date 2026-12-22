import ArgumentParser
import Foundation
import XCTest
@testable import DesertAntCLI

final class ContextOptionTests: XCTestCase {
    func testParseShorthandsAndKeywords() {
        XCTAssertEqual(LLMContextOption.parse("auto"), .auto)
        XCTAssertEqual(LLMContextOption.parse("AUTO"), .auto)
        XCTAssertEqual(LLMContextOption.parse("default"), .auto)
        XCTAssertEqual(LLMContextOption.parse("max"), .max)
        XCTAssertEqual(LLMContextOption.parse("MAX"), .max)
        XCTAssertEqual(LLMContextOption.parse("full"), .max)

        XCTAssertEqual(LLMContextOption.parse("32k"), .exact(32_768))
        XCTAssertEqual(LLMContextOption.parse("64K"), .exact(65_536))
        XCTAssertEqual(LLMContextOption.parse("128k"), .exact(131_072))
        XCTAssertEqual(LLMContextOption.parse("256k"), .exact(262_144))
        XCTAssertEqual(LLMContextOption.parse("512k"), .exact(524_288))
        XCTAssertEqual(LLMContextOption.parse("1m"), .exact(1_048_576))
        XCTAssertEqual(LLMContextOption.parse("1M"), .exact(1_048_576))
        XCTAssertEqual(LLMContextOption.parse("1.5m"), .exact(1_572_864))
        XCTAssertEqual(LLMContextOption.parse("131,072"), .exact(131_072))
        XCTAssertEqual(LLMContextOption.parse("131_072"), .exact(131_072))
        XCTAssertEqual(LLMContextOption.parse("  4096 "), .exact(4096))
        XCTAssertEqual(LLMContextOption.parse("64"), .exact(64))
    }

    func testParseRejectsInvalidValues() {
        XCTAssertNil(LLMContextOption.parse(""))
        XCTAssertNil(LLMContextOption.parse("   "))
        XCTAssertNil(LLMContextOption.parse("0"))
        XCTAssertNil(LLMContextOption.parse("63"))
        XCTAssertNil(LLMContextOption.parse("-32k"))
        XCTAssertNil(LLMContextOption.parse("0k"))
        XCTAssertNil(LLMContextOption.parse("0.01k"))
        XCTAssertNil(LLMContextOption.parse("abc"))
        XCTAssertNil(LLMContextOption.parse("32km"))
        XCTAssertNil(LLMContextOption.parse("100m"))
        XCTAssertNil(LLMContextOption.parse("nan"))
    }

    func testResolveAndFormatTokens() {
        XCTAssertNil(LLMContextOption.auto.resolve(maxPositions: 1_048_576))
        XCTAssertEqual(LLMContextOption.max.resolve(maxPositions: 1_048_576), 1_048_576)
        XCTAssertNil(LLMContextOption.max.resolve(maxPositions: nil))
        XCTAssertNil(LLMContextOption.max.resolve(maxPositions: 0))
        XCTAssertEqual(LLMContextOption.exact(131_072).resolve(maxPositions: 1_048_576), 131_072)

        XCTAssertEqual(LLMContextOption.formatTokens(512), "512")
        XCTAssertEqual(LLMContextOption.formatTokens(32_768), "32K")
        XCTAssertEqual(LLMContextOption.formatTokens(131_072), "128K")
        XCTAssertEqual(LLMContextOption.formatTokens(1_048_576), "1M")
        XCTAssertEqual(LLMContextOption.formatTokens(1_572_864), "1.5M")

        XCTAssertEqual(ChatChrome.formatCompactCount(1_048_576), "1M")
        XCTAssertEqual(ChatChrome.formatCompactCount(1_572_864), "1.5M")
        XCTAssertEqual(ChatChrome.formatCompactCount(131_072), "128K")

        let wrapped = ChatChrome.wrapPlainText(
            "Uses up to 100K tokens in 26.8GB of available GPU memory, then pages older context to SSD up to 1M tokens.",
            width: 72
        )
        XCTAssertEqual(wrapped.count, 2)
        XCTAssertTrue(wrapped.allSatisfy { $0.count <= 72 })
    }

    func testCommandsParseContextShorthands() throws {
        let chat = try Chat.parse(["qwen4-35b-a3b", "--context", "128k"])
        XCTAssertEqual(chat.context, .exact(131_072))

        let serve = try Serve.parse(["qwen4-35b-a3b", "--context", "1m"])
        XCTAssertEqual(serve.context, .exact(1_048_576))

        let runCmd = try Run.parse(["qwen4-35b-a3b", "--context", "max"])
        XCTAssertEqual(runCmd.context, .max)

        let bench = try Bench.parse(["qwen4-35b-a3b", "--context", "auto"])
        XCTAssertEqual(bench.context, .auto)

        XCTAssertThrowsError(try Chat.parse(["qwen4-35b-a3b", "--context", "10"]))
        XCTAssertThrowsError(try Serve.parse(["qwen4-35b-a3b", "--context", "bogus"]))
    }

    func testSlashCommandsIncludeContext() {
        let cmd = ChatSlashCommands.all.first { $0.name == "/context" }
        XCTAssertNotNil(cmd)
        XCTAssertEqual(cmd?.aliases, ["/ctx"])
        XCTAssertEqual(cmd?.category, "model")
    }

    func testServeContextRouteSecurityAndParsing() {
        // Cross-origin browser pages must not resize the host server's context window.
        let crossOrigin = ServeRequestGuard.check(
            method: "POST",
            path: "/v1/context",
            headers: ["host": "127.0.0.1:8080", "origin": "https://evil.example"],
            extraAllowedHosts: []
        )
        XCTAssertNotEqual(crossOrigin, .allow)

        let sameOrigin = ServeRequestGuard.check(
            method: "POST",
            path: "/v1/context",
            headers: ["host": "127.0.0.1:8080", "origin": "http://127.0.0.1:8080"],
            extraAllowedHosts: []
        )
        XCTAssertEqual(sameOrigin, .allow)

        let cliClient = ServeRequestGuard.check(
            method: "POST",
            path: "/v1/context",
            headers: ["host": "127.0.0.1:8080"],
            extraAllowedHosts: []
        )
        XCTAssertEqual(cliClient, .allow)

        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":"128k"}"#.utf8)), .exact(131_072))
        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":"1m"}"#.utf8)), .exact(1_048_576))
        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":"auto"}"#.utf8)), .auto)
        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":"max"}"#.utf8)), .max)
        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":null}"#.utf8)), .auto)
        XCTAssertEqual(Serve.parseContextUpdateRequest(Data(#"{"context":65536}"#.utf8)), .exact(65_536))
        XCTAssertNil(Serve.parseContextUpdateRequest(Data(#"{"context":true}"#.utf8)))
        XCTAssertNil(Serve.parseContextUpdateRequest(Data(#"{"context":16}"#.utf8)))
        XCTAssertNil(Serve.parseContextUpdateRequest(Data(#"{"context":"invalid"}"#.utf8)))
        XCTAssertNil(Serve.parseContextUpdateRequest(Data(#"{}"#.utf8)))
    }
}
