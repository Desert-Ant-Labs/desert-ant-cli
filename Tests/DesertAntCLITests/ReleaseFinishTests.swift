import ArgumentParser
import LLM
import XCTest
@testable import DesertAntCLI

final class ReasoningStreamSplitterTests: XCTestCase {
    private func run(_ chunks: [String]) -> (reasoning: String, content: String) {
        var splitter = OpenAIFormat.ReasoningStreamSplitter()
        var segments: [OpenAIFormat.ReasoningStreamSplitter.Segment] = []
        for chunk in chunks { segments += splitter.push(chunk) }
        segments += splitter.finish()
        return (segments.compactMap(\.reasoning).joined(), segments.compactMap(\.content).joined())
    }

    func testThinkingMovesOutOfContent() {
        let out = run(["<think>Count the ones that stay.</think>", "9"])
        XCTAssertEqual(out.reasoning, "Count the ones that stay.")
        XCTAssertTrue(out.content.contains("9"))
        XCTAssertFalse(out.content.contains("<think>"))
    }

    func testTagsSplitAcrossChunks() {
        let out = run(["<thi", "nk>plan</th", "ink>answer"])
        XCTAssertEqual(out.reasoning, "plan")
        XCTAssertTrue(out.content.hasSuffix("answer"))
        XCTAssertFalse(out.content.contains("<"))
    }

    func testPlainAnswerPassesThrough() {
        let out = run(["4 is ", "the answer"])
        XCTAssertEqual(out.reasoning, "")
        XCTAssertEqual(out.content, "4 is the answer")
    }
}

final class InklingNoThinkTests: XCTestCase {
    /// Without tools, --no-think asks for effort 0 and prefills nothing: the model reasons briefly, then answers, and
    /// the reasoning is hidden. Opening the answer channel early made it answer first and reason after the answer.
    func testNoThinkAsksForEffortZeroWithoutPrefill() {
        let messages = [LLMMessage(role: .user, content: "What is 6 * 7?")]
        let off = ServeToolCodec.renderInklingPrompt(messages: messages, thinking: false)
        XCTAssertTrue(off.contains("Thinking effort level: 0<"), off)
        XCTAssertTrue(off.hasSuffix("<|message_user|><|content_text|>What is 6 * 7?<|end_message|>"), off)
        XCTAssertFalse(off.contains("<|message_model|>"), off)
        let on = ServeToolCodec.renderInklingPrompt(messages: messages, thinking: true)
        XCTAssertTrue(on.contains("Thinking effort level: 0.9"), on)
    }

    func testNoThinkWithToolsStillClosesAnEmptyThinkingBlock() {
        let messages = [LLMMessage(role: .user, content: "What time is it?")]
        let tool = ServeToolDefinition(name: "clock", description: "Current time", parameters: nil)
        let off = ServeToolCodec.renderInklingPrompt(messages: messages, tools: [tool], toolChoice: "auto", thinking: false)
        XCTAssertTrue(off.hasSuffix("<|message_model|><|content_thinking|><|end_message|>"), off)
    }

    /// The --no-think stream hides the reasoning Inkling writes before its answer.
    func testNoThinkStreamShowsOnlyTheAnswer() {
        var filter = ThinkStreamFilter(hideThink: true, palette: Palette(enabled: false))
        let chunks = ["<|message_model|><|content_thinking|>", "6 * 7 = 42.", "<|end_message|>",
                      "<|message_model|><|content_text|>", "42", "<|end_message|>"]
        let out = chunks.map { filter.push($0) }.joined() + filter.finish()
        XCTAssertEqual(out, "42")
    }
}

final class DownloadLockTests: XCTestCase {
    func testKeysAreSafeFileNames() {
        XCTAssertEqual(DownloadLock.sanitizeKey("desert-ant-labs/voz@v0.7.0"), "desert-ant-labs_voz_v0.7.0")
        XCTAssertEqual(DownloadLock.sanitizeKey("../../etc"), "_.._etc")
        XCTAssertEqual(DownloadLock.sanitizeKey(""), "default")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("da-lock-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        XCTAssertEqual(DownloadLock.lockFilePath(for: "voz", cacheRoot: root), root + "/.locks/voz.lock")
    }

    func testSameKeyRunsOneAtATime() async {
        actor Counter {
            var active = 0, peak = 0
            func enter() { active += 1; peak = max(peak, active) }
            func leave() { active -= 1 }
        }
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    try? await DownloadLock.withLock(key: "release-qa-lock-test") {
                        await counter.enter()
                        try? await Task.sleep(nanoseconds: 20_000_000)
                        await counter.leave()
                    }
                }
            }
        }
        let peak = await counter.peak
        XCTAssertEqual(peak, 1)
    }
}

final class ReleaseCommandTests: XCTestCase {
    func testCacheCleanWithoutForceFails() throws {
        let cache = try XCTUnwrap(DesertAnt.parseAsRoot(["cache", "--clean"]) as? Cache)
        XCTAssertThrowsError(try cache.run()) { error in
            XCTAssertEqual((error as? ExitCode)?.rawValue, ExitCode.failure.rawValue)
        }
    }

    func testInfoResolvesAntkFileAndFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("da-info-\(UUID().uuidString)")
        let ant = dir.appendingPathComponent("ant")
        try FileManager.default.createDirectory(at: ant, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = ant.appendingPathComponent("model-silver.antk")
        FileManager.default.createFile(atPath: file.path, contents: Data())
        let expected = file.standardizedFileURL.path
        XCTAssertEqual(try Info.resolveLocalAntkPath(file.path), expected)
        XCTAssertEqual(try Info.resolveLocalAntkPath(dir.path), expected)
        XCTAssertThrowsError(try Info.resolveLocalAntkPath(dir.appendingPathComponent("missing.antk").path))
        XCTAssertNil(try Info.resolveLocalAntkPath("emo"))
    }

    func testUninstallDryRunParsesAndProtectsUserFolders() throws {
        let cmd = try XCTUnwrap(DesertAnt.parseAsRoot(["uninstall", "--dry-run"]) as? Uninstall)
        XCTAssertTrue(cmd.dryRun)
        let home = "/home/someone"
        XCTAssertTrue(Uninstall.isProtectedUserPath(home, homeDir: home))
        XCTAssertTrue(Uninstall.isProtectedUserPath(home + "/DesertAnt", homeDir: home))
        XCTAssertTrue(Uninstall.isProtectedUserPath(home + "/DesertAnt/notes.md", homeDir: home))
        XCTAssertTrue(Uninstall.isProtectedUserPath("/", homeDir: home))
        XCTAssertFalse(Uninstall.isProtectedUserPath(home + "/.local/share/desertant", homeDir: home))
    }

    func testScoopCopyBelongsToScoop() {
        XCTAssertEqual(Uninstall.detectInstallMethod(executablePath: #"C:\Users\someone\scoop\apps\desertant\current\desertant.exe"#), .scoop)
        XCTAssertEqual(Uninstall.detectInstallMethod(executablePath: #"D:\Tools\apps\desertant\current\desertant.exe"#), .scoop)
        XCTAssertEqual(Uninstall.externalCommand(for: .scoop), "scoop uninstall desertant")
        XCTAssertFalse(Release.isScoop(#"C:/Users/someone/AppData/Local/Programs/desertant/desertant.exe"#))
        XCTAssertFalse(Release.isScoop("/srv/apps/desertant/current/desertant"))
    }

    func testScoopVersionFolderUnderAnyRoot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let exe = dir.appendingPathComponent("desertant.exe").path
        XCTAssertFalse(Release.isScoop(exe))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("install.json"))
        try Data("{}".utf8).write(to: dir.appendingPathComponent("manifest.json"))
        XCTAssertTrue(Release.isScoop(exe))
    }
}

final class CUDALibraryLocationTests: XCTestCase {
    private let lib = "/opt/da/libantcuda_llm.so"

    func testUsesTheCopyBesideTheBinary() {
        let found = CUDALibraryLocation.path(environment: [:], executablePath: "/opt/da/desertant") { $0 == self.lib }
        XCTAssertEqual(found, lib)
    }

    func testFollowsTheSymlinkToTheInstallFolder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("da-cuda-\(UUID().uuidString)")
        let home = dir.appendingPathComponent("share"), bin = dir.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        FileManager.default.createFile(atPath: home.appendingPathComponent("desertant").path, contents: Data())
        FileManager.default.createFile(atPath: home.appendingPathComponent(CUDALibraryLocation.fileName).path, contents: Data())
        try FileManager.default.createSymbolicLink(atPath: bin.appendingPathComponent("da").path,
                                                   withDestinationPath: home.appendingPathComponent("desertant").path)
        let found = CUDALibraryLocation.path(environment: [:], executablePath: bin.appendingPathComponent("da").path)
        XCTAssertEqual(found.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
                       home.appendingPathComponent(CUDALibraryLocation.fileName).resolvingSymlinksInPath().path)
    }

    func testLeavesAUserChoiceAlone() {
        XCTAssertNil(CUDALibraryLocation.path(environment: ["ANT_CUDA_LLM_LIB": "/elsewhere.so"],
                                              executablePath: "/opt/da/desertant") { _ in true })
        XCTAssertNil(CUDALibraryLocation.path(environment: ["LD_LIBRARY_PATH": "/usr/local/cuda/lib:/sys"],
                                              executablePath: "/opt/da/desertant") { $0 == "/sys/libantcuda_llm.so" || $0 == self.lib })
    }

    func testNoLibraryMeansNoChange() {
        XCTAssertNil(CUDALibraryLocation.path(environment: [:], executablePath: "/opt/da/desertant") { _ in false })
        XCTAssertNil(CUDALibraryLocation.path(environment: [:], executablePath: nil) { _ in true })
    }
}
