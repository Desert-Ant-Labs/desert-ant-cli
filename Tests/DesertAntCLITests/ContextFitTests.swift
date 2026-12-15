import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class ContextFitTests: XCTestCase {
    /// Stand-in renderer: one token per character, wrapped like a chat template.
    private func render(_ msgs: [LLMMessage]) -> String {
        msgs.map { "<\($0.role.rawValue)>\($0.content)</\($0.role.rawValue)>" }.joined() + "<assistant>"
    }

    func testTemplateRejectionIsNotMistakenForAFittingPrompt() {
        let msgs: [LLMMessage] = [
            .system("sys"),
            .user(String(repeating: "a", count: 400)),
            .assistant("ok"),
            .user("<tool_response>\nresult\n</tool_response>"),
            .user("and now?"),
        ]
        let fitted = LLMRuntime.fitMessagesToPromptBudget(messages: msgs, maxPromptTokens: 120) { cand in
            // Mimic Qwen's template, which raises when a tool response would lead the turn.
            if cand.count > 1, cand[1].content.hasPrefix("<tool_response>") { return [] }
            return Array(repeating: 1, count: self.render(cand).count)
        }
        XCTAssertFalse(fitted.tokens.isEmpty)
        XCTAssertLessThanOrEqual(fitted.tokens.count, 120)
        XCTAssertEqual(fitted.messages.last?.content, "and now?")
    }

    func testOversizedSingleMessageKeepsItsTailAndStaysWellFormed() {
        let body = String(repeating: "x", count: 2_000) + " QUESTION AT THE END"
        let msgs: [LLMMessage] = [.system("You are helpful."), .user(body)]
        var lastRendered = ""
        let fitted = LLMRuntime.fitMessagesToPromptBudget(messages: msgs, maxPromptTokens: 300) { cand in
            lastRendered = self.render(cand)
            return Array(lastRendered.utf8.map(Int.init))
        }
        XCTAssertLessThanOrEqual(fitted.tokens.count, 300)
        XCTAssertEqual(fitted.messages.first?.role, .system)
        XCTAssertTrue(fitted.messages.last?.content.hasSuffix("QUESTION AT THE END") ?? false)
        // The tokens are a real render of the kept messages, not a system prompt spliced onto a tail.
        XCTAssertEqual(fitted.tokens, Array(render(fitted.messages).utf8.map(Int.init)))
    }

    func testMaxTokensAlwaysClampsToTheContextWindow() {
        for requested in [32_000, 65_536, Int.max, 0, -1] {
            let n = LLMRuntime.effectiveMaxTokens(requested: requested, sessionContextLength: 32_768, promptTokens: 31_000)
            XCTAssertGreaterThanOrEqual(n, 1)
            XCTAssertLessThanOrEqual(31_000 + n, 32_768)
        }
    }
}
