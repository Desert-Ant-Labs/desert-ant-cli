import XCTest
@testable import DesertAntCLI

/// A check that runs inside the turn, as on Windows, replaces files that the person approved in another version.
final class CorrectionApprovalTests: XCTestCase {
    private func host(_ body: (TurnWorkspaceHost, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("correction-\(UUID().uuidString)")
        let root = folder.appendingPathComponent("work"), state = folder.appendingPathComponent("state")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try "1\n".write(to: root.appendingPathComponent("total.txt"), atomically: true, encoding: .utf8)
        try body(TurnWorkspaceHost(
            workspace: WorkspaceScope(directory: root.path, writable: true),
            locks: WorkspaceLockStore(storageDirectory: state),
            editHistory: WorkspaceEditHistory(storageDirectory: state, workspaceRoot: root),
            currentTurnId: "t1", request: "Write the total.", checkEnabled: true, turnMode: .ask, activeTier: .large,
            preTurnConvo: [], preTurnStartIndex: 0
        ), root.appendingPathComponent("total.txt"))
    }

    private let correction = HarnessEngine.HostQuery.applyFiles(files: ["total.txt": Data("2\n".utf8)])

    func testADeclinedCorrectionKeepsTheFile() throws {
        try host { host, file in
            var asked: [ToolAction] = []
            host.approveCorrection = { asked.append($0); return false }
            XCTAssertEqual(host.handleQuery(correction), .filesApplied(false))
            XCTAssertEqual(asked.map(\.matchTarget), ["total.txt"])
            XCTAssertTrue(asked.allSatisfy(\.forcePrompt))
            XCTAssertTrue(host.correctionDeclined)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "1\n")
        }
    }

    func testAnApprovedCorrectionReplacesTheFile() throws {
        try host { host, file in
            host.approveCorrection = { _ in true }
            XCTAssertEqual(host.handleQuery(correction), .filesApplied(true))
            XCTAssertFalse(host.correctionDeclined)
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "2\n")
        }
    }

    func testAFileThatChangedMeanwhileIsNeverAskedAbout() throws {
        try host { host, file in
            try "3\n".write(to: file, atomically: true, encoding: .utf8)
            host.approveCorrection = { _ in XCTFail("asked"); return true }
            XCTAssertEqual(host.handleQuery(correction), .filesApplied(false))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "3\n")
        }
    }
}
