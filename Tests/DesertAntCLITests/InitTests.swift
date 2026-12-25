import XCTest
import LLM
@testable import DesertAntCLI

final class InitTests: XCTestCase {
    private func makeCaps(ramGB: UInt64, hasMetal: Bool = true) -> LLMDeviceCapabilities {
        LLMDeviceCapabilities(
            totalMemoryBytes: ramGB * 1_073_741_824,
            freeDiskBytes: 200 * 1_073_741_824,
            hasMetal: hasMetal,
            hasCUDA: false,
            hasVulkan: false,
            gpuDeviceName: hasMetal ? "Apple Test GPU" : nil
        )
    }

    func testRankLLMsListsAllFittingModelsOn64GB() {
        let ranked = ModelPicker.rankLLMs(
            capabilities: makeCaps(ramGB: 64),
            cachedIDs: []
        )
        XCTAssertEqual(ranked.count, LLMCatalog.all.count)
        XCTAssertTrue(ranked.allSatisfy { $0.fit == .fits })
    }

    func testRankLLMsOrdersFittingBeforeTooLargeOn8GB() {
        let ranked = ModelPicker.rankLLMs(
            capabilities: makeCaps(ramGB: 8),
            cachedIDs: []
        )
        let first = try? XCTUnwrap(ranked.first)
        XCTAssertNotNil(first)
        XCTAssertNotEqual(first?.fit, .tooLarge)
        XCTAssertLessThanOrEqual(first?.estimatedMemoryBytes ?? .max, 6 * 1_073_741_824)
        XCTAssertEqual(ranked.last?.fit, .tooLarge)
    }

    /// 1.0.0 offered Qwen3.5 9B in `da init` with no file to download, so `serve` failed right after.
    func testRankLLMsOffersAModelOnlyWhenItCanDownloadOrIsCached() throws {
        let real = try XCTUnwrap(LLMCatalog.resolve("qwen3.5-9b"))
        let unpublished = CuratedLLM(
            id: real.id, displayName: real.displayName, aliases: [], summary: real.summary,
            chatFormat: real.chatFormat, defaultEstimatedMemoryBytes: real.defaultEstimatedMemoryBytes,
            descriptor: nil, silverFileNames: real.silverFileNames, standardFileNames: real.standardFileNames,
            subdirs: [], tokenizerNames: real.tokenizerNames
        )
        XCTAssertFalse(unpublished.canDownload)
        let e2b = try XCTUnwrap(LLMCatalog.resolve("gemma-4-e2b"))
        let offered = ModelPicker.rankLLMs(entries: [unpublished, e2b], capabilities: makeCaps(ramGB: 64), cachedIDs: [])
        XCTAssertEqual(offered.map(\.id), ["gemma-4-e2b"])
        let cached = ModelPicker.rankLLMs(entries: [unpublished, e2b], capabilities: makeCaps(ramGB: 64), cachedIDs: [real.id])
        XCTAssertEqual(cached.map(\.id), [real.id, "gemma-4-e2b"])
        XCTAssertTrue(cached[0].isCached)
        // Every model in the catalog can download on desert-ant-core 7.0.0, so `da init` offers all eight.
        let all = ModelPicker.rankLLMs(capabilities: makeCaps(ramGB: 64), cachedIDs: [])
        XCTAssertEqual(all.count, LLMCatalog.all.count)
        XCTAssertTrue(all.contains { $0.id == "qwen3.5-9b" && $0.downloadBytes == LLMDescriptor.qwen35_9BSilver.approximateBytes })
    }

    func testRankLLMsPrioritizesCachedModelsFirst() {
        let ranked = ModelPicker.rankLLMs(
            capabilities: makeCaps(ramGB: 64),
            cachedIDs: ["ministral-3-3b"]
        )
        XCTAssertEqual(ranked[0].id, "ministral-3-3b")
        XCTAssertTrue(ranked[0].isCached)
    }

    func testSDKQuickstartLLMUsesManifestVersion() throws {
        let entry = try XCTUnwrap(LLMCatalog.resolve("gemma-4-e4b"))
        let snippet = SDKQuickstart.snippet(forLLM: entry)
        XCTAssertEqual(snippet.sdk, .swift)
        XCTAssertEqual(snippet.sdkVersion, Manifest.shared.sdkVersion)
        XCTAssertTrue(snippet.install.contains("from: \"\(Manifest.shared.sdkVersion)\""))
        XCTAssertTrue(snippet.install.contains(".product(name: \"LLM\""))
        XCTAssertTrue(snippet.code.contains("import LLM"))
        XCTAssertTrue(snippet.docsCommand.contains("docs llm"))
    }

    func testSDKQuickstartSpecialistSupportsSwiftKotlinJS() throws {
        let emo = try XCTUnwrap(Manifest.shared.model("emo"))
        let sdks = SDKQuickstart.availableSDKs(forSpecialist: emo)
        XCTAssertEqual(sdks, [.swift, .kotlin, .js])

        let swift = try XCTUnwrap(SDKQuickstart.snippet(forSpecialist: emo, sdk: .swift))
        XCTAssertTrue(swift.install.contains("from: \"\(Manifest.shared.sdkVersion)\""))
        XCTAssertTrue(swift.code.contains("import Emo"))

        let kotlin = try XCTUnwrap(SDKQuickstart.snippet(forSpecialist: emo, sdk: .kotlin))
        XCTAssertTrue(kotlin.install.contains("ai.desertant:bom:\(Manifest.shared.sdkVersion)"))
        XCTAssertTrue(kotlin.code.contains("import ai.desertant.emo.Emo"))

        let js = try XCTUnwrap(SDKQuickstart.snippet(forSpecialist: emo, sdk: .js))
        XCTAssertTrue(js.install.contains("npm i @desert-ant-labs/emo"))
        XCTAssertTrue(js.code.contains("from \"@desert-ant-labs/emo\""))
    }

    func testTerminalPromptFormatsSelectionAndBadges() {
        let choices = [
            PromptChoice(value: "a", title: "qwen4-35b-a3b", subtitle: "ready", badge: "recommended", badgeStyle: .accent),
            PromptChoice(value: "b", title: "gemma-4-e4b", subtitle: "5.1GB", badge: "fits", badgeStyle: .dim),
        ]
        let lines = TerminalPrompt.formatMenuLines(
            title: "Pick a model",
            hint: "Ranked for Apple M4",
            choices: choices,
            selected: 1,
            palette: Palette(enabled: false)
        )
        XCTAssertTrue(lines.contains { $0.contains("Pick a model") })
        XCTAssertTrue(lines.contains { $0.contains("Ranked for Apple M4") })
        XCTAssertTrue(lines.contains { $0.contains("› 2. gemma-4-e4b") })
        XCTAssertTrue(lines.contains { $0.contains("1-2 jump") })
    }

    func testInitReportContainsHardwareAndFittingOptions() {
        let report = InitCommand.buildReport(
            capabilities: makeCaps(ramGB: 32),
            apiKeyConfigured: false,
            detectedAgents: ["claude"]
        )
        XCTAssertEqual(report.sdkVersion, Manifest.shared.sdkVersion)
        XCTAssertEqual(report.cliVersion, Version.cli)
        XCTAssertGreaterThan(report.fittingLLMs.count, 1)
        XCTAssertEqual(report.rankedLLMs.count, LLMCatalog.all.count)
        XCTAssertTrue(report.nextSteps.contains { $0.contains("chat ") })
        XCTAssertTrue(report.nextSteps.contains { $0.contains("skills") })
    }

    func testSkillsAndSetupWithSectionMatch() {
        let a = Skills.withSection("# Rules\n", body: "hello")
        let b = Setup.withSection("# Rules\n", body: "hello")
        XCTAssertEqual(a, b)
        XCTAssertTrue(a.contains("<!-- desertant start -->"))
    }

    func testSubcommandsParseCleanly() throws {
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["init", "--json"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["skills", "claude", "--global"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["setup", "codex"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["reset", "--keep-models", "--force"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["chat"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["bench"]))
        XCTAssertNoThrow(try DesertAnt.parseAsRoot(["run"]))
    }

    func testResetRespectsKeepModelsAndPreservesUserAgentsMD() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-reset-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let apiKey = tmp.appendingPathComponent("api-key")
        let updateCache = tmp.appendingPathComponent("latest-release.json")
        let modelCache = tmp.appendingPathComponent("models")
        let claudeSkill = tmp.appendingPathComponent("SKILL.md")
        let codexAgents = tmp.appendingPathComponent("AGENTS.md")

        try FileManager.default.createDirectory(at: modelCache, withIntermediateDirectories: true)
        try "dal_testkey123\n".write(to: apiKey, atomically: true, encoding: .utf8)
        try "{}".write(to: updateCache, atomically: true, encoding: .utf8)
        try "weights".write(to: modelCache.appendingPathComponent("m.antk"), atomically: true, encoding: .utf8)
        try "skill body".write(to: claudeSkill, atomically: true, encoding: .utf8)
        let agentsText = Skills.withSection("# My Project\n\nKeep this.\n", body: "desertant rules")
        try agentsText.write(to: codexAgents, atomically: true, encoding: .utf8)

        let keepTargets = Reset.collectTargets(
            keepModels: true,
            includeGlobalSkills: false,
            apiKeyFile: apiKey,
            updateCacheFile: updateCache,
            onboardingFile: tmp.appendingPathComponent("onboarded"),
            workspaceConfigFile: tmp.appendingPathComponent("workspace.json"),
            cacheConfigFile: tmp.appendingPathComponent("cache.json"),
            modelCacheRoot: modelCache.path,
            skillPaths: [
                ("Claude Code skill", claudeSkill.path, false),
                ("Codex skill", codexAgents.path, true),
            ]
        )
        XCTAssertFalse(keepTargets.contains { $0.kind == .modelCache })
        XCTAssertEqual(keepTargets.count, 4)

        try Reset.apply(keepTargets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: apiKey.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: updateCache.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: claudeSkill.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: modelCache.path))
        let remainingAgents = try String(contentsOf: codexAgents, encoding: .utf8)
        XCTAssertTrue(remainingAgents.contains("Keep this."))
        XCTAssertFalse(remainingAgents.contains("desertant start"))

        // Second pass without --keep-models removes the model cache cleanly.
        let fullTargets = Reset.collectTargets(
            keepModels: false,
            includeGlobalSkills: false,
            apiKeyFile: apiKey,
            updateCacheFile: updateCache,
            onboardingFile: tmp.appendingPathComponent("onboarded"),
            workspaceConfigFile: tmp.appendingPathComponent("workspace.json"),
            cacheConfigFile: tmp.appendingPathComponent("cache.json"),
            modelCacheRoot: modelCache.path,
            skillPaths: [
                ("Claude Code skill", claudeSkill.path, false),
                ("Codex skill", codexAgents.path, true),
            ]
        )
        XCTAssertEqual(fullTargets.map(\.kind), [.modelCache])
        try Reset.apply(fullTargets)
        XCTAssertFalse(FileManager.default.fileExists(atPath: modelCache.path))
    }
}
