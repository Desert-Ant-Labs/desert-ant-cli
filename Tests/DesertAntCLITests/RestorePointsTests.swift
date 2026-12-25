import XCTest
import LLM
@testable import DesertAntCLI

final class RestorePointsTests: XCTestCase {
    private struct DummyError: Error {}

    private final class MockPrefixSession: PrefixSession {
        struct Snap: Equatable {
            let id: Int
            let tokens: [Int]
        }

        var supportsRewind: Bool
        var kvTokens: [Int] = []
        var position: Int { kvTokens.count }
        var failRewind = false
        var failPrefillAtCall: Int? = nil
        var saveReturnsNil = false
        var failRestoreIds: Set<Int> = []

        private var nextSnapId = 1
        var prefillCalls: [(tokens: [Int], resetCache: Bool)] = []
        var rewindCalls: [Int] = []
        var restoreCalls: [Int] = []
        var saveCalls = 0

        init(supportsRewind: Bool) {
            self.supportsRewind = supportsRewind
        }

        func rewind(to newPosition: Int) throws {
            rewindCalls.append(newPosition)
            if failRewind || newPosition > kvTokens.count { throw DummyError() }
            kvTokens = Array(kvTokens.prefix(newPosition))
        }

        func prefill(tokens: [Int], resetCache: Bool) throws {
            prefillCalls.append((tokens, resetCache))
            if failPrefillAtCall == prefillCalls.count { throw DummyError() }
            if resetCache { kvTokens = [] }
            kvTokens.append(contentsOf: tokens)
        }

        func savePrefixSnapshot() -> Snap? {
            saveCalls += 1
            if saveReturnsNil { return nil }
            let id = nextSnapId
            nextSnapId += 1
            return Snap(id: id, tokens: kvTokens)
        }

        func restorePrefixSnapshot(_ snapshot: Snap) throws {
            restoreCalls.append(snapshot.id)
            if failRestoreIds.contains(snapshot.id) { throw DummyError() }
            kvTokens = snapshot.tokens
        }
    }

    func testRestorePointsBoundedToOnePerPlaceAndDiscardsLaterOnOverwrite() {
        var pts = RestorePoints<String>()
        pts.save(.system, [1, 2], "s1")
        pts.save(.userMessage, [1, 2, 3, 4], "u1")
        pts.save(.toolResult, [1, 2, 3, 4, 5], "t1")
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage, .toolResult])

        // Saving a new userMessage discards old userMessage AND later toolResult.
        pts.save(.userMessage, [1, 2, 6, 7], "u2")
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage])
        XCTAssertEqual(pts.points.last?.snapshot, "u2")
    }

    func testRestorePointsRestoresLatestMatchingAndDropsLaterInvalidPoints() {
        var pts = RestorePoints<String>()
        pts.save(.system, [1, 2], "sys")
        pts.save(.userMessage, [1, 2, 3, 4], "u1")
        pts.save(.toolResult, [1, 2, 3, 4, 5, 6], "t1")

        var restored: [String] = []
        // Matches system + u1, differs after u1 -> must drop t1 and restore u1.
        let pos = pts.restore(for: [1, 2, 3, 4, 99, 100]) { snap in restored.append(snap) }
        XCTAssertEqual(pos, 4)
        XCTAssertEqual(restored, ["u1"])
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage])

        // Edited earlier turn -> differs after system -> must drop u1 and restore sys.
        restored = []
        let pos2 = pts.restore(for: [1, 2, 77, 88]) { snap in restored.append(snap) }
        XCTAssertEqual(pos2, 2)
        XCTAssertEqual(restored, ["sys"])
        XCTAssertEqual(pts.points.map(\.place), [.system])
    }

    func testRestorePointsRequiresStrictPrefixAndFallsBackWhenRestoreThrows() {
        var pts = RestorePoints<String>()
        pts.save(.system, [1, 2], "sys")
        pts.save(.userMessage, [1, 2, 3, 4], "u1")

        // Equal-length prompt must NOT restore u1 (must leave >= 1 token to read); falls back to sys.
        var restored: [String] = []
        let pos = pts.restore(for: [1, 2, 3, 4]) { snap in restored.append(snap) }
        XCTAssertEqual(pos, 2)
        XCTAssertEqual(restored, ["sys"])

        // When latest matching snapshot throws on restore, pops it and falls back to earlier snapshot.
        pts.save(.userMessage, [1, 2, 3, 4], "u1_bad")
        restored = []
        let pos2 = pts.restore(for: [1, 2, 3, 4, 5]) { snap in
            if snap == "u1_bad" { throw DummyError() }
            restored.append(snap)
        }
        XCTAssertEqual(pos2, 2)
        XCTAssertEqual(restored, ["sys"])
    }

    func testNonRewindingFollowUpWithoutThoughtsReusesUserMessagePoint() {
        let session = MockPrefixSession(supportsRewind: false)
        var pts = RestorePoints<MockPrefixSession.Snap>()

        // Turn 1: [sys: 1,2] + [u1: 3,4,5] + [genPrompt: 6]
        let prompt1 = [1, 2, 3, 4, 5, 6]
        let r1 = PromptReuse.prepare(session, cached: [], prompt: prompt1, points: &pts, limit: 100) { place in
            switch place {
            case .system: return [1, 2]
            case .userMessage: return [1, 2, 3, 4, 5]
            case .toolResult: return nil
            }
        }
        XCTAssertEqual(r1.reused, 0)
        XCTAssertEqual(r1.held, 5)
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage])
        XCTAssertEqual(session.kvTokens, [1, 2, 3, 4, 5])

        // Simulate generating [6] + thinking [90,91,92] + answer [10,11]
        try! session.prefill(tokens: [6, 90, 91, 92, 10, 11], resetCache: false)
        let cachedAfterTurn1 = [1, 2, 3, 4, 5, 6, 90, 91, 92, 10, 11]

        // Turn 2: client strips thoughts [90,91,92] and appends u2 [20,21] + genPrompt [22]
        let prompt2 = [1, 2, 3, 4, 5, 10, 11, 20, 21, 22]
        let r2 = PromptReuse.prepare(session, cached: cachedAfterTurn1, prompt: prompt2, points: &pts, limit: 100) { place in
            switch place {
            case .system: return [1, 2]
            case .userMessage: return [1, 2, 3, 4, 5, 10, 11, 20, 21]
            case .toolResult: return nil
            }
        }
        // Restored .userMessage (5 tokens) instead of falling back to .system (2 tokens) or 0!
        XCTAssertEqual(r2.reused, 5)
        XCTAssertEqual(r2.held, 9)
        XCTAssertEqual(session.kvTokens, [1, 2, 3, 4, 5, 10, 11, 20, 21])
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage])
        XCTAssertEqual(pts.points.last?.tokens, [1, 2, 3, 4, 5, 10, 11, 20, 21])
    }

    func testSameFollowUpTwiceAndStopSequenceResetStillReuseRestorePoint() {
        let session = MockPrefixSession(supportsRewind: false)
        var pts = RestorePoints<MockPrefixSession.Snap>()
        let prompt1 = [1, 2, 3, 4, 5, 6]

        _ = PromptReuse.prepare(session, cached: [], prompt: prompt1, points: &pts, limit: 100) { place in
            place == .system ? [1, 2] : (place == .userMessage ? [1, 2, 3, 4, 5] : nil)
        }
        try! session.prefill(tokens: [6, 50, 51], resetCache: false)

        // Same exact prompt sent a second time (even if cachedTokens was cleared by a stop sequence!)
        let r2 = PromptReuse.prepare(session, cached: [], prompt: prompt1, points: &pts, limit: 100) { place in
            place == .system ? [1, 2] : (place == .userMessage ? [1, 2, 3, 4, 5] : nil)
        }
        XCTAssertEqual(r2.reused, 5)
        XCTAssertEqual(r2.held, 5)
        XCTAssertEqual(session.kvTokens, [1, 2, 3, 4, 5])
    }

    func testToolRoundsSaveAndReuseToolResultRestorePoint() {
        let session = MockPrefixSession(supportsRewind: false)
        var pts = RestorePoints<MockPrefixSession.Snap>()

        // Round 1 with tool result at end: [sys:1,2][u1:3,4][a1:5][tool1:6,7][gen:8]
        let promptTool1 = [1, 2, 3, 4, 5, 6, 7, 8]
        let r1 = PromptReuse.prepare(session, cached: [], prompt: promptTool1, points: &pts, limit: 100) { place in
            switch place {
            case .system: return [1, 2]
            case .userMessage: return [1, 2, 3, 4]
            case .toolResult: return [1, 2, 3, 4, 5, 6, 7]
            }
        }
        XCTAssertEqual(r1.held, 7)
        XCTAssertEqual(pts.points.map(\.place), [.system, .userMessage, .toolResult])

        // Model generates thought [90,91] + tool call 2 [9], client strips thought -> [1..7, 9, tool2:10,11, gen:12]
        try! session.prefill(tokens: [8, 90, 91, 9], resetCache: false)
        let promptTool2 = [1, 2, 3, 4, 5, 6, 7, 9, 10, 11, 12]
        let r2 = PromptReuse.prepare(session, cached: [1, 2, 3, 4, 5, 6, 7, 8, 90, 91, 9], prompt: promptTool2, points: &pts, limit: 100) { place in
            switch place {
            case .system: return [1, 2]
            case .userMessage: return [1, 2, 3, 4]
            case .toolResult: return [1, 2, 3, 4, 5, 6, 7, 9, 10, 11]
            }
        }
        XCTAssertEqual(r2.reused, 7)
        XCTAssertEqual(r2.held, 10)
        XCTAssertEqual(session.kvTokens, [1, 2, 3, 4, 5, 6, 7, 9, 10, 11])
    }

    func testSaveSnapshotReturningNilStopsChunkedPrefillCleanly() {
        let session = MockPrefixSession(supportsRewind: false)
        session.saveReturnsNil = true
        var pts = RestorePoints<MockPrefixSession.Snap>()

        let prompt = [1, 2, 3, 4, 5, 6]
        let r = PromptReuse.prepare(session, cached: [], prompt: prompt, points: &pts, limit: 100) { place in
            place == .system ? [1, 2] : (place == .userMessage ? [1, 2, 3, 4, 5] : nil)
        }
        XCTAssertEqual(r.reused, 0)
        XCTAssertEqual(r.held, 2)
        XCTAssertEqual(session.saveCalls, 1)
        XCTAssertTrue(pts.points.isEmpty)
    }

    func testRewindingModelUsesRewindAndNeverSavesSnapshots() {
        let session = MockPrefixSession(supportsRewind: true)
        var pts = RestorePoints<MockPrefixSession.Snap>()
        try! session.prefill(tokens: [1, 2, 3, 4, 90, 91], resetCache: true)

        let r = PromptReuse.prepare(session, cached: [1, 2, 3, 4, 90, 91], prompt: [1, 2, 3, 4, 10, 11], points: &pts, limit: 100) { _ in
            XCTFail("Rewinding session must not query restore point boundaries")
            return nil
        }
        XCTAssertEqual(r.reused, 4)
        XCTAssertEqual(r.held, 4)
        XCTAssertEqual(session.rewindCalls, [4])
        XCTAssertEqual(session.saveCalls, 0)
        XCTAssertTrue(pts.points.isEmpty)
    }

    func testContextLimitOverflowClearsPointsAndForcesFullReset() {
        let session = MockPrefixSession(supportsRewind: false)
        var pts = RestorePoints<MockPrefixSession.Snap>()
        let r1 = PromptReuse.prepare(session, cached: [], prompt: [1, 2, 3, 4], points: &pts, limit: 20) { place in
            place == .system ? [1, 2] : nil
        }
        XCTAssertEqual(r1.held, 2)
        XCTAssertEqual(pts.points.count, 1)

        // Prompt length reaches limit (6 >= 6) -> reuse.held resets to 0 and points cleared.
        let r2 = PromptReuse.prepare(session, cached: [1, 2, 3, 4], prompt: [1, 2, 5, 6, 7, 8], points: &pts, limit: 6) { place in
            place == .system ? [1, 2] : nil
        }
        XCTAssertEqual(r2.reused, 0)
        XCTAssertEqual(r2.held, 0)
        XCTAssertTrue(pts.points.isEmpty)
    }

    func testInklingRenderHonorsAddGenerationPromptFalse() {
        let msgs = [
            LLMMessage(role: .system, content: "You are helpful."),
            LLMMessage(role: .user, content: "Hello"),
        ]
        let tool = ServeToolDefinition(name: "ping", description: "Ping.", parameters: nil)
        let withGen = ServeToolCodec.renderInklingPrompt(
            messages: msgs,
            tools: [tool],
            toolChoice: "auto",
            thinking: false,
            reasoningEffort: "none",
            addGenerationPrompt: true,
            systemPrefixOnly: false
        )
        let withoutGen = ServeToolCodec.renderInklingPrompt(
            messages: msgs,
            tools: [tool],
            toolChoice: "auto",
            thinking: false,
            reasoningEffort: "none",
            addGenerationPrompt: false,
            systemPrefixOnly: false
        )
        XCTAssertTrue(withGen.hasPrefix(withoutGen))
        XCTAssertTrue(withGen.hasSuffix("<|message_model|><|content_thinking|><|end_message|>"))
        XCTAssertFalse(withoutGen.hasSuffix("<|message_model|><|content_thinking|><|end_message|>"))
    }
}
