import XCTest
@testable import DesertAntCLI

final class PrivateServerTests: XCTestCase {
    private func request(_ model: String?, folder: Bool = true, tools: Bool = true, context: LLMContextOption? = nil) throws -> LLMRun.Request {
        let root = FileManager.default.temporaryDirectory
        return LLMRun.Request(
            modelQuery: model, modelPath: nil, modelDir: nil, editionPreference: .standard, promptParts: [], explicitInput: nil,
            systemPrompt: nil, maxTokens: nil, temperature: 0.6, seed: 1, context: context, noSpec: true, backend: .cpu, checkHardware: false,
            hideThink: false, noThink: false, showStats: false, hideStats: false, canvasLength: nil, entropyBound: nil, maxSteps: nil, liveCanvas: false,
            enableTools: tools, workspace: folder ? try WorkspaceScope(directory: root.path, writable: true) : nil, conversational: true)
    }

    func testStartsOnlyForWorkInAFolder() throws {
        XCTAssertTrue(PrivateServer.isNeeded(for: try request("inkling-2-mini"), useHarness: true))
        XCTAssertTrue(PrivateServer.isNeeded(for: try request("inkling-2-mini", tools: false), useHarness: true))
        XCTAssertFalse(PrivateServer.isNeeded(for: try request("inkling-2-mini", folder: false), useHarness: true))
        XCTAssertFalse(PrivateServer.isNeeded(for: try request(nil), useHarness: true))
        XCTAssertFalse(PrivateServer.isNeeded(for: try request("inkling-2-mini"), useHarness: false))
    }

    func testPassesTheChatOptionsOn() throws {
        let args = PrivateServer.arguments(for: try request("inkling-2-mini", context: .exact(32_768)), port: 4000)
        let line = args.joined(separator: " ")
        for part in ["serve inkling-2-mini", "--host 127.0.0.1", "--port 4000", "--context 32768", "--edition standard", "--backend cpu", "--no-spec", "--no-hardware-check", "--no-dir"] {
            XCTAssertTrue(line.contains(part), part)
        }
    }
}
