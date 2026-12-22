import Foundation
import XCTest
@testable import DesertAntCLI

final class StopSequenceTests: XCTestCase {

    func testMultiTokenStopSplitsAcrossChunksWithoutLeakingPrefix() {
        var filter = StopSequenceFilter(sequences: ["Observation:"])
        var emitted = ""

        // Normal text flows immediately; trailing "Obs" is held back.
        let r1 = filter.push("Answer is 42.\nObs")
        XCTAssertNil(r1.matched)
        XCTAssertEqual(r1.emit, "Answer is 42.\n")
        emitted += r1.emit

        // Still a prefix of "Observation:" -> remains held back.
        let r2 = filter.push("ervation")
        XCTAssertNil(r2.matched)
        XCTAssertEqual(r2.emit, "")

        // Completes "Observation:" plus extra trailing text in the same token -> stops cleanly.
        let r3 = filter.push(": trailing text that must not appear")
        XCTAssertEqual(r3.matched, "Observation:")
        XCTAssertEqual(r3.emit, "")
        XCTAssertTrue(filter.didMatch)
        XCTAssertEqual(filter.matchedSequence, "Observation:")

        // finish() does not flush anything after a match.
        XCTAssertEqual(filter.finish(), "")
        XCTAssertEqual(emitted, "Answer is 42.\n")
    }

    func testFalseAlarmPrefixFlushesPromptly() {
        var filter = StopSequenceFilter(sequences: ["Observation:"])
        let r1 = filter.push("Hello Obs")
        XCTAssertEqual(r1.emit, "Hello ")
        XCTAssertNil(r1.matched)

        // Diverges from "Observation:" -> flushes "Observer" immediately.
        let r2 = filter.push("erver world")
        XCTAssertEqual(r2.emit, "Observer world")
        XCTAssertNil(r2.matched)

        XCTAssertEqual(filter.finish(), "")
        XCTAssertFalse(filter.didMatch)
    }

    func testHeldPrefixFlushesAtEndOfStreamWhenNoStopMatches() {
        var filter = StopSequenceFilter(sequences: ["</stop>"])
        let r1 = filter.push("Done </st")
        XCTAssertEqual(r1.emit, "Done ")
        XCTAssertNil(r1.matched)

        // Generation ended naturally before completing "</stop>".
        let tail = filter.finish()
        XCTAssertEqual(tail, "</st")
        XCTAssertFalse(filter.didMatch)
    }

    func testMultipleStopSequencesPickEarliestOccurrence() {
        var filter = StopSequenceFilter(sequences: ["END", "STOP"])
        let r = filter.push("alpha STOP beta END")
        XCTAssertEqual(r.emit, "alpha ")
        XCTAssertEqual(r.matched, "STOP")
    }

    func testEmptyStopSequencesPassThroughUnchanged() {
        var filter = StopSequenceFilter(sequences: [])
        XCTAssertFalse(filter.isEnabled)
        let r = filter.push("anything")
        XCTAssertEqual(r.emit, "anything")
        XCTAssertNil(r.matched)
        XCTAssertEqual(filter.finish(), "")
    }

    func testAnthropicFormatReportsStopSequenceAndReason() throws {
        let metrics = LLMGenerationMetrics(
            promptTokens: 12,
            generatedTokens: 8,
            prefillSeconds: 0.1,
            decodeSeconds: 0.2,
            ttftMs: 100,
            promptTokPerSec: 120,
            decodeTokPerSec: 40,
            dirtyMemoryBytes: 0,
            stopped: true,
            matchedStopSequence: "Observation:",
            speculative: false,
            backend: "Metal"
        )

        let data = AnthropicFormat.encodeMessage(
            id: "msg_1",
            model: "qwen3.5-4b",
            content: "Thought: check status",
            metrics: metrics
        )
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["stop_reason"] as? String, "stop_sequence")
        XCTAssertEqual(obj["stop_sequence"] as? String, "Observation:")

        let sse = AnthropicFormat.encodeMessageDelta(
            stopped: metrics.stopped,
            inputTokens: metrics.promptTokens,
            outputTokens: metrics.generatedTokens,
            stopSequence: metrics.matchedStopSequence
        )
        XCTAssertTrue(sse.contains(#""stop_reason":"stop_sequence""#))
        XCTAssertTrue(sse.contains(#""stop_sequence":"Observation:""#))
    }

    func testOpenAIFormatReportsFinishReasonStopOnStopSequence() throws {
        let metrics = LLMGenerationMetrics(
            promptTokens: 12,
            generatedTokens: 8,
            prefillSeconds: 0.1,
            decodeSeconds: 0.2,
            ttftMs: 100,
            promptTokPerSec: 120,
            decodeTokPerSec: 40,
            dirtyMemoryBytes: 0,
            stopped: true,
            matchedStopSequence: "Observation:",
            speculative: false,
            backend: "Metal"
        )
        let data = OpenAIFormat.encodeCompletion(
            id: "chatcmpl-1",
            created: 1,
            model: "qwen3.5-4b",
            content: "Thought: check status",
            metrics: metrics
        )
        let obj = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let choices = try XCTUnwrap(obj["choices"] as? [[String: Any]])
        XCTAssertEqual(choices.first?["finish_reason"] as? String, "stop")
    }

    func testBenchmarkAliasResolvesToBenchCommand() throws {
        XCTAssertTrue(Bench.configuration.aliases.contains("benchmark"))
        let parsed = try DesertAnt.parseAsRoot(["benchmark", "qwen3.5-4b", "--json"])
        XCTAssertTrue(parsed is Bench)
    }
}
