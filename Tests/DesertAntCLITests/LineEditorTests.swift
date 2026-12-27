import XCTest
@testable import DesertAntCLI

final class LineEditorTests: XCTestCase {
    func testOnlyAMessageStopsTheCheckWhileTyping() {
        XCTAssertTrue(LineEditor.isMessageStart(Array("Now add")))
        XCTAssertFalse(LineEditor.isMessageStart(Array("No")))
        XCTAssertFalse(LineEditor.isMessageStart(Array("/check now")))
    }

    func testTurnInputStateCoalescesPastedNewlinesIntoSingleQueuedMessage() {
        var state = TurnInputState()
        for b in Array("Line 1".utf8) { _ = state.handleByte(b) }
        _ = state.appendPastedNewline()
        for b in Array("Line 2 with ~tilde~".utf8) { _ = state.handleByte(b) }
        _ = state.appendPastedNewline()
        for b in Array("Line 3".utf8) { _ = state.handleByte(b) }
        let ev = state.handleByte(0x0D)
        XCTAssertEqual(ev, .queued("Line 1\nLine 2 with ~tilde~\nLine 3"))
    }
}
