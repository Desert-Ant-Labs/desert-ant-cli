import ArgumentParser
import Foundation
import XCTest
#if os(Windows)
import WinSDK
#endif
@testable import DesertAntCLI

final class RemoveTests: XCTestCase {
    private var base: URL!
    private var root: String { base.appendingPathComponent("desert-ant-models").path }

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("rm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base.appendingPathComponent("desert-ant-models").path,
                                                withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    // MARK: helpers

    private func write(_ relative: String, _ text: String = "bytes", under dir: String? = nil) throws {
        let path = ((dir ?? root) as NSString).appendingPathComponent(relative)
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
    }

    private func exists(_ relative: String) -> Bool {
        CacheRemoval.exists((root as NSString).appendingPathComponent(relative))
    }

    /// Lays out a location the way the store leaves it: the files, then the manifest naming them.
    private func install(_ location: String, requested: [String], files: [String]) throws {
        for file in files { try write("\(location)/\(file)") }
        var lines = ["DAL1"] + requested.map { "R\t\($0)" }
        lines += files.map { "F\t\($0)\t5\t\(String(repeating: "a", count: 64))" }
        try write("\(location)/.dal-meta/manifest", lines.joined(separator: "\n"))
        try write("\(location)/.dal-meta/stamps", (["DALS1"] + files.map { "S\t\($0)\t5\t1\t1\t\(String(repeating: "a", count: 64))" }).joined(separator: "\n"))
    }

    private struct Edition {
        let location: String
        let weight: String
        let tokenizer: String
    }

    /// A curated model whose two editions share one location, and so one tokenizer.
    private func sharedModel() throws -> (CuratedLLM, silver: Edition, standard: Edition) {
        for entry in LLMCatalog.all {
            guard let s = entry.descriptor(for: .silver), let d = entry.descriptor(for: .standard),
                  let sRepo = s.repo, let sRev = s.revision, let sFile = s.file, let sTok = s.tokenizerFile,
                  let dRepo = d.repo, let dRev = d.revision, let dFile = d.file, let dTok = d.tokenizerFile,
                  sRepo == dRepo, sRev == dRev, sTok == dTok else { continue }
            return (entry,
                    Edition(location: "\(sRepo)/\(sRev)", weight: sFile, tokenizer: sTok),
                    Edition(location: "\(dRepo)/\(dRev)", weight: dFile, tokenizer: dTok))
        }
        throw XCTSkip("No curated model keeps both editions in one location.")
    }

    // MARK: tests

    func testRemovesEveryEditionOfALanguageModelAndNothingElse() throws {
        let (entry, silver, standard) = try sharedModel()
        try install(silver.location, requested: [silver.weight, silver.tokenizer, standard.weight],
                    files: [silver.weight, silver.tokenizer, standard.weight])
        try write("\(silver.location)/.dal-meta/\(standard.weight).part", "half")
        try install("desert-ant-labs/emo/v0.8.0", requested: ["emo.antk"], files: ["emo.antk"])

        let target = try CacheRemoval.resolveTarget(entry.id)
        let plan = CacheRemoval.plan(for: target, root: root)
        XCTAssertEqual(Set(plan.editions), ["silver", "standard"])
        XCTAssertEqual(Set(plan.shownFiles.map(\.path)), [
            "\(silver.location)/\(silver.weight)",
            "\(silver.location)/\(silver.tokenizer)",
            "\(silver.location)/\(standard.weight)",
            "\(silver.location)/.dal-meta/\(standard.weight).part",
        ])
        let removed = try CacheRemoval.apply(plan)
        XCTAssertEqual(removed.reduce(0) { $0 + $1.sizeBytes }, plan.totalBytes)

        let repo = String(silver.location.split(separator: "/").prefix(2).joined(separator: "/"))
        XCTAssertFalse(exists(repo), "the model's folder should be gone once nothing in it is left")
        XCTAssertTrue(exists("desert-ant-labs/emo/v0.8.0/emo.antk"))
        XCTAssertTrue(exists("desert-ant-labs/emo/v0.8.0/.dal-meta/manifest"))
    }

    func testStandardOnlyKeepsTheSilverEditionAndTheSharedTokenizer() throws {
        let (entry, silver, standard) = try sharedModel()
        try install(silver.location, requested: [silver.weight, silver.tokenizer, standard.weight],
                    files: [silver.weight, silver.tokenizer, standard.weight])

        let target = try CacheRemoval.resolveTarget(entry.id, standard: true)
        XCTAssertEqual(try CacheRemoval.resolveTarget("\(entry.id):standard"), target)
        XCTAssertEqual(try CacheRemoval.resolveTarget(entry.id, edition: .standard), target)
        let plan = CacheRemoval.plan(for: target, root: root)
        XCTAssertEqual(plan.editions, ["standard"])
        XCTAssertEqual(plan.shownFiles.map(\.path), ["\(standard.location)/\(standard.weight)"])
        _ = try CacheRemoval.apply(plan)

        XCTAssertFalse(exists("\(standard.location)/\(standard.weight)"))
        XCTAssertTrue(exists("\(silver.location)/\(silver.weight)"))
        XCTAssertTrue(exists("\(silver.location)/\(silver.tokenizer)"))
        let manifest = try XCTUnwrap(ManifestFile.read((root as NSString).appendingPathComponent("\(silver.location)/.dal-meta/manifest")))
        XCTAssertEqual(manifest.requested, [silver.weight, silver.tokenizer])
        XCTAssertEqual(manifest.entries.map(\.path), [silver.weight, silver.tokenizer])
        let stamps = try String(contentsOfFile: (root as NSString).appendingPathComponent("\(silver.location)/.dal-meta/stamps"), encoding: .utf8)
        XCTAssertFalse(stamps.contains(standard.weight))

        // Silver alone then takes the tokenizer and the rest of the location with it.
        _ = try CacheRemoval.apply(CacheRemoval.plan(for: try CacheRemoval.resolveTarget(entry.id, silver: true), root: root))
        XCTAssertFalse(exists(silver.location))
    }

    func testSpecialistRemovesWhatTheStoreRecordedAndKeepsOtherModels() throws {
        try install("desert-ant-labs/clips/v0.2.1", requested: ["clips.mlmodelc/", "config.json"],
                    files: ["clips.mlmodelc/weights/weight.bin", "clips.mlmodelc/model.mil", "config.json"])
        try write("desert-ant-labs/clips/v0.2.1/.antcompiled/clips/model.bin")
        try write("desert-ant-labs/clips/v0.1.0/.dal-meta/clips.mlmodelc/weights/weight.bin.part", "half")
        try write("desert-ant-labs/clips/v0.2.1/notes.txt", "a file the store never wrote")
        try FileManager.default.createDirectory(atPath: (root as NSString).appendingPathComponent("desert-ant-labs/clips/v0.2.1/.dal-meta/clips.mlmodelc"),
                                                withIntermediateDirectories: true)
        try install("desert-ant-labs/voz/v0.7.0", requested: ["voz.antk"], files: ["voz.antk"])

        let target = try CacheRemoval.resolveTarget("clips")
        XCTAssertEqual(target, .specialist(id: "clips", repo: "desert-ant-labs/clips"))
        let plan = CacheRemoval.plan(for: target, root: root)
        _ = try CacheRemoval.apply(plan)

        XCTAssertFalse(exists("desert-ant-labs/clips/v0.2.1/clips.mlmodelc"))
        XCTAssertFalse(exists("desert-ant-labs/clips/v0.2.1/config.json"))
        XCTAssertFalse(exists("desert-ant-labs/clips/v0.2.1/.antcompiled"))
        XCTAssertFalse(exists("desert-ant-labs/clips/v0.2.1/.dal-meta"))
        XCTAssertFalse(exists("desert-ant-labs/clips/v0.1.0"))
        XCTAssertTrue(exists("desert-ant-labs/clips/v0.2.1/notes.txt"))
        XCTAssertTrue(exists("desert-ant-labs/voz/v0.7.0/voz.antk"))
    }

    func testAModelThatIsNotDownloadedPlansNothing() throws {
        try install("desert-ant-labs/voz/v0.7.0", requested: ["voz.antk"], files: ["voz.antk"])
        XCTAssertTrue(CacheRemoval.plan(for: try CacheRemoval.resolveTarget("emo"), root: root).isEmpty)
        XCTAssertTrue(CacheRemoval.plan(for: try CacheRemoval.resolveTarget("gemma-4-e2b"), root: root).isEmpty)
        let missing = base.appendingPathComponent("nowhere").path
        XCTAssertTrue(CacheRemoval.plan(for: try CacheRemoval.resolveTarget("emo"), root: missing).isEmpty)
    }

    func testAnUnknownNameSuggestsTheClosestModel() {
        XCTAssertThrowsError(try CacheRemoval.resolveTarget("gemmma-4-e2b")) { error in
            let message = "\(error)"
            XCTAssertTrue(message.contains("No model named gemmma-4-e2b"), message)
            XCTAssertTrue(message.contains("Did you mean: gemma-4-e2b"), message)
        }
        XCTAssertThrowsError(try CacheRemoval.resolveTarget("emoo")) { error in
            XCTAssertTrue("\(error)".contains("Did you mean: emo"), "\(error)")
        }
        XCTAssertThrowsError(try CacheRemoval.resolveTarget("zzzzzzzz")) { error in
            XCTAssertFalse("\(error)".contains("Did you mean"), "\(error)")
        }
        XCTAssertThrowsError(try CacheRemoval.resolveTarget("emo", standard: true))
        XCTAssertThrowsError(try CacheRemoval.resolveTarget("gemma-4-e2b", silver: true, standard: true))
    }

    func testRefusesWithoutATerminalOrForce() throws {
        try XCTSkipIf(TerminalPrompt.isInteractive, "the test needs stdin and stdout off a terminal")
        try install("desert-ant-labs/emo/v0.8.0", requested: ["emo.antk"], files: ["emo.antk"])
        #if os(Windows)
        _ = _putenv_s("DAL_CACHE_DIR", base.path)
        defer { _ = _putenv_s("DAL_CACHE_DIR", "") }
        #else
        setenv("DAL_CACHE_DIR", base.path, 1)
        defer { unsetenv("DAL_CACHE_DIR") }
        #endif
        XCTAssertEqual(CacheLocation.root, root)

        let plain = try Remove.parse(["emo"])
        XCTAssertThrowsError(try plain.run())
        let json = try Remove.parse(["emo", "--json"])
        XCTAssertThrowsError(try json.run())
        XCTAssertTrue(exists("desert-ant-labs/emo/v0.8.0/emo.antk"))

        let forced = try Remove.parse(["emo", "-y"])
        XCTAssertNoThrow(try forced.run())
        XCTAssertFalse(exists("desert-ant-labs"))
        XCTAssertFalse(exists(".locks"))
    }

    func testNothingOutsideTheCacheIsDeleted() throws {
        let outside = base.appendingPathComponent("outside").path
        try write("keep.txt", under: outside)
        try write("revision/emo.antk", under: outside)
        try write("folder/weight.bin", under: outside)

        // A manifest that names a path out of the location, a revision that is a link, a linked folder, and a
        // linked file.
        try install("desert-ant-labs/emo/v0.8.0", requested: ["../../../../outside/keep.txt", "emo.antk", "linked/", "link.antk"],
                    files: ["emo.antk"])
        let manifestPath = (root as NSString).appendingPathComponent("desert-ant-labs/emo/v0.8.0/.dal-meta/manifest")
        var manifest = try String(contentsOfFile: manifestPath, encoding: .utf8)
        manifest += "\nF\t../../../../outside/keep.txt\t5\t\(String(repeating: "a", count: 64))"
        manifest += "\nF\tlinked/weight.bin\t5\t\(String(repeating: "a", count: 64))"
        manifest += "\nF\tlink.antk\t5\t\(String(repeating: "a", count: 64))"
        try manifest.write(toFile: manifestPath, atomically: true, encoding: .utf8)
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: (root as NSString).appendingPathComponent("desert-ant-labs/emo/v0.8.0/linked"),
                                  withDestinationPath: (outside as NSString).appendingPathComponent("folder"))
        try fm.createSymbolicLink(atPath: (root as NSString).appendingPathComponent("desert-ant-labs/emo/v0.8.0/link.antk"),
                                  withDestinationPath: (outside as NSString).appendingPathComponent("keep.txt"))
        try fm.createSymbolicLink(atPath: (root as NSString).appendingPathComponent("desert-ant-labs/emo/v0.9.0"),
                                  withDestinationPath: (outside as NSString).appendingPathComponent("revision"))

        let plan = CacheRemoval.plan(for: try CacheRemoval.resolveTarget("emo"), root: root)
        XCTAssertFalse(plan.listed.contains { $0.path.contains("..") || $0.path.contains("v0.9.0") || $0.path.contains("linked") })
        _ = try CacheRemoval.apply(plan)

        XCTAssertTrue(fm.fileExists(atPath: (outside as NSString).appendingPathComponent("keep.txt")))
        XCTAssertTrue(fm.fileExists(atPath: (outside as NSString).appendingPathComponent("revision/emo.antk")))
        XCTAssertTrue(fm.fileExists(atPath: (outside as NSString).appendingPathComponent("folder/weight.bin")))
        XCTAssertFalse(exists("desert-ant-labs/emo/v0.8.0/emo.antk"))
        XCTAssertFalse(exists("desert-ant-labs/emo/v0.8.0/link.antk"), "a linked file goes as a link")

        XCTAssertFalse(CacheRemoval.isSafeRelative("../x"))
        XCTAssertFalse(CacheRemoval.isSafeRelative("/etc/passwd"))
        XCTAssertFalse(CacheRemoval.isSafeRelative("a//b"))
        XCTAssertFalse(CacheRemoval.isSafeRelative("a\\..\\b"))
        XCTAssertFalse(CacheRemoval.isSafeRelative("C:x"))
        XCTAssertTrue(CacheRemoval.isSafeRelative("ant/model.antk"))
    }
}
