import XCTest
@testable import DesertAntCLI

final class LineEditorTests: XCTestCase {
    func testOnlyAMessageStopsTheCheckWhileTyping() {
        XCTAssertTrue(LineEditor.isMessageStart(Array("Now add")))
        XCTAssertFalse(LineEditor.isMessageStart(Array("No")))
        XCTAssertFalse(LineEditor.isMessageStart(Array("/check now")))
    }
}
