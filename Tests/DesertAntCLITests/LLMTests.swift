import LLM
import ModelStore
import XCTest
@testable import DesertAntCLI

final class LLMTests: XCTestCase {
    func testCuratedCatalogHasExactNineOpenWeightModelsAndNoLlama() {
        let expectedIDs = [
            "qwen4-35b-a3b",
            "muse-glimmer-1.5",
            "diffusion-gemma-26b",
            "inkling-2-mini",
            "qwen3.5-9b",
            "gemma-4-e4b",
            "qwen3.5-4b",
            "ministral-3-3b",
            "gemma-4-e2b",
        ]
        XCTAssertEqual(LLMCatalog.all.map(\.id), expectedIDs)
        XCTAssertEqual(Set(LLMCatalog.all.map(\.id)).count, 9)

        for entry in LLMCatalog.all {
            let haystack = ([entry.id, entry.displayName, entry.summary] + entry.aliases + entry.silverFileNames + entry.standardFileNames)
                .joined(separator: " ")
                .lowercased()
            XCTAssertFalse(haystack.contains("llama"), "Catalog must not reference Llama: \(entry.id)")
            XCTAssertFalse(entry.summary.contains("—"), "No em dashes in summary")
            XCTAssertFalse(entry.summary.contains("–"), "No en dashes in summary")
            XCTAssertFalse(entry.summary.contains("!"), "No exclamation marks in summary")
        }
    }

    func testAliasResolutionAndEditionSuffixParsing() {
        XCTAssertEqual(LLMCatalog.resolve("qwen4")?.id, "qwen4-35b-a3b")
        XCTAssertEqual(LLMCatalog.resolve("qwen4:standard")?.id, "qwen4-35b-a3b")
        XCTAssertEqual(LLMCatalog.resolve("qwen4:silver")?.id, "qwen4-35b-a3b")
        XCTAssertEqual(LLMCatalog.resolve("QWEN3.5-4B")?.id, "qwen3.5-4b")
        XCTAssertEqual(LLMCatalog.resolve("qwen35_4b")?.id, "qwen3.5-4b")
        XCTAssertEqual(LLMCatalog.resolve("qwen3.5-9b")?.id, "qwen3.5-9b")
        XCTAssertEqual(LLMCatalog.resolve("gemma4-e2b")?.id, "gemma-4-e2b")
        XCTAssertEqual(LLMCatalog.resolve("gemma4-e4b")?.id, "gemma-4-e4b")
        XCTAssertEqual(LLMCatalog.resolve("ministral")?.id, "ministral-3-3b")
        XCTAssertNil(LLMCatalog.resolve("gpt-oss"))
        XCTAssertEqual(LLMCatalog.resolve("inkling")?.id, "inkling-2-mini")
        XCTAssertEqual(LLMCatalog.resolve("diffusion-gemma")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.resolve("diffusiongemma")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.resolve("dg26b")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.resolve("diffusion-gemma-26b:silver")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.resolve("diffusion-gemma-26b:standard")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.inferEntry(fromPath: "/tmp/diffusiongemma-26b-a4b-nl4.antk")?.id, "diffusion-gemma-26b")
        XCTAssertEqual(LLMCatalog.inferEntry(fromPath: "/tmp/diffusion-gemma-26b-silver.antk")?.id, "diffusion-gemma-26b")
        XCTAssertNil(LLMCatalog.resolve("llama32-3b"))
        XCTAssertNil(LLMCatalog.resolve("nonexistent-model"))

        let specStd = LLMCatalog.parseModelSpec("qwen4:standard")
        XCTAssertEqual(specStd.query, "qwen4")
        XCTAssertEqual(specStd.edition, .standard)

        let specSilver = LLMCatalog.parseModelSpec("gemma4-e2b:silver")
        XCTAssertEqual(specSilver.query, "gemma4-e2b")
        XCTAssertEqual(specSilver.edition, .silver)

        let specPlain = LLMCatalog.parseModelSpec("qwen3.5-4b")
        XCTAssertEqual(specPlain.query, "qwen3.5-4b")
        XCTAssertNil(specPlain.edition)
    }

    func testEditionDetectionUsesShippingNamesOnly() {
        XCTAssertEqual(
            LLMEdition.detect(fromPath: "/tmp/llm-models/ministral-3-3b-silver/ministral-3-3b-silver.antk"),
            .desertAntSilver
        )
        XCTAssertEqual(
            LLMEdition.detect(fromPath: "/tmp/llm-models/qwen35-4b/qwen35-4b-nl4.antk"),
            .desertAnt
        )
        XCTAssertEqual(LLMEdition.desertAnt.rawValue, "Desert Ant")
        XCTAssertEqual(LLMEdition.desertAntSilver.rawValue, "Desert Ant Silver")
    }

    func testBrandV2PaletteTokensAndHelpers() {
        let plain = Palette(enabled: false)
        XCTAssertEqual(plain.silverBadge(), "Silver")
        XCTAssertEqual(plain.rule(5), "─────")
        XCTAssertEqual(plain.bar(0.5, width: 10), "█████░░░░░")
        XCTAssertEqual(plain.ok("fits"), "fits")
        XCTAssertEqual(plain.warn("tight"), "tight")
        XCTAssertEqual(plain.err("too large"), "too large")

        // Colors come from the terminal's 16-color set, so they follow its theme.
        let color = Palette(enabled: true)
        XCTAssertEqual(color.silverBadge(), "\u{1B}[30;46m Silver \u{1B}[0m")
        XCTAssertEqual(color.heading("x"), "\u{1B}[1mx\u{1B}[0m")
        XCTAssertEqual(color.ink("x"), "x")
        XCTAssertEqual(color.dim("x"), "\u{1B}[2mx\u{1B}[0m")
        XCTAssertEqual(color.faint("x"), "\u{1B}[2mx\u{1B}[0m")
        XCTAssertTrue(color.model("x").contains("\u{1B}[36m"))
        XCTAssertEqual(color.ok("x"), "\u{1B}[32mx\u{1B}[0m")
        XCTAssertEqual(color.warn("x"), "\u{1B}[33mx\u{1B}[0m")
        XCTAssertEqual(color.err("x"), "\u{1B}[31mx\u{1B}[0m")
        XCTAssertEqual(color.rule(2), "\u{1B}[2m──\u{1B}[0m")
        XCTAssertEqual(color.bar(0.5, width: 2), "\u{1B}[32m█\u{1B}[0m\u{1B}[2m░\u{1B}[0m")
        for line in [color.heading("x"), color.model("x"), color.silverBadge(), color.bar(0.5, width: 4)] {
            XCTAssertFalse(line.contains("38;2;"))
            XCTAssertFalse(line.contains("48;2;"))
            XCTAssertFalse(line.contains("38;5;"))
        }
    }

    func testThinkStreamFilterSuppressesEmptyAndHandlesSplitTags() {
        let plain = Palette(enabled: false)

        // Empty <think>\n\n</think> produces zero thinking chrome.
        var emptyFilter = ThinkStreamFilter(hideThink: false, palette: plain)
        let r1 = emptyFilter.push("<th") + emptyFilter.push("ink>\n\n</th") + emptyFilter.push("ink>\n\nHello.") + emptyFilter.finish()
        XCTAssertEqual(r1, "Hello.")

        // Non-empty thinking with hideThink == true emits answer only.
        var hiddenFilter = ThinkStreamFilter(hideThink: true, palette: plain)
        let r2 = hiddenFilter.push("<think>Step 1. Step 2.</think>\n\nFinal answer.") + hiddenFilter.finish()
        XCTAssertEqual(r2, "Final answer.")

        // Non-empty thinking with hideThink == false renders clean thinking section before answer.
        var shownFilter = ThinkStreamFilter(hideThink: false, palette: plain, ruleWidth: 10)
        let r3 = shownFilter.push("<think>\nStep 1.\n</think>\n\nAnswer.") + shownFilter.finish()
        XCTAssertTrue(r3.contains("thinking\nStep 1."))
        XCTAssertTrue(r3.contains("Answer."))
        XCTAssertFalse(r3.contains("<think>"))
        XCTAssertFalse(r3.contains("</think>"))
    }

    func testMemoryFitClassification() {
        let gib: UInt64 = 1_073_741_824
        XCTAssertEqual(LLMRamFit.classify(estimatedBytes: 4 * gib, totalMemoryBytes: 32 * gib), .fits)
        XCTAssertEqual(LLMRamFit.classify(estimatedBytes: 24 * gib, totalMemoryBytes: 32 * gib), .tight)
        XCTAssertEqual(LLMRamFit.classify(estimatedBytes: 30 * gib, totalMemoryBytes: 32 * gib), .tooLarge)
        XCTAssertEqual(LLMRamFit.classify(estimatedBytes: 18 * gib, totalMemoryBytes: 16 * gib), .tooLarge)
    }

    /// A 32GB Mac with the M4's measured Metal working set, as core's LLMMetalBudgetTests mock it.
    private static let mac32GB = LLMDeviceCapabilities(
        totalMemoryBytes: 32 * 1_073_741_824,
        freeDiskBytes: 200 * 1_073_741_824,
        hasMetal: true,
        gpuMemoryBytes: 26_800_603_136,
        gpuDeviceName: "Apple Test GPU",
        isConstrainedMobileOS: false
    )

    /// 1.0.2 called Qwen4 Silver (20.6GB) tight on a 32GB Mac from a share of RAM, though core loads it there.
    func testQwen4SilverFitsA32GBMacByCoresCheck() throws {
        let entry = try XCTUnwrap(LLMCatalog.resolve("qwen4-35b-a3b"))
        let fit = LLMCatalog.fit(for: entry, edition: .silver, capabilities: Self.mac32GB)
        XCTAssertEqual(fit, LLMFit(label: .fits, reason: nil))
        XCTAssertEqual(LLMDescriptor.qwen4_35B_A3BSilver.checkCompatibility(on: Self.mac32GB, alreadyDownloaded: true),
                       .supported(backend: .metal))

        // `da info`, `da init` and `da doctor` read the same label.
        let card = Info.buildLLMCard(for: entry, edition: .silver, capabilities: Self.mac32GB, freeDiskBytes: nil).card
        XCTAssertEqual(card.ramFit, "fits")
        XCTAssertNil(card.compatibilityReason)
        let ranked = ModelPicker.rankLLMs(capabilities: Self.mac32GB, cachedIDs: [])
        XCTAssertEqual(ranked.first { $0.id == "qwen4-35b-a3b" }?.fit, .fits)
        let report = Doctor.buildReport(capabilities: Self.mac32GB, downloadedLLMs: [], latest: nil)
        XCTAssertEqual(report.llmReadiness.tight, 0)
    }

    /// Qwen4 Standard (27.4GB) is past the 32GB Mac's working set: `.auto` would run it on the CPU, so it is too large,
    /// with the reason core gives when the GPU is asked for.
    func testAModelPastTheMetalWorkingSetIsTooLargeWithCoresReason() throws {
        let entry = try XCTUnwrap(LLMCatalog.resolve("qwen4-35b-a3b"))
        let fit = LLMCatalog.fit(for: entry, edition: .standard, capabilities: Self.mac32GB)
        guard case .unsupported(let coreReason) = LLMDescriptor.qwen4_35B_A3BStandard.checkCompatibility(
            on: Self.mac32GB, preferredBackend: .metal, alreadyDownloaded: true) else {
            return XCTFail("core fits Qwen4 Standard in a 26.8GB working set")
        }
        XCTAssertEqual(fit, LLMFit(label: .tooLarge, reason: coreReason))
        XCTAssertTrue(coreReason.contains("Metal working set"), coreReason)

        let card = Info.buildLLMCard(for: entry, edition: .standard, capabilities: Self.mac32GB, freeDiskBytes: nil).card
        XCTAssertEqual(card.ramFit, "too large")
        XCTAssertEqual(card.compatibilityReason, coreReason)
        XCTAssertFalse(card.runnableHere)
    }

    /// On a discrete GPU, core loads a model at a smaller context when the caches at the default don't fit: tight.
    func testAModelThatFitsADiscreteGPUOnlyAtASmallerContextIsTight() throws {
        let entry = try XCTUnwrap(LLMCatalog.resolve("qwen3.5-9b"))
        let descriptor = try XCTUnwrap(entry.descriptor(for: .silver))
        let gpu = LLMDeviceCapabilities(
            totalMemoryBytes: 64 * 1_073_741_824, hasCUDA: true,
            gpuMemoryBytes: descriptor.estimatedMemoryBytes(on: .cuda, context: 4096), isConstrainedMobileOS: false)
        let fit = LLMCatalog.fit(for: entry, edition: .silver, capabilities: gpu)
        XCTAssertEqual(fit.label, .tight)
        XCTAssertEqual(descriptor.loadContext(on: gpu, backend: .cuda), 4096)
        XCTAssertTrue(fit.reason?.contains("context of 4096 tokens") == true, fit.reason ?? "no reason")
    }

    /// A 32GB Linux machine with a Radeon 780M, whose GPU shares the system memory, as core reads it.
    private static let radeon780M = LLMDeviceCapabilities(
        totalMemoryBytes: 31_127_068 * 1024,
        freeDiskBytes: 200 * 1_073_741_824,
        hasVulkan: true,
        vulkanSharesSystemMemory: true,
        gpuMemoryBytes: 17_010_798_592,
        gpuDeviceName: "AMD Radeon 780M Graphics (RADV PHOENIX)",
        isConstrainedMobileOS: false
    )

    /// On a 32GB machine with a Radeon 780M (17GB shared Vulkan pool), Qwen4 Silver (24.24GB in 7.0.3)
    /// and Inkling Standard both fit on the Vulkan GPU with part of their experts in host memory, and say so.
    func testAModelPartlyInHostMemoryOnASharedGPUFits() throws {
        let qwen4 = try XCTUnwrap(LLMCatalog.resolve("qwen4-35b-a3b"))
        let silver = LLMCatalog.fit(for: qwen4, edition: .silver, capabilities: Self.radeon780M)
        XCTAssertEqual(silver.label, .fits)
        XCTAssertTrue(silver.reason?.hasPrefix("Runs on the Vulkan GPU, with about ") == true, silver.reason ?? "no reason")
        XCTAssertTrue(silver.reason?.hasSuffix(" of its experts in host memory on the CPU") == true)

        let inkling = try XCTUnwrap(LLMCatalog.resolve("inkling-2-mini"))
        let standard = LLMCatalog.fit(for: inkling, edition: .standard, capabilities: Self.radeon780M)
        XCTAssertEqual(standard.label, .fits)
        XCTAssertTrue(standard.reason?.hasPrefix("Runs on the Vulkan GPU, with about ") == true, standard.reason ?? "no reason")
        XCTAssertTrue(standard.reason?.hasSuffix(" of its experts in host memory on the CPU") == true)

        #if os(Linux)
        // The GPU has no video memory of its own to show.
        let specs = LLMSystemSpecs.current(capabilities: Self.radeon780M, software: "test")
        XCTAssertNil(specs.gpuMemoryBytes)
        XCTAssertEqual(specs.memorySummary, "29.7GB RAM")
        #endif
    }

    func testByteFormattingPutsUnitAgainstNumber() {
        XCTAssertEqual(LLMMemory.formatBytes(32 * 1_073_741_824), "32GB")
        XCTAssertEqual(LLMMemory.formatBytes(UInt64(3.4 * 1_073_741_824)), "3.4GB")
        XCTAssertEqual(LLMMemory.formatBytes(412 * 1_048_576), "412MB")
        XCTAssertFalse(LLMMemory.formatBytes(412 * 1_048_576).contains(" "))
    }

    func testPromptCombination() {
        XCTAssertEqual(
            LLMRun.combinePrompt(arguments: ["Explain", "mmap"], explicitInput: nil, stdinText: nil),
            "Explain mmap"
        )
        XCTAssertEqual(
            LLMRun.combinePrompt(arguments: ["List action items"], explicitInput: nil, stdinText: "Alice will ship."),
            "List action items\n\nAlice will ship."
        )
        XCTAssertEqual(
            LLMRun.combinePrompt(arguments: [], explicitInput: nil, stdinText: "Summarize this text."),
            "Summarize this text."
        )
        XCTAssertNil(
            LLMRun.combinePrompt(arguments: [], explicitInput: nil, stdinText: nil)
        )
    }

    func testCommandParsingForRunServeBenchAndModels() throws {
        let runCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "run", "qwen3.5-4b", "Explain mmap in 2 sentences",
                "--system", "Be concise.",
                "--max-tokens", "64",
                "--temp", "0.2",
                "--seed", "42",
                "--edition", "standard",
                "--hide-think",
                "--no-think",
                "--no-spec",
                "--no-stats",
                "--json",
            ]) as? Run
        )
        XCTAssertEqual(runCmd.model, "qwen3.5-4b")
        XCTAssertEqual(runCmd.prompt, ["Explain mmap in 2 sentences"])
        XCTAssertEqual(runCmd.system, "Be concise.")
        XCTAssertEqual(runCmd.maxTokens, 64)
        XCTAssertEqual(try XCTUnwrap(runCmd.temp), 0.2, accuracy: 0.001)
        XCTAssertEqual(runCmd.seed, 42)
        XCTAssertEqual(runCmd.edition, .standard)
        XCTAssertTrue(runCmd.hideThink)
        XCTAssertTrue(runCmd.noThink)
        XCTAssertTrue(runCmd.noSpec)
        XCTAssertTrue(runCmd.noStats)
        XCTAssertTrue(runCmd.global.json)

        let serveCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "serve", "gemma4-e2b", "--host", "127.0.0.1", "--port", "9090", "--standard", "--no-spec",
            ]) as? Serve
        )
        XCTAssertEqual(serveCmd.model, "gemma4-e2b")
        XCTAssertEqual(serveCmd.host, "127.0.0.1")
        XCTAssertEqual(serveCmd.port, 9090)
        XCTAssertTrue(serveCmd.standard)
        XCTAssertTrue(serveCmd.noSpec)

        let benchCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "bench", "ministral", "--runs", "3", "--edition", "silver", "--no-spec", "--json",
            ]) as? Bench
        )
        XCTAssertEqual(benchCmd.model, "ministral")
        XCTAssertEqual(benchCmd.runs, 3)
        XCTAssertEqual(benchCmd.edition, .silver)
        XCTAssertTrue(benchCmd.noSpec)
        XCTAssertTrue(benchCmd.global.json)

        let modelsCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["models", "--group", "llm", "--paths", "--json"]) as? Models
        )
        XCTAssertEqual(modelsCmd.group, .llm)
        XCTAssertTrue(modelsCmd.paths)
        XCTAssertTrue(modelsCmd.options.json)

        let pathCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot(["run", "--model-path", "/tmp/demo.antk", "Say OK."]) as? Run
        )
        let resolved = LLMRun.resolveModelAndPrompt(
            model: pathCmd.model,
            prompt: pathCmd.prompt,
            modelPath: pathCmd.modelPath
        )
        XCTAssertNil(resolved.modelQuery)
        XCTAssertEqual(resolved.promptParts, ["Say OK."])
    }

    /// `serve`, `chat` and `pull` resolve a model by id or alias, then download `downloadableDescriptor(for: nil)`.
    /// A nil there is the "not published for automatic download yet" error 1.0.0 gave Qwen3.5 9B.
    func testEveryCatalogModelDownloadsItsDefaultEditionByIdAndAlias() throws {
        XCTAssertEqual(LLMCatalog.all.count, 9)
        for entry in LLMCatalog.all {
            for name in [entry.id] + entry.aliases {
                let resolved = try XCTUnwrap(LLMCatalog.resolve(name), "\(name) resolves to nothing")
                XCTAssertEqual(resolved.id, entry.id, "\(name) resolves elsewhere")
                XCTAssertTrue(resolved.canDownload, "\(name) has nothing to download")
                let d = try XCTUnwrap(resolved.downloadableDescriptor(for: nil), name)
                XCTAssertEqual(d.repo?.hasPrefix("desert-ant-labs/"), true, name)
                XCTAssertFalse((d.revision ?? "").isEmpty, "\(name): no revision")
                let sha = try XCTUnwrap(d.pinnedSHA256, "\(name): no checksum to verify the download")
                XCTAssertEqual(sha.count, 64, name)
                let file = try XCTUnwrap(d.file, name)
                XCTAssertEqual(resolved.defaultEdition, .silver, name)
                XCTAssertTrue(resolved.silverFileNames.contains((file as NSString).lastPathComponent),
                              "\(name) would download \(file) and then not find it")
                XCTAssertEqual(resolved.descriptor(for: nil), d, name)
            }
        }
        let nine = try XCTUnwrap(LLMCatalog.resolve("qwen3.5-9b"))
        XCTAssertEqual(nine.downloadableDescriptor(for: nil), .qwen35_9BSilver)
        XCTAssertEqual(nine.downloadableDescriptor(for: .standard), .qwen35_9BStandard)
        XCTAssertEqual(nine.approximateDownloadBytes, LLMDescriptor.qwen35_9BSilver.approximateBytes)
    }

    /// desert-ant-core 7.0.1 points the plain presets at Silver, so Standard has to come from the `Standard` presets,
    /// or `--standard` would load Silver.
    func testEveryModelMapsEachEditionToItsOwnFile() throws {
        for entry in LLMCatalog.all {
            let silver = try XCTUnwrap(entry.descriptor(for: .silver), entry.id)
            let standard = try XCTUnwrap(entry.descriptor(for: .standard), entry.id)
            XCTAssertNotEqual(silver, standard, entry.id)
            XCTAssertTrue(LLMDescriptor.silver.contains(silver), "\(entry.id): \(silver.id) is not a Silver preset")
            XCTAssertTrue(LLMDescriptor.standard.contains(standard), "\(entry.id): \(standard.id) is not a Standard preset")
            XCTAssertTrue(entry.silverFileNames.contains((silver.file! as NSString).lastPathComponent),
                          "\(entry.id) would not find its downloaded Silver file")
            XCTAssertTrue(entry.standardFileNames.contains((standard.file! as NSString).lastPathComponent),
                          "\(entry.id) would not find its downloaded Standard file")
            XCTAssertEqual(LLMEdition.detect(fromPath: silver.file!), .desertAntSilver, entry.id)
            XCTAssertEqual(LLMEdition.detect(fromPath: standard.file!), .desertAnt, entry.id)
            XCTAssertNotNil(entry.downloadableDescriptor(for: .standard)?.pinnedSHA256, entry.id)
        }
        // The plain preset `da code` prints is the Silver one.
        let gemma = try XCTUnwrap(LLMCatalog.resolve("gemma-4-e2b"))
        XCTAssertEqual(gemma.descriptor(for: .silver), LLMDescriptor.gemma4E2B)
        XCTAssertEqual(gemma.descriptor(for: .standard), LLMDescriptor.gemma4E2BStandard)
    }

    /// A Gemma-family model outside the catalog, with file names no cache holds and no edition published unless
    /// `silver` is given, so these tests never download and never pick up a real cached file.
    private func testModel(silver: LLMDescriptor? = nil, hasSilver: Bool = true, hasStandard: Bool = true) -> CuratedLLM {
        func bare(_ id: String) -> LLMDescriptor {
            LLMDescriptor(id: id, family: .gemma4, upstreamModel: "google/gemma-4-E2B-it", upstreamLicense: "Apache-2.0")
        }
        return CuratedLLM(
            id: "edition-test", displayName: "Edition Test", aliases: [], summary: "A model for edition tests.",
            chatFormat: .gemma4, defaultEstimatedMemoryBytes: 1_000_000,
            descriptor: hasStandard ? bare("edition-test-nl4") : nil,
            silverDescriptor: silver ?? (hasSilver ? bare("edition-test-silver") : nil),
            silverFileNames: ["edition-test-silver.antk"], standardFileNames: ["edition-test-nl4.antk"],
            subdirs: [], tokenizerNames: []
        )
    }

    func testNamingNoEditionRunsSilverAndNeverACachedStandardFile() async throws {
        let entry = testModel()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let standardFile = dir.appendingPathComponent("edition-test-nl4.antk")
        try Data([0]).write(to: standardFile)

        // Only Standard is on disk and Silver can't download: the error names the Standard file and the flag.
        do {
            _ = try await LLMRuntime.ensureDownloaded(entry: entry, modelDir: dir.path, checkHardware: false, quiet: true)
            XCTFail("ran the Standard file with no edition named")
        } catch let error as RunError {
            XCTAssertTrue(error.description.contains("Desert Ant Silver weights for edition-test"), error.description)
            XCTAssertTrue(error.description.contains("pass --standard to run it"), error.description)
        }

        // `--standard` runs it.
        let (std, _) = try await LLMRuntime.ensureDownloaded(
            entry: entry, editionPreference: .standard, modelDir: dir.path, checkHardware: false, quiet: true
        )
        XCTAssertEqual(std.edition, .desertAnt)
        XCTAssertEqual(URL(fileURLWithPath: std.weightPath).lastPathComponent, standardFile.lastPathComponent)

        // With both on disk, no edition named runs Silver.
        let silverFile = dir.appendingPathComponent("edition-test-silver.antk")
        try Data([0]).write(to: silverFile)
        let (silver, cached) = try await LLMRuntime.ensureDownloaded(
            entry: entry, modelDir: dir.path, checkHardware: false, quiet: true
        )
        XCTAssertTrue(cached)
        XCTAssertEqual(silver.edition, .desertAntSilver)
        XCTAssertEqual(URL(fileURLWithPath: silver.weightPath).lastPathComponent, silverFile.lastPathComponent)
    }

    func testNamingAnEditionWithNoDownloadPointsToTheOther() async throws {
        let silverOnly = testModel(silver: .gemma4E2BSilver)
        do {
            _ = try await LLMRuntime.ensureDownloaded(
                entry: silverOnly, editionPreference: .standard, checkHardware: false, quiet: true
            )
            XCTFail("Standard has no download")
        } catch let error as RunError {
            XCTAssertTrue(error.description.contains("Standard weights for edition-test"), error.description)
            XCTAssertTrue(error.description.contains("pull edition-test` for Desert Ant Silver"), error.description)
        }
        // A model with no Silver descriptor has none: Standard never stands in for it.
        XCTAssertNil(testModel(hasSilver: false).descriptor(for: .silver))
        XCTAssertNil(testModel(hasStandard: false).descriptor(for: .standard))
    }

    func testOpenAIRequestParsingAndFormatting() throws {
        let payload = """
        {
          "model": "qwen3.5-4b",
          "stream": true,
          "max_tokens": 128,
          "temperature": 0.1,
          "messages": [
            {"role": "system", "content": "Reply briefly."},
            {"role": "user", "content": [{"type": "text", "text": "Hello"}, {"type": "text", "text": " world"}]}
          ]
        }
        """.data(using: .utf8)!

        let req = try OpenAIFormat.parseChatRequest(payload)
        XCTAssertEqual(req.model, "qwen3.5-4b")
        XCTAssertEqual(req.stream, true)
        XCTAssertEqual(req.requestedMaxTokens, 128)
        XCTAssertEqual(req.effectiveMaxTokens(contextWindow: 32768), 128)
        XCTAssertEqual(req.messages.count, 2)
        XCTAssertEqual(req.messages[1].content, "Hello world")

        let metrics = LLMGenerationMetrics(
            promptTokens: 16,
            generatedTokens: 32,
            prefillSeconds: 0.02,
            decodeSeconds: 0.25,
            ttftMs: 20.0,
            promptTokPerSec: 800.0,
            decodeTokPerSec: 128.0,
            dirtyMemoryBytes: 300 * 1_048_576,
            stopped: true,
            speculative: true,
            backend: "Metal"
        )

        let completionData = OpenAIFormat.encodeCompletion(
            id: "chatcmpl-test",
            created: 1_700_000_000,
            model: "qwen3.5-4b",
            content: "Hello.",
            metrics: metrics
        )
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: completionData) as? [String: Any]
        )
        XCTAssertEqual(decoded["object"] as? String, "chat.completion")
        let usage = try XCTUnwrap(decoded["usage"] as? [String: Any])
        XCTAssertEqual(usage["total_tokens"] as? Int, 48)
        let timings = try XCTUnwrap(decoded["timings"] as? [String: Any])
        XCTAssertEqual(timings["tok_per_sec"] as? Double, 128.0)
        XCTAssertEqual(timings["ttft_ms"] as? Double, 20.0)

        let sse = OpenAIFormat.encodeSSEChunk(
            id: "chatcmpl-test",
            created: 1_700_000_000,
            model: "qwen3.5-4b",
            content: "Hi"
        )
        XCTAssertTrue(sse.hasPrefix("data: {"))
        XCTAssertTrue(sse.hasSuffix("\n\n"))
        XCTAssertTrue(sse.contains("\"chat.completion.chunk\""))
        XCTAssertEqual(OpenAIFormat.sseDone, "data: [DONE]\n\n")
    }

    func testAnthropicMessagesParsingAndFormatting() throws {
        let payload = """
        {
          "model": "qwen3.5-4b",
          "max_tokens": 256,
          "stream": true,
          "system": [{"type": "text", "text": "Be terse."}],
          "messages": [
            {"role": "user", "content": [{"type": "text", "text": "Explain mmap."}]}
          ]
        }
        """.data(using: .utf8)!

        let req = try AnthropicFormat.parseMessagesRequest(payload)
        XCTAssertEqual(req.model, "qwen3.5-4b")
        XCTAssertEqual(req.requestedMaxTokens, 256)
        XCTAssertEqual(req.effectiveMaxTokens(contextWindow: 32768), 256)
        XCTAssertEqual(req.system, "Be terse.")
        XCTAssertEqual(req.messages.count, 1)
        XCTAssertEqual(req.messages[0].content, "Explain mmap.")

        let llmMsgs = AnthropicFormat.toLLMMessages(req)
        XCTAssertEqual(llmMsgs.count, 2)

        let metrics = LLMGenerationMetrics(
            promptTokens: 12,
            generatedTokens: 20,
            prefillSeconds: 0.03,
            decodeSeconds: 0.15,
            ttftMs: 30.0,
            promptTokPerSec: 400.0,
            decodeTokPerSec: 133.3,
            dirtyMemoryBytes: 280 * 1_048_576,
            stopped: true,
            speculative: true,
            backend: "Metal"
        )

        let msgData = AnthropicFormat.encodeMessage(
            id: "msg_test123",
            model: "qwen3.5-4b",
            content: "mmap maps files.",
            metrics: metrics
        )
        let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: msgData) as? [String: Any])
        XCTAssertEqual(decoded["type"] as? String, "message")
        XCTAssertEqual(decoded["stop_reason"] as? String, "end_turn")
        let usage = try XCTUnwrap(decoded["usage"] as? [String: Any])
        XCTAssertEqual(usage["input_tokens"] as? Int, 12)
        XCTAssertEqual(usage["output_tokens"] as? Int, 20)

        let startEvent = AnthropicFormat.encodeMessageStart(id: "msg_test123", model: "qwen3.5-4b")
        XCTAssertTrue(startEvent.hasPrefix("event: message_start\ndata: {"))
        let deltaEvent = AnthropicFormat.encodeTextDelta("Hi")
        XCTAssertTrue(deltaEvent.hasPrefix("event: content_block_delta\ndata: {"))
        XCTAssertTrue(deltaEvent.contains("\"text_delta\""))
        let stopEvent = AnthropicFormat.encodeMessageStop()
        XCTAssertTrue(stopEvent.hasPrefix("event: message_stop\ndata: {"))
    }

    func testBenchTableFormattingAlignsColumns() {
        let lines = Bench.formatTable(
            headers: ["Runtime", "pp512", "tg128"],
            rows: [
                ["Desert Ant Silver", "1200.0 tok/s", "140.5 tok/s"],
                ["ollama", "n/a", "n/a"],
            ]
        )
        XCTAssertEqual(lines.count, 4)
        XCTAssertTrue(lines[0].hasPrefix("Runtime"))
        XCTAssertTrue(lines[1].hasPrefix("---"))
        XCTAssertTrue(lines[2].contains("Desert Ant Silver"))
    }

    func testDiffusionGemmaCatalogFlagsStatsAndLiveCanvasRendering() throws {
        let entry = try XCTUnwrap(LLMCatalog.resolve("diffusion-gemma"))
        XCTAssertTrue(entry.isDiffusion)
        XCTAssertEqual(entry.chatFormat, .gemma4)
        XCTAssertEqual(entry.upstreamRepo, "google/diffusiongemma-26B-A4B-it")
        XCTAssertEqual(entry.upstreamRevision, "cd40195554d3cfcb56f34b9adfb66efc790ed5b6")

        let runCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "run", "diffusion-gemma", "Write quicksort in Python",
                "--canvas-length", "128",
                "--entropy-bound", "0.15",
                "--max-steps", "32",
                "--live-canvas",
                "--think",
            ]) as? Run
        )
        XCTAssertEqual(runCmd.model, "diffusion-gemma")
        XCTAssertEqual(runCmd.canvasLength, 128)
        XCTAssertEqual(runCmd.entropyBound ?? 0, 0.15, accuracy: 0.0001)
        XCTAssertEqual(runCmd.maxSteps, 32)
        XCTAssertTrue(runCmd.liveCanvas)
        XCTAssertTrue(runCmd.think)

        let chatCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "chat", "diffusion-gemma-26b:silver",
                "--canvas-length", "256",
                "--entropy-bound", "0.1",
                "--max-steps", "48",
                "--live-canvas",
                "--think",
            ]) as? Chat
        )
        XCTAssertEqual(chatCmd.model, "diffusion-gemma-26b:silver")
        XCTAssertEqual(chatCmd.canvasLength, 256)
        XCTAssertEqual(chatCmd.entropyBound ?? 0, 0.1, accuracy: 0.0001)
        XCTAssertEqual(chatCmd.maxSteps, 48)
        XCTAssertTrue(chatCmd.liveCanvas)
        XCTAssertTrue(chatCmd.think)

        let benchCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "bench", "diffusion-gemma-26b",
                "--canvas-length", "64",
                "--entropy-bound", "0.2",
                "--max-steps", "24",
                "--json",
            ]) as? Bench
        )
        XCTAssertEqual(benchCmd.model, "diffusion-gemma-26b")
        XCTAssertEqual(benchCmd.canvasLength, 64)
        XCTAssertEqual(benchCmd.entropyBound ?? 0, 0.2, accuracy: 0.0001)
        XCTAssertEqual(benchCmd.maxSteps, 24)

        // Diffusion telemetry line includes tok/fwd and steps; autoregressive omits them.
        let diffMetrics = LLMGenerationMetrics(
            promptTokens: 32,
            generatedTokens: 449,
            prefillSeconds: 0.079,
            decodeSeconds: 5.68,
            ttftMs: 79.0,
            promptTokPerSec: 405.0,
            decodeTokPerSec: 79.0,
            dirtyMemoryBytes: 15_200_000_000,
            stopped: true,
            speculative: false,
            backend: "Metal",
            tokensPerForward: 18.71,
            denoisingSteps: 24,
            canvasesCompleted: 2
        )
        let diffLine = LLMRuntime.formatTelemetryLine(diffMetrics, edition: .desertAnt)
        XCTAssertTrue(diffLine.contains("79.0 tok/s"))
        XCTAssertTrue(diffLine.contains("18.7 tok/fwd"))
        XCTAssertTrue(diffLine.contains("24 steps"))

        let arMetrics = LLMGenerationMetrics(
            promptTokens: 32,
            generatedTokens: 100,
            prefillSeconds: 0.05,
            decodeSeconds: 1.0,
            ttftMs: 50.0,
            promptTokPerSec: 640.0,
            decodeTokPerSec: 100.0,
            dirtyMemoryBytes: 3_000_000_000,
            stopped: true,
            speculative: true,
            backend: "Metal"
        )
        let arLine = LLMRuntime.formatTelemetryLine(arMetrics, edition: .desertAnt)
        XCTAssertFalse(arLine.contains("tok/fwd"))
        XCTAssertFalse(arLine.contains("steps"))

        // Gemma 4 / DiffusionGemma <|channel>thought...<channel|> filtering across split chunks.
        let plain = Palette(enabled: false)
        var shown = ThinkStreamFilter(hideThink: false, palette: plain, ruleWidth: 10)
        let sOut = shown.push("<|chan") + shown.push("nel>thought\nLet x = 0.05.\n<chan") + shown.push("nel|>\nThe ball costs $0.05.") + shown.finish()
        XCTAssertTrue(sOut.contains("thinking\nLet x = 0.05."))
        XCTAssertTrue(sOut.contains("The ball costs $0.05."))
        XCTAssertFalse(sOut.contains("<|channel>thought"))
        XCTAssertFalse(sOut.contains("<channel|>"))

        var hidden = ThinkStreamFilter(hideThink: true, palette: plain)
        let hOut = hidden.push("<|channel>thought\nHidden reasoning.<channel|>\nFinal answer.") + hidden.finish()
        XCTAssertEqual(hOut, "Final answer.")

        let renderer = DiffusionCanvasRenderer(palette: plain, maxWidth: 80)
        let ev = LLMDiffusionEvent(
            canvasIndex: 0,
            step: 3,
            maxSteps: 48,
            committedTokens: [1, 2, 3],
            committedText: "def ",
            draftTokens: [1, 2, 3, 4],
            draftText: "def sort(xs):",
            acceptedMask: [true, true, true, false],
            meanEntropy: 0.042,
            tokensAcceptedThisStep: 3,
            isFinalStep: false
        )
        let renderedLine = renderer.formatLine(for: ev)
        XCTAssertTrue(renderedLine.contains("canvas 1"))
        XCTAssertTrue(renderedLine.contains("step 3/48"))
        XCTAssertTrue(renderedLine.contains("3/4 tok"))
        XCTAssertTrue(renderedLine.contains("def sort(xs):"))
    }

    func testBackendAndHardwareFlagParsingAcrossCommands() throws {
        let runCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "run", "qwen3.5-4b", "Hi", "--backend", "cpu", "--no-hardware-check",
            ]) as? Run
        )
        XCTAssertEqual(runCmd.backend, .cpu)
        XCTAssertTrue(runCmd.noHardwareCheck)

        let chatCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "chat", "gemma4-e2b", "--backend", "gpu", "--no-hardware-check",
            ]) as? Chat
        )
        XCTAssertEqual(chatCmd.backend, .gpu)
        XCTAssertTrue(chatCmd.noHardwareCheck)

        let serveCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "serve", "qwen3.5-4b", "--backend", "metal", "--no-hardware-check",
            ]) as? Serve
        )
        XCTAssertEqual(serveCmd.backend, .metal)
        XCTAssertTrue(serveCmd.noHardwareCheck)

        let benchCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "bench", "gemma4-e2b", "--backend", "cuda", "--no-hardware-check",
                "--share", "--save", "/tmp/card.png", "--copy", "--open",
            ]) as? Bench
        )
        XCTAssertEqual(benchCmd.backend, .cuda)
        XCTAssertTrue(benchCmd.noHardwareCheck)
        XCTAssertTrue(benchCmd.share)
        XCTAssertEqual(benchCmd.save, "/tmp/card.png")
        XCTAssertTrue(benchCmd.copy)
        XCTAssertTrue(benchCmd.open)
    }

    func testLLMErrorFormattingProducesActionableMessages() {
        let hw = LLMRuntime.formatError(LLMError.incompatibleHardware("Model needs 16GB memory"))
        XCTAssertTrue(hw.description.contains("16GB"))
        XCTAssertTrue(hw.description.contains("--no-hardware-check"))
        XCTAssertFalse(hw.description.contains("incompatibleHardware("))

        let backend = LLMRuntime.formatError(LLMError.unsupportedBackend("CUDA backend is not available on this platform"))
        XCTAssertTrue(backend.description.contains("CUDA"))
        XCTAssertTrue(backend.description.contains("--backend auto"))
        XCTAssertFalse(backend.description.contains("unsupportedBackend("))

        let tok = LLMRuntime.formatError(LLMError.missingTokenizer("no sibling tokenizer.json"))
        XCTAssertTrue(tok.description.contains("tokenizer.json"))

        let nan = LLMRuntime.formatError(LLMError.nonFiniteLogits(step: 7))
        XCTAssertTrue(nan.description.contains("step 7"))
        XCTAssertTrue(nan.description.contains("--backend cpu"))

        let load = LLMRuntime.formatError(LLMError.loadFailed("corrupt header"), path: "/tmp/a.antk")
        XCTAssertTrue(load.description.contains("/tmp/a.antk"))
        XCTAssertTrue(load.description.contains("corrupt header"))
    }

    func testSystemSpecsFormattingAndLiveQuery() {
        let apple = LLMSystemSpecs(
            chip: "Apple M4",
            cpuCores: 12,
            gpu: "Apple M4",
            gpuCores: 12,
            totalMemoryBytes: 32 * 1_073_741_824,
            unifiedMemory: true,
            gpuMemoryBytes: nil,
            os: "macOS 15.4",
            arch: "arm64",
            software: "Desert Ant SDK 7.0.0"
        )
        XCTAssertEqual(apple.chipAndGPU, "Apple M4 · 12-core GPU")
        XCTAssertEqual(apple.memorySummary, "32GB unified")
        XCTAssertEqual(apple.systemDetail, "32GB unified · 12-core CPU")
        XCTAssertEqual(apple.osAndArch, "macOS 15.4 · arm64")
        XCTAssertEqual(apple.pillSummary(backend: "Metal"), "Apple M4 · 12-core GPU · 32GB unified · Metal")
        XCTAssertEqual(
            apple.compactSpecLine(weightFileBytes: UInt64(3.4 * 1_073_741_824)),
            "Apple M4 · 12-core GPU · 32GB unified · macOS 15.4 · arm64 · 3.4GB .antk · Desert Ant SDK 7.0.0"
        )

        let discrete = LLMSystemSpecs(
            chip: "AMD Ryzen 9 7950X",
            cpuCores: 32,
            gpu: "NVIDIA RTX 4090",
            gpuCores: nil,
            totalMemoryBytes: 64 * 1_073_741_824,
            unifiedMemory: false,
            gpuMemoryBytes: 24 * 1_073_741_824,
            os: "Ubuntu 24.04",
            arch: "x86_64",
            software: "Desert Ant SDK 6.1.0"
        )
        XCTAssertEqual(discrete.chipAndGPU, "AMD Ryzen 9 7950X · NVIDIA RTX 4090")
        XCTAssertEqual(discrete.memorySummary, "64GB RAM · 24GB VRAM")
        XCTAssertEqual(discrete.systemDetail, "64GB RAM · 24GB VRAM")

        let live = LLMSystemSpecs.current()
        XCTAssertFalse(live.chip.isEmpty)
        XCTAssertGreaterThan(live.cpuCores, 0)
        XCTAssertGreaterThan(live.totalMemoryBytes, 0)
        XCTAssertFalse(live.os.isEmpty)
        XCTAssertFalse(live.arch.isEmpty)
        XCTAssertEqual(live.software, "Desert Ant SDK \(Version.core)")
        #if os(macOS)
        XCTAssertTrue(live.os.hasPrefix("macOS "))
        if let cg = BrandLogo.lockupCreamCGImage() {
            XCTAssertEqual(cg.width, BrandLogo.contentCropWidth)
            XCTAssertEqual(cg.height, BrandLogo.contentCropHeight)
        } else {
            XCTFail("Expected embedded official Desert Ant Labs lockup PNG to decode")
        }
        #endif
    }

    func testBenchShareFormatsMarkdownSVGAndPNG() throws {
        let specs = LLMSystemSpecs(
            chip: "Apple M3 Max",
            cpuCores: 16,
            gpu: "Apple M3 Max",
            gpuCores: 40,
            totalMemoryBytes: 64 * 1_073_741_824,
            unifiedMemory: true,
            gpuMemoryBytes: nil,
            os: "macOS 15.4",
            arch: "arm64",
            software: "Desert Ant SDK 6.1.0"
        )
        let weightBytes = UInt64(3.4 * 1_073_741_824)
        let sample = Bench.Report(
            model: "gemma-4-e2b",
            displayName: "Gemma 4 E2B",
            edition: LLMEdition.desertAntSilver.rawValue,
            backend: "Metal",
            hardware: "Apple M3 Max  ·  64GB  ·  Metal",
            system: specs,
            weightPath: "/tmp/gemma-4-e2b-silver.antk",
            weightFileBytes: weightBytes,
            promptTokens: 512,
            genTokens: 128,
            runs: 1,
            speculative: true,
            ppTokPerSec: 9586.0,
            tgTokPerSec: 236.6,
            ttftMs: 53.4,
            peakDirtyMemoryBytes: 164 * 1_048_576,
            tokensPerForward: nil,
            denoisingSteps: nil,
            canvasesCompleted: nil,
            samples: []
        )

        let cmd = LLMBenchShare.reproduceCommand(
            modelID: sample.model,
            edition: .desertAntSilver,
            promptTokens: 512,
            genTokens: 128,
            runs: 1,
            backend: "Metal"
        )
        XCTAssertEqual(cmd, "da bench gemma-4-e2b --share")
        let customCmd = LLMBenchShare.reproduceCommand(
            modelID: "qwen3.5-4b",
            edition: .desertAnt,
            promptTokens: 256,
            genTokens: 64,
            runs: 3,
            backend: "CPU"
        )
        XCTAssertEqual(customCmd, "da bench qwen3.5-4b --standard -p 256 -g 64 --runs 3 --backend cpu --share")

        let md = LLMBenchShare.renderMarkdown(report: sample, edition: .desertAntSilver, reproduceCmd: cmd)
        XCTAssertTrue(md.contains("**Gemma 4 E2B**"))
        XCTAssertTrue(md.contains("236.6 tok/s"))
        XCTAssertTrue(md.contains("9,586 tok/s"))
        XCTAssertTrue(md.contains("53.4ms"))
        XCTAssertTrue(md.contains("164MB"))
        XCTAssertTrue(md.contains("3.4GB"))
        XCTAssertTrue(md.contains("Apple M3 Max · 40-core GPU"))
        XCTAssertTrue(md.contains("64GB unified"))
        XCTAssertTrue(md.contains("macOS 15.4 · arm64"))
        XCTAssertTrue(md.contains("Desert Ant SDK 6.1.0"))
        XCTAssertFalse(md.contains("Ant Kernels 0.1.0"))
        XCTAssertFalse(md.contains("faster"))
        XCTAssertTrue(md.contains("https://desertant.com"))
        XCTAssertFalse(md.contains("—"))
        XCTAssertFalse(md.contains("–"))

        let svg = LLMBenchShare.renderSVG(report: sample, edition: .desertAntSilver)
        XCTAssertTrue(svg.contains("viewBox=\"0 0 1200 630\""))
        XCTAssertTrue(svg.contains("#fbfaf4"))
        XCTAssertTrue(svg.contains("#0e1113"))
        XCTAssertTrue(svg.contains("#1c525d"))
        XCTAssertTrue(svg.contains("Desert Ant Labs"))
        XCTAssertFalse(svg.contains(">DESERT ANT<"))
        XCTAssertFalse(svg.contains(">BENCHMARK<"))
        XCTAssertTrue(svg.contains("Gemma 4 E2B"))
        XCTAssertTrue(svg.contains("236.6"))
        XCTAssertTrue(svg.contains("3.4GB on disk"))
        XCTAssertFalse(svg.contains("RUNTIME COMPARISON"))
        XCTAssertTrue(svg.contains("Desert Ant SDK 6.1.0"))
        XCTAssertFalse(svg.contains("Ant Kernels 0.1.0"))
        XCTAssertTrue(svg.contains("desertant.com"))
        XCTAssertFalse(svg.contains("$ da bench"))
        XCTAssertFalse(svg.contains("—"))

        // A single-run card shows the system panel and no tagline.
        let singleRun = Bench.Report(
            model: sample.model,
            displayName: sample.displayName,
            edition: sample.edition,
            backend: sample.backend,
            hardware: sample.hardware,
            system: sample.system,
            weightPath: sample.weightPath,
            weightFileBytes: sample.weightFileBytes,
            promptTokens: sample.promptTokens,
            genTokens: sample.genTokens,
            runs: sample.runs,
            speculative: sample.speculative,
            ppTokPerSec: sample.ppTokPerSec,
            tgTokPerSec: sample.tgTokPerSec,
            ttftMs: sample.ttftMs,
            peakDirtyMemoryBytes: sample.peakDirtyMemoryBytes,
            tokensPerForward: nil,
            denoisingSteps: nil,
            canvasesCompleted: nil,
            samples: []
        )
        let singleSVG = LLMBenchShare.renderSVG(
            report: singleRun,
            edition: .desertAntSilver
        )
        XCTAssertTrue(singleSVG.contains("SYSTEM"))
        XCTAssertTrue(singleSVG.contains("OS / ARCH"))
        XCTAssertTrue(singleSVG.contains("MODEL SIZE"))
        XCTAssertTrue(singleSVG.contains("RUNTIME / MODE"))
        XCTAssertTrue(singleSVG.contains("Apple M3 Max · 40-core GPU"))
        XCTAssertTrue(singleSVG.contains("macOS 15.4"))
        XCTAssertFalse(singleSVG.contains("Zero cloud calls"))

        let resolvedPNG = try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/out.png", modelID: "gemma-4-e2b", chipName: "Apple M3 Max")
        XCTAssertEqual(resolvedPNG.format, .png)
        let resolvedSVG = try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/out.svg", modelID: "gemma-4-e2b", chipName: "Apple M3 Max")
        XCTAssertEqual(resolvedSVG.format, .svg)
        let resolvedMD = try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/out.md", modelID: "gemma-4-e2b", chipName: "Apple M3 Max")
        XCTAssertEqual(resolvedMD.format, .md)
        let resolvedJSON = try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/out.json", modelID: "gemma-4-e2b", chipName: "Apple M3 Max")
        XCTAssertEqual(resolvedJSON.format, .json)
        let resolvedDir = try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/cards", modelID: "gemma-4-e2b", chipName: "Apple M3 Max")
        XCTAssertTrue(resolvedDir.path.hasPrefix("/tmp/cards/desert-ant-bench-gemma-4-e2b-m3-max."))
        XCTAssertThrowsError(try LLMBenchShare.resolveSaveTarget(rawPath: "/tmp/out.bmp", modelID: "gemma-4-e2b"))

        #if os(macOS)
        let pngData = try LLMBenchShare.renderPNG(report: sample, edition: .desertAntSilver)
        XCTAssertTrue(pngData.count > 10_000)
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let singlePNGData = try LLMBenchShare.renderPNG(report: singleRun, edition: .desertAntSilver)
        XCTAssertTrue(singlePNGData.count > 10_000)
        XCTAssertEqual(Array(singlePNGData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        #endif
    }

    /// A Windows folder keeps its drive letter: `--model-dir` is never split, and `DAL_LLM_DIR` splits on `;` there.
    func testSearchDirectoriesKeepWindowsDriveLetters() {
        let modelDir = #"C:\Users\runner\AppData\Local\Temp\models"#
        let dirs = LLMCatalog.searchDirectories(
            extraDir: modelDir,
            env: ["DAL_LLM_DIR": #"D:\weights;E:\more weights"#],
            listSeparator: ";"
        )
        XCTAssertEqual(Array(dirs.prefix(3)), [modelDir, #"D:\weights"#, #"E:\more weights"#])
        XCTAssertFalse(dirs.contains("C"), "\(dirs)")

        // Elsewhere the list splits on `:`, and a `--model-dir` with a colon in it stays whole.
        let unix = LLMCatalog.searchDirectories(
            extraDir: "/tmp/a:b",
            env: ["DAL_LLM_DIR": "/srv/one:/srv/two"],
            listSeparator: ":"
        )
        XCTAssertEqual(Array(unix.prefix(3)), ["/tmp/a:b", "/srv/one", "/srv/two"])
    }

    func testLLMCatalogHygieneHasNoPersonalPathsOrInternalFilenames() {
        // Pass an explicit DESERTANT_CACHE so the developer's own saved cache location does not pollute default-path hygiene checks.
        let searchDirs = LLMCatalog.searchDirectories(extraDir: nil, env: ["DESERTANT_CACHE": "/tmp/da-hygiene-test"])
        for dir in searchDirs {
            XCTAssertFalse(dir.contains("/Volumes/PV-2TB"), "Personal volume path leaked into searchDirectories: \(dir)")
            XCTAssertFalse(dir.contains("eagle3-tmp"), "Internal temp path leaked into searchDirectories: \(dir)")
        }

        let forbidden = ["pro13g", "rco12g", "nl2", "-sota", "/volumes/pv-2tb"]
        for entry in LLMCatalog.all {
            let names = entry.silverFileNames + entry.standardFileNames + entry.subdirs + entry.aliases
            for item in names {
                let lower = item.lowercased()
                for token in forbidden {
                    XCTAssertFalse(lower.contains(token), "Internal token '\(token)' leaked in \(entry.id): \(item)")
                }
            }
        }
    }

    func testDiskSpacePreflightBlocksInsufficientSpaceAndPassesWhenSufficient() throws {
        let gib: UInt64 = 1_073_741_824
        let modelBytes = UInt64(3.4 * Double(gib))

        // Insufficient space fails with exact needed/available sizes and DAL_CACHE_DIR hint.
        XCTAssertThrowsError(
            try DiskSpaceCheck.validate(
                requiredBytes: modelBytes,
                headroomBytes: DiskSpaceCheck.defaultHeadroomBytes,
                availableBytes: UInt64(1.2 * Double(gib)),
                cachePath: "/tmp/dal-cache",
                modelName: "Gemma 4 E2B"
            )
        ) { error in
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("/tmp/dal-cache"), msg)
            XCTAssertTrue(msg.contains("Gemma 4 E2B"), msg)
            XCTAssertTrue(msg.contains("3.9GB"), msg)
            XCTAssertTrue(msg.contains("3.4GB"), msg)
            XCTAssertTrue(msg.contains("512MB"), msg)
            XCTAssertTrue(msg.contains("1.2GB"), msg)
            XCTAssertTrue(msg.contains("DAL_CACHE_DIR"), msg)
        }

        XCTAssertNoThrow(
            try DiskSpaceCheck.validate(
                requiredBytes: modelBytes,
                headroomBytes: DiskSpaceCheck.defaultHeadroomBytes,
                availableBytes: 10 * gib,
                cachePath: "/tmp/dal-cache",
                modelName: "Gemma 4 E2B"
            )
        )

        // Specialist disk check enforces minimum headroom even when exact size is unknown.
        XCTAssertThrowsError(
            try DiskSpaceCheck.validateSpecialistDownload(
                modelName: "emo",
                approximateBytes: nil,
                availableBytes: 64 * 1_048_576,
                cachePath: "/tmp/dal-cache"
            )
        ) { error in
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("256MB"), msg)
            XCTAssertTrue(msg.contains("DAL_CACHE_DIR"), msg)
        }
        XCTAssertNoThrow(
            try DiskSpaceCheck.validateSpecialistDownload(
                modelName: "emo",
                approximateBytes: nil,
                availableBytes: 2 * gib,
                cachePath: "/tmp/dal-cache"
            )
        )
    }

    func testPreDownloadPreflightChecksHardwareAndDiskBeforeModelStore() throws {
        let gib: UInt64 = 1_073_741_824
        let tinyHost = LLMDeviceCapabilities(
            totalMemoryBytes: 4 * gib,
            freeDiskBytes: 50 * gib,
            hasMetal: true
        )

        // Insufficient RAM fails before download. Gemma 4 E2B Standard needs 6GB, Silver 4GB.
        XCTAssertThrowsError(
            try LLMRuntime.preflight(
                descriptor: .gemma4E2BStandard,
                capabilities: tinyHost,
                backend: .auto,
                alreadyDownloaded: false,
                checkHardware: true,
                cachePath: "/tmp/dal-cache"
            )
        ) { error in
            let msg = "\(error)"
            XCTAssertTrue(msg.contains("--no-hardware-check"), msg)
        }

        // --no-hardware-check downgrades RAM failure to a warning when disk space is sufficient.
        let overridden = try LLMRuntime.preflight(
            descriptor: .gemma4E2BStandard,
            capabilities: tinyHost,
            backend: .auto,
            alreadyDownloaded: false,
            checkHardware: false,
            cachePath: "/tmp/dal-cache"
        )
        XCTAssertFalse(overridden.warnings.isEmpty)
        XCTAssertTrue(overridden.warnings[0].contains("--no-hardware-check"))

        // Even with --no-hardware-check, insufficient disk space still blocks download.
        let lowDiskHost = LLMDeviceCapabilities(
            totalMemoryBytes: 32 * gib,
            freeDiskBytes: 1 * gib,
            hasMetal: true
        )
        XCTAssertThrowsError(
            try LLMRuntime.preflight(
                descriptor: .gemma4E2B,
                capabilities: lowDiskHost,
                backend: .auto,
                alreadyDownloaded: false,
                checkHardware: false,
                cachePath: "/tmp/dal-cache"
            )
        ) { error in
            XCTAssertTrue("\(error)".contains("Not enough disk space"))
        }

        // Already-downloaded model skips disk space check.
        let alreadyOK = try LLMRuntime.preflight(
            descriptor: .gemma4E2B,
            capabilities: lowDiskHost,
            backend: .auto,
            alreadyDownloaded: true,
            checkHardware: true,
            cachePath: "/tmp/dal-cache"
        )
        XCTAssertEqual(alreadyOK.backend, .metal)
        XCTAssertTrue(alreadyOK.warnings.isEmpty)

        // Friendly download error messages for 401/404/integrity failures.
        let gemma = try XCTUnwrap(LLMCatalog.resolve("gemma-4-e2b"))
        let desc = try XCTUnwrap(gemma.descriptor)
        let err401 = LLMRuntime.formatDownloadError(ModelStoreError.unreachable("GET https://hf: HTTP 401"), entry: gemma, descriptor: desc)
        XCTAssertTrue(err401.description.contains("HF_TOKEN"))
        XCTAssertTrue(err401.description.contains("--model-path"))
        let err404 = LLMRuntime.formatDownloadError(ModelStoreError.notInRepo("ant/gemma4-e2b-nl4.antk"), entry: gemma, descriptor: desc)
        XCTAssertTrue(err404.description.contains("HF_TOKEN"))
        XCTAssertTrue(err404.description.contains("--model-path"))
        let errPin = LLMRuntime.formatDownloadError(ModelStoreError.pinMismatch("sha mismatch"), entry: gemma, descriptor: desc)
        XCTAssertTrue(errPin.description.contains("verification failed"))
    }

    func testPullResolvesSpecialistsAndCuratedLLMsWithFlags() throws {
        let llmTarget = try Pull.resolveTarget("gemma-4-e2b")
        if case .llm(let entry, let ed) = llmTarget {
            XCTAssertEqual(entry.id, "gemma-4-e2b")
            XCTAssertNil(ed)
        } else {
            XCTFail("Expected LLM target for gemma-4-e2b")
        }

        let editionTarget = try Pull.resolveTarget("qwen4", edition: .standard)
        if case .llm(_, let ed) = editionTarget {
            XCTAssertEqual(ed, .standard)
        } else {
            XCTFail("Expected Standard LLM target for qwen4 --edition standard")
        }

        let silverTarget = try Pull.resolveTarget("qwen4", silver: true, standard: false)
        if case .llm(let entry, let ed) = silverTarget {
            XCTAssertEqual(entry.id, "qwen4-35b-a3b")
            XCTAssertEqual(ed, .silver)
        } else {
            XCTFail("Expected Silver LLM target for qwen4")
        }

        let suffixTarget = try Pull.resolveTarget("gemma4-e2b:standard")
        if case .llm(let entry, let ed) = suffixTarget {
            XCTAssertEqual(entry.id, "gemma-4-e2b")
            XCTAssertEqual(ed, .standard)
        } else {
            XCTFail("Expected Standard LLM target for gemma4-e2b:standard")
        }

        let specialistTarget = try Pull.resolveTarget("emo")
        XCTAssertEqual(specialistTarget, .specialist(id: "emo"))

        XCTAssertThrowsError(try Pull.resolveTarget("gemma-4-e2b", silver: true, standard: true))

        let pullCmd = try XCTUnwrap(
            try DesertAnt.parseAsRoot([
                "pull", "gemma-4-e2b", "--standard", "--no-hardware-check", "--backend", "cpu",
            ]) as? Pull
        )
        XCTAssertEqual(pullCmd.model, "gemma-4-e2b")
        XCTAssertTrue(pullCmd.standard)
        XCTAssertFalse(pullCmd.silver)
        XCTAssertTrue(pullCmd.noHardwareCheck)
        XCTAssertEqual(pullCmd.backend, .cpu)
    }

    func testDoctorReportJSONAndTextReflectRealHardwareAndZeroLiteRTOrMLX() throws {
        let gib: UInt64 = 1_073_741_824
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 32 * gib,
            freeDiskBytes: 3 * gib,
            hasMetal: true,
            hasCUDA: false,
            hasVulkan: false
        )
        let specs = LLMSystemSpecs(
            chip: "Apple M4 Pro",
            cpuCores: 14,
            gpu: "Apple M4 Pro",
            gpuCores: 20,
            totalMemoryBytes: 32 * gib,
            unifiedMemory: true,
            gpuMemoryBytes: nil,
            os: "macOS 15.4",
            arch: "arm64",
            software: "Desert Ant SDK \(Version.core)"
        )

        let report = Doctor.buildReport(
            capabilities: caps,
            specs: specs,
            cachePath: "/tmp/dal-cache",
            cacheUsedBytes: 1_200_000_000,
            freeDiskBytes: 3 * gib,
            downloadedSpecialists: ["emo"],
            downloadedLLMs: ["gemma-4-e2b"],
            latest: Version.cli,
            hasCoreML: true,
            hasFFmpeg: true,
            apiKeySource: nil
        )

        XCTAssertEqual(report.system.chip, "Apple M4 Pro")
        XCTAssertEqual(report.system.gpuCores, 20)
        XCTAssertTrue(report.backends.metal)
        XCTAssertFalse(report.backends.cuda)
        XCTAssertFalse(report.backends.vulkan)
        XCTAssertTrue(report.backends.cpu)
        XCTAssertTrue(report.backends.coreml)
        XCTAssertNotNil(report.disk.lowDiskWarning)
        XCTAssertEqual(report.llmReadiness.total, 9)
        XCTAssertEqual(report.llmReadiness.fits + report.llmReadiness.tight + report.llmReadiness.tooLarge, 9)
        XCTAssertEqual(report.llmReadiness.downloaded, ["gemma-4-e2b"])

        let jsonData = try JSONEncoder().encode(report)
        let jsonString = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertFalse(jsonString.contains("\"litert\""), "Doctor JSON must not contain obsolete litert key")
        XCTAssertFalse(jsonString.contains("\"mlx\""), "Doctor JSON must not contain obsolete mlx key")
        XCTAssertTrue(jsonString.contains("\"llmReadiness\""))
        XCTAssertTrue(jsonString.contains("\"freeDiskBytes\""))

        let text = Doctor.renderLines(for: report, palette: Palette(enabled: false), width: 80).joined(separator: "\n")
        XCTAssertTrue(text.contains("Apple M4 Pro · 20-core GPU"))
        XCTAssertTrue(text.contains("Metal"))
        XCTAssertTrue(text.contains("CUDA"))
        XCTAssertTrue(text.contains("Vulkan"))
        XCTAssertTrue(text.contains("Low disk space"))
        XCTAssertFalse(text.contains("LiteRT"))
        XCTAssertFalse(text.contains("MLX"))
        XCTAssertFalse(text.contains("—"))
        XCTAssertFalse(text.contains("–"))
    }

    func testInfoLLMCardIncludesFitDiskCheckCLICommandsAndSwiftSnippet() throws {
        let gib: UInt64 = 1_073_741_824
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 32 * gib,
            freeDiskBytes: 64 * gib,
            hasMetal: true
        )
        let gemma = try XCTUnwrap(LLMCatalog.resolve("gemma-4-e2b"))
        let (card, avail, compat) = Info.buildLLMCard(for: gemma, capabilities: caps, freeDiskBytes: 64 * gib)

        XCTAssertEqual(card.id, "gemma-4-e2b")
        XCTAssertEqual(card.backend, "Metal")
        XCTAssertTrue(card.downloadable)
        XCTAssertTrue(card.swiftSnippet.contains("import LLM"))
        XCTAssertTrue(card.swiftSnippet.contains("LLM.load(.gemma4E2B)"))
        XCTAssertTrue(card.swiftSnippet.contains("for try await chunk in llm.stream("))

        let lines = Info.renderLLMLines(for: gemma, card: card, avail: avail, compat: compat, palette: Palette(enabled: false))
        let rendered = lines.joined(separator: "\n")
        XCTAssertTrue(rendered.contains("Gemma 4 E2B"))
        XCTAssertTrue(rendered.contains("Metal"))
        XCTAssertTrue(rendered.contains("Disk space"))
        XCTAssertTrue(rendered.contains("bench gemma-4-e2b --share"))
        XCTAssertTrue(rendered.contains("serve gemma-4-e2b"))
        XCTAssertTrue(rendered.contains("Swift SDK"))
        XCTAssertTrue(rendered.contains("LLM.load(.gemma4E2B)"))
        XCTAssertFalse(rendered.contains("—"))
        XCTAssertFalse(rendered.contains("–"))

        // The card describes Silver unless Standard is asked for, and then every line agrees on Standard.
        XCTAssertEqual(card.edition, "Desert Ant Silver")
        XCTAssertTrue(rendered.contains("Desert Ant Silver (default), Standard"))
        XCTAssertFalse(rendered.contains("--standard"))
        let isLocal = card.localPath != nil
        if !isLocal {
            XCTAssertEqual(card.approximateDownloadBytes, LLMDescriptor.gemma4E2BSilver.approximateBytes)
        }
        let (stdCard, stdAvail, stdCompat) = Info.buildLLMCard(
            for: gemma, edition: .standard, capabilities: caps, freeDiskBytes: 64 * gib
        )
        XCTAssertEqual(stdCard.edition, "Desert Ant")
        XCTAssertTrue(stdCard.swiftSnippet.contains("LLM.load(.gemma4E2BStandard)"))
        if stdCard.localPath == nil {
            XCTAssertEqual(stdCard.approximateDownloadBytes, LLMDescriptor.gemma4E2BStandard.approximateBytes)
        }
        let stdRendered = Info.renderLLMLines(
            for: gemma, card: stdCard, avail: stdAvail, compat: stdCompat, palette: Palette(enabled: false)
        ).joined(separator: "\n")
        XCTAssertTrue(stdRendered.contains("bench gemma-4-e2b --standard --share"))
        XCTAssertTrue(stdRendered.contains("serve gemma-4-e2b --standard"))

        // Specialist runtime labels must never mention LiteRT.
        let labels = Info.cleanRuntimeLabels([.coreml, .litert])
        XCTAssertEqual(labels, ["Core ML", "Ant Kernels"])
        XCTAssertFalse(labels.contains("LiteRT"))
        let emoModel = try XCTUnwrap(Manifest.shared.model("emo"))
        let emoSnippet = try XCTUnwrap(Info.swiftSnippet(forSpecialist: emoModel))
        XCTAssertTrue(emoSnippet.contains("import Emo"))
    }

    func testEmbeddedDocsIncludeLLMAndDiffusionPages() throws {
        let llmDoc = try XCTUnwrap(Embedded.docs.first { $0.name == "llm" })
        XCTAssertEqual(Docs.title(of: llmDoc.markdown), "Open-weight LLMs")
        XCTAssertTrue(llmDoc.markdown.contains("da chat qwen3.5-4b --standard"))

        let diffDoc = try XCTUnwrap(Embedded.docs.first { $0.name == "diffusion" })
        XCTAssertEqual(Docs.title(of: diffDoc.markdown), "DiffusionGemma")
        XCTAssertTrue(diffDoc.markdown.contains("--canvas-length"))
    }

    func testCommandsInheritSmartDefaultContextAndCatalogChatFormats() throws {
        let runDefault = try XCTUnwrap(try DesertAnt.parseAsRoot(["run", "qwen3.5-4b", "Hi"]) as? Run)
        XCTAssertNil(runDefault.context)
        let runExplicit = try XCTUnwrap(try DesertAnt.parseAsRoot(["run", "qwen3.5-4b", "--context", "32768", "Hi"]) as? Run)
        XCTAssertEqual(runExplicit.context, .exact(32768))

        let chatDefault = try XCTUnwrap(try DesertAnt.parseAsRoot(["chat", "gemma4-e2b"]) as? Chat)
        XCTAssertNil(chatDefault.context)
        let chatExplicit = try XCTUnwrap(try DesertAnt.parseAsRoot(["chat", "gemma4-e2b", "--context", "65536"]) as? Chat)
        XCTAssertEqual(chatExplicit.context, .exact(65536))

        let serveDefault = try XCTUnwrap(try DesertAnt.parseAsRoot(["serve", "ministral"]) as? Serve)
        XCTAssertNil(serveDefault.context)
        let serveExplicit = try XCTUnwrap(try DesertAnt.parseAsRoot(["serve", "ministral", "--context", "16384"]) as? Serve)
        XCTAssertEqual(serveExplicit.context, .exact(16384))

        XCTAssertEqual(LLMCatalog.resolve("qwen4")?.chatFormat, .qwen4)
        XCTAssertEqual(LLMCatalog.resolve("inkling")?.chatFormat, .inkling)
        XCTAssertEqual(LLMCatalog.resolve("gemma4-e2b")?.chatFormat, .gemma4)
        XCTAssertEqual(LLMCatalog.resolve("qwen3.5-4b")?.chatFormat, .chatML)
        XCTAssertEqual(LLMCatalog.resolve("ministral")?.chatFormat, .mistral)

        let plain = Palette(enabled: false)
        var harmonyFilter = ThinkStreamFilter(hideThink: true, palette: plain)
        let harmonyOut = harmonyFilter.push("<|channel|>analysis<|message|>plan<|end|>Answer.") + harmonyFilter.finish()
        XCTAssertEqual(harmonyOut, "Answer.")

        var inklingFilter = ThinkStreamFilter(hideThink: true, palette: plain)
        let inklingOut = inklingFilter.push("<|message_model|><|content_thinking|>plan<|end_message|>Answer.") + inklingFilter.finish()
        XCTAssertEqual(inklingOut, "Answer.")
    }

    private static func writeTestAntk(family: UInt32, entries: [(String, Data)]) throws -> String {
        let align = 64
        var offset = 24 + entries.reduce(0) { $0 + 2 + $1.0.utf8.count + 16 }
        var table: [(Int, Int)] = []
        for (_, d) in entries {
            offset = (offset + align - 1) / align * align
            table.append((offset, d.count))
            offset += d.count
        }
        var out = Data(count: offset)
        out.withUnsafeMutableBytes { buf in
            let p = buf.baseAddress!
            p.storeBytes(of: UInt32(0x4B54_4E41).littleEndian, toByteOffset: 0, as: UInt32.self)
            p.storeBytes(of: UInt32(3).littleEndian, toByteOffset: 4, as: UInt32.self)
            p.storeBytes(of: family.littleEndian, toByteOffset: 8, as: UInt32.self)
            p.storeBytes(of: UInt32(align).littleEndian, toByteOffset: 12, as: UInt32.self)
            p.storeBytes(of: UInt32(entries.count).littleEndian, toByteOffset: 16, as: UInt32.self)
            p.storeBytes(of: UInt32(0).littleEndian, toByteOffset: 20, as: UInt32.self)
            var o = 24
            for (idx, (name, data)) in entries.enumerated() {
                let nb = Array(name.utf8)
                p.storeBytes(of: UInt16(nb.count).littleEndian, toByteOffset: o, as: UInt16.self); o += 2
                nb.withUnsafeBytes { (p + o).copyMemory(from: $0.baseAddress!, byteCount: nb.count) }; o += nb.count
                p.storeBytes(of: UInt64(table[idx].0).littleEndian, toByteOffset: o, as: UInt64.self); o += 8
                p.storeBytes(of: UInt64(table[idx].1).littleEndian, toByteOffset: o, as: UInt64.self); o += 8
                if !data.isEmpty {
                    data.withUnsafeBytes { (p + table[idx].0).copyMemory(from: $0.baseAddress!, byteCount: data.count) }
                }
            }
        }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("da_cli_serve_\(UUID().uuidString).antk").path
        try out.write(to: URL(fileURLWithPath: path))
        return path
    }

    private static func makeTinyDenseAntk(tokenizerJSON: Data) throws -> String {
        func dataOf<T>(_ arr: [T]) -> Data { arr.withUnsafeBytes { Data($0) } }
        func f16Bits(_ v: Float) -> UInt16 { Float16(v).bitPattern }
        let layers = 2, width = 32, vocab = 16, heads = 2, kvHeads = 1, hd = 16, rope = 12, ff = 32
        var e: [(String, Data)] = []
        func nl4(_ n: String, _ r: Int, _ c: Int) {
            e.append(("\(n).nl", Data(repeating: 0x99, count: r * c / 2)))
            e.append(("\(n).scales", dataOf([UInt16](repeating: f16Bits(0.01), count: r * (c / 32)))))
        }
        let shape: [UInt32] = [UInt32(layers), UInt32(width), UInt32(vocab), 64,
                               UInt32(heads), UInt32(kvHeads), UInt32(hd), UInt32(rope),
                               UInt32(ff), 1, 15, 1]
        e.append(("shape", dataOf(shape)))
        e.append(("scalars", dataOf([Float(1e-5), 0.1, 16.0, 1.0])))
        e.append(("rope.inv_freq", dataOf((0..<(rope / 2)).map { 1.0 / powf(10000.0, Float(2 * $0) / Float(rope)) })))
        for i in 0..<layers {
            e.append(("l\(i).in_norm", dataOf([Float](repeating: 1, count: width))))
            nl4("l\(i).qkv", (heads + 2 * kvHeads) * hd, width)
            nl4("l\(i).o", width, heads * hd)
            e.append(("l\(i).ff_norm", dataOf([Float](repeating: 1, count: width))))
            nl4("l\(i).gate_up", 2 * ff, width)
            nl4("l\(i).down", width, ff)
        }
        e.append(("final_norm", dataOf([Float](repeating: 1, count: width))))
        nl4("head", vocab, width)
        e.append(("tokenizer.json", tokenizerJSON))
        return try writeTestAntk(family: 0x8000_000A, entries: e)
    }

    private static func makeTinyQwen35Antk(tokenizerJSON: Data) throws -> String {
        func dataOf<T>(_ arr: [T]) -> Data { arr.withUnsafeBytes { Data($0) } }
        func f16Bits(_ v: Float) -> UInt16 { Float16(v).bitPattern }
        let width = 32, vocab = 16, heads = 2, kvHeads = 1, hd = 16, rope = 8
        let lkH = 1, lvH = 2, lkD = 8, lvD = 8, convK = 4, ff = 32
        let qkvr = 2 * lkH * lkD + lvH * lvD
        var e: [(String, Data)] = []
        func nl4(_ n: String, _ r: Int, _ c: Int) {
            e.append(("\(n).nl", Data(repeating: 0x99, count: r * c / 2)))
            e.append(("\(n).scales", dataOf([UInt16](repeating: f16Bits(0.01), count: r * (c / 32)))))
        }
        e.append(("shape", dataOf([UInt32(2), 32, 16, 64, 2, 1, 16, 8, 1, 2, 8, 8, 4, 32, 15])))
        e.append(("layer_types", Data([0, 1])))
        e.append(("scalars", dataOf([Float(1e-6), 10000.0])))
        e.append(("rope.inv_freq", dataOf((0..<(rope / 2)).map { 1.0 / powf(10000.0, Float(2 * $0) / Float(rope)) })))
        e.append(("l0.norm1", dataOf([Float](repeating: 1, count: width))))
        e.append(("l0.norm2", dataOf([Float](repeating: 1, count: width))))
        nl4("l0.qkv", qkvr, width); nl4("l0.z", lvH * lvD, width)
        e.append(("l0.ba", dataOf([UInt16](repeating: f16Bits(0.05), count: 2 * lvH * width))))
        e.append(("l0.conv", dataOf([Float](repeating: 0.25, count: qkvr * convK))))
        e.append(("l0.decay", dataOf([Float](repeating: -0.5, count: lvH))))
        e.append(("l0.dt_bias", dataOf([Float](repeating: 0.1, count: lvH))))
        e.append(("l0.gnorm", dataOf([Float](repeating: 1, count: lvD))))
        e.append(("l0.out", dataOf([UInt16](repeating: f16Bits(0.02), count: width * lvH * lvD))))
        nl4("l0.gate_up", 2 * ff, width); nl4("l0.down", width, ff)
        e.append(("l1.norm1", dataOf([Float](repeating: 1, count: width))))
        e.append(("l1.norm2", dataOf([Float](repeating: 1, count: width))))
        nl4("l1.q", 2 * heads * hd, width); nl4("l1.kv", 2 * kvHeads * hd, width)
        e.append(("l1.q_norm", dataOf([Float](repeating: 1, count: hd))))
        e.append(("l1.k_norm", dataOf([Float](repeating: 1, count: hd))))
        nl4("l1.o", width, heads * hd); nl4("l1.gate_up", 2 * ff, width); nl4("l1.down", width, ff)
        e.append(("norm", dataOf([Float](repeating: 1, count: width))))
        nl4("head", vocab, width)
        e.append(("tokenizer.json", tokenizerJSON))
        return try writeTestAntk(family: 0x8000_0008, entries: e)
    }

    func testServeEngineLongestCommonPrefixCachingPureKVAndHybridSnapshot() throws {
        let tokJSON = Data("""
        {
          "model": {
            "type": "BPE",
            "vocab": {
              "s": 0, "u": 1, "a": 2, "b": 3, "c": 4, "d": 5, "e": 6, "f": 7,
              "g": 8, "h": 9, "i": 10, "j": 11, "k": 12, "l": 13, "m": 14, "<eos>": 15
            },
            "merges": []
          },
          "added_tokens": [
            { "id": 15, "content": "<eos>", "special": true }
          ]
        }
        """.utf8)

        let simpleTemplate = LLMChatTemplate(
            jinja: try LLMJinjaTemplate(template: "{% for m in messages %}{{ m.role[0] }}{{ m.content }}{% endfor %}{% if add_generation_prompt %}a{% endif %}"),
            bosToken: nil,
            eosToken: "<eos>",
            format: .plain
        )

        // 1. Pure-KV (Dense): append-only continuation + exact rewind on branched turn.
        let densePath = try Self.makeTinyDenseAntk(tokenizerJSON: tokJSON)
        defer { try? FileManager.default.removeItem(atPath: densePath) }

        let denseLLM = try LLM.load(path: densePath, chatTemplate: simpleTemplate, context: 64, threads: 2, backend: .cpu, checkHardware: false)
        let denseLoaded = LoadedLLM(
            modelID: "tiny-dense", displayName: "Tiny Dense", edition: .desertAnt,
            weightPath: densePath, fileSizeBytes: 1024, llm: denseLLM
        )
        let denseEngine = try ServeEngine(loaded: denseLoaded, context: .exact(64), noSpec: true, backend: .cpu)
        XCTAssertTrue(denseEngine.session.supportsRewind)

        let turn1 = try denseEngine.generate(
            messages: [.system("bcd"), .user("ef")],
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertEqual(denseEngine.lastReusedPrefixTokens, 0)

        // Append-only continuation reuses Turn 1 prompt + generated tokens.
        let turn2Msgs: [LLMMessage] = [.system("bcd"), .user("ef"), .assistant(turn1.text), .user("gh")]
        let turn2 = try denseEngine.generate(
            messages: turn2Msgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertGreaterThan(denseEngine.lastReusedPrefixTokens, 0)

        // Branched turn sharing system prefix triggers pure-KV exact rewind.
        let branchMsgs: [LLMMessage] = [.system("bcd"), .user("ij")]
        let branch = try denseEngine.generate(
            messages: branchMsgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertGreaterThan(denseEngine.lastReusedPrefixTokens, 0)

        // Compare branched output against a fresh engine (bit-exact parity).
        let freshDense = try ServeEngine(loaded: denseLoaded, context: .exact(64), noSpec: true, backend: .cpu)
        let refBranch = try freshDense.generate(
            messages: branchMsgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertEqual(branch.text, refBranch.text)

        let freshDense2 = try ServeEngine(loaded: denseLoaded, context: .exact(64), noSpec: true, backend: .cpu)
        let refTurn2 = try freshDense2.generate(
            messages: turn2Msgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertEqual(turn2.text, refTurn2.text)

        // 2. Hybrid (Qwen3.5): system-prompt prefix snapshot reuse across branched turns.
        let qwenPath = try Self.makeTinyQwen35Antk(tokenizerJSON: tokJSON)
        defer { try? FileManager.default.removeItem(atPath: qwenPath) }

        let qwenLLM = try LLM.load(path: qwenPath, chatTemplate: simpleTemplate, context: 64, threads: 2, backend: .cpu, checkHardware: false)
        let qwenLoaded = LoadedLLM(
            modelID: "tiny-qwen35", displayName: "Tiny Qwen3.5", edition: .desertAnt,
            weightPath: qwenPath, fileSizeBytes: 1024, llm: qwenLLM
        )
        let qwenEngine = try ServeEngine(loaded: qwenLoaded, context: .exact(64), noSpec: true, backend: .cpu)
        XCTAssertFalse(qwenEngine.session.supportsRewind)

        _ = try qwenEngine.generate(
            messages: [.system("bcd"), .user("ef")],
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        let qBranchMsgs: [LLMMessage] = [.system("bcd"), .user("kl")]
        let qBranch = try qwenEngine.generate(
            messages: qBranchMsgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertGreaterThan(qwenEngine.lastReusedPrefixTokens, 0)

        let freshQwen = try ServeEngine(loaded: qwenLoaded, context: .exact(64), noSpec: true, backend: .cpu)
        let refQBranch = try freshQwen.generate(
            messages: qBranchMsgs,
            maxTokens: 2, temperature: 0, seed: 42, extraStops: [], onChunk: { _ in true }
        )
        XCTAssertEqual(qBranch.text, refQBranch.text)

        // 3. Live context switching via ServeEngine.setContext
        // Exceeding the model's maxPositions (64) throws without corrupting the active session.
        XCTAssertThrowsError(try denseEngine.setContext(.exact(128), quiet: true, palette: Palette(enabled: false)))
        XCTAssertEqual(denseEngine.contextMode, "64")
        XCTAssertEqual(denseEngine.currentSnapshot().contextLength, 64)

        let updatedAuto = try denseEngine.setContext(.auto, quiet: true, palette: Palette(enabled: false))
        XCTAssertEqual(updatedAuto.context_mode, "auto")
        XCTAssertEqual(denseEngine.contextMode, "auto")
        XCTAssertEqual(updatedAuto.context_window, 64)

        let updatedMax = try denseEngine.setContext(.max, quiet: true, palette: Palette(enabled: false))
        XCTAssertEqual(updatedMax.context_mode, "max")
        XCTAssertEqual(denseEngine.contextMode, "max")
        XCTAssertEqual(updatedMax.context_window, 64)
    }
}
