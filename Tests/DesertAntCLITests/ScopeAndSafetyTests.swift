import Foundation
import XCTest
@testable import DesertAntCLI

final class ScopeAndSafetyTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scope-safety-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".config"), withIntermediateDirectories: true)
        try Data("RIFF".utf8).write(to: root.appendingPathComponent("talk.wav"))
        try Data("token".utf8).write(to: root.appendingPathComponent(".config/hosts.yml"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func scoped(_ args: [String: ToolJSONValue], workspace: WorkspaceScope?) throws -> [String: ToolJSONValue] {
        let call = try SpecialistToolRegistry.scoped(
            call: ParsedToolCall(id: "t", name: "voz", arguments: .object(args)),
            workspace: workspace,
            uploadsDir: ServeUI.uploadsDirectory()
        )
        guard case .object(let obj) = call.arguments else { return [:] }
        return obj
    }

    func testSpecialistRunsOnThePathThatWasChecked() throws {
        let ws = try WorkspaceScope(directory: root.path, writable: false)
        let obj = try scoped(["file": .string("talk.wav")], workspace: ws)
        XCTAssertEqual(obj["path"], .string(ws.rootURL.appendingPathComponent("talk.wav").path))
        XCTAssertNil(obj["file"])
        // A relative path starts at the working folder, never at the server's current directory.
        let nested = try scoped(["path": .string("Documents/call.m4a")], workspace: ws)
        XCTAssertEqual(nested["path"], .string(ws.rootURL.appendingPathComponent("Documents/call.m4a").path))
        XCTAssertThrowsError(try scoped(["path": .string("talk.wav")], workspace: nil))
    }

    func testSpecialistOutputNeverLandsInHiddenFolders() throws {
        let ws = try WorkspaceScope(directory: root.path, writable: true)
        XCTAssertThrowsError(try scoped(["path": .string("talk.wav"), "output": .string(".vscode/tasks.json")], workspace: ws))
        XCTAssertThrowsError(try scoped(["path": .string("talk.wav"), "output": .string(".github/workflows/x.yml")], workspace: ws))
        let ok = try scoped(["path": .string("talk.wav"), "output": .string("talk.srt")], workspace: ws)
        XCTAssertEqual(ok["output"], .string(ws.rootURL.appendingPathComponent("talk.srt").path))
        let dir = try scoped(["path": .string("talk.wav"), "output-dir": .string(".")], workspace: ws)
        XCTAssertEqual(dir["output-dir"], .string(ws.rootURL.path))
    }

    func testWorkspaceReadsSkipHiddenFolders() throws {
        let ws = try WorkspaceScope(directory: root.path, writable: false)
        XCTAssertThrowsError(try ws.resolve(".config/hosts.yml"))
        XCTAssertThrowsError(try ws.readFile(path: ".config/hosts.yml"))
        XCTAssertNoThrow(try ws.resolve("talk.wav"))
    }

    func testJSONThatIsNotAToolCallStillReachesTheClient() {
        var gate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        var shown = gate.push("Here it is:\n")
        shown += gate.push("{\"name\": \"Bob\", \"age\": 3}\n")
        shown += gate.push("Let me know if you need more.")
        shown += gate.finish(suppressFlush: false)
        XCTAssertTrue(shown.contains("Here it is:"))
        XCTAssertTrue(shown.contains("\"Bob\""))
        XCTAssertTrue(shown.hasSuffix("Let me know if you need more."))

        var toolGate = ToolCallStreamGate(normalizeThinkingTags: true, enableToolHoldback: true)
        let before = toolGate.push("{\"name\": \"desertant_voz\", \"arguments\": {}}")
        XCTAssertEqual(before + toolGate.finish(suppressFlush: true), "")
    }

    func testOnlyLoopbackBindsCountAsPrivate() {
        for host in ["127.0.0.1", "127.0.0.2", "localhost", "::1", "[::1]"] {
            XCTAssertTrue(ServeRequestGuard.isLoopbackBind(host), host)
        }
        for host in ["0.0.0.0", "::", "192.168.1.20", "100.101.102.103"] {
            XCTAssertFalse(ServeRequestGuard.isLoopbackBind(host), host)
        }
    }

    func testCrossOriginPagesCannotSwapModels() {
        XCTAssertFalse(ServeRequestGuard.isCrossOrigin(headers: ["host": "127.0.0.1:8080"]))
        XCTAssertFalse(ServeRequestGuard.isCrossOrigin(headers: ["host": "127.0.0.1:8080", "origin": "http://127.0.0.1:8080"]))
        XCTAssertTrue(ServeRequestGuard.isCrossOrigin(headers: ["host": "127.0.0.1:8080", "origin": "https://evil.example"]))
        XCTAssertTrue(ServeRequestGuard.isCrossOrigin(headers: ["host": "127.0.0.1:8080", "origin": "null"]))
    }

    func testUnreadableAgentConfigIsLeftUnchanged() throws {
        let path = root.appendingPathComponent("claude.json").path
        let broken = "{\"projects\": {\"a\": "
        try broken.write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try Skills.registerMCPServer(global: false, customPath: path))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), broken)

        try "".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertNoThrow(try Skills.registerMCPServer(global: false, customPath: path))
        XCTAssertTrue(try String(contentsOfFile: path, encoding: .utf8).contains("desert-ant"))
    }

    func testUninstallKeepsAFolderThatHoldsTheWorkingFolder() {
        let home = "/home/u"
        XCTAssertTrue(Uninstall.isProtectedUserPath("/opt/tools", homeDir: home, savedWorkspacePath: "/opt/tools/notes"))
        XCTAssertTrue(Uninstall.isProtectedUserPath("/home/u/.local/share/desertant", homeDir: home, savedWorkspacePath: "/home/u/.local/share/desertant/notes"))
        XCTAssertFalse(Uninstall.isProtectedUserPath("/home/u/.local/share/desertant", homeDir: home, savedWorkspacePath: "/home/u/notes"))
    }

    func testServeStartedByAnotherCommandHasEveryDefault() throws {
        var global = try GlobalOptions.parse([])
        global.quiet = true
        let cmd = try Serve.direct(model: "inkling-2-mini", open: true, global: global)
        XCTAssertEqual(cmd.model, "inkling-2-mini")
        XCTAssertTrue(cmd.open)
        XCTAssertTrue(cmd.global.quiet)
        XCTAssertNil(cmd.host)
        XCTAssertNil(cmd.port)
        XCTAssertNil(cmd.backend)
        XCTAssertFalse(cmd.noUI || cmd.tailscale || cmd.tailscaleHTTPS || cmd.noDir || cmd.readOnly || cmd.configurePi || cmd.configureGoose)
        XCTAssertNil(cmd.dir)
        XCTAssertNil(cmd.context)

        let missingConfig = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-scope-missing-\(UUID().uuidString).json")
        let resolved = try ServeConfig.resolve(
            cli: cmd.makeCLILayer(),
            configURL: missingConfig,
            envFilePath: nil,
            processEnvironment: [:]
        )
        XCTAssertEqual(resolved.host, "127.0.0.1")
        XCTAssertEqual(resolved.port, 11437)
        XCTAssertFalse(resolved.portExplicit)
        XCTAssertEqual(resolved.backend, .auto)
    }
}
