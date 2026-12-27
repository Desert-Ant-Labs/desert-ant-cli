import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class ScoutRuntimeTests: XCTestCase {
    override func tearDown() {
        ScoutRuntime.shared.resetTestOverride()
        super.tearDown()
    }

    // MARK: - Memory & Policy Planning

    func testPlanUnifiedMemoryHeadroomTiers() {
        // 32GB unified Mac -> usable ~24GB (75%): 16GB model leaves 8GB headroom -> 32K Scout.
        let mac32 = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 32_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        let largeDecision = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "muse-glimmer-1.5",
                mainModelEstimatedBytes: 16_000_000_000,
                mainContextKVEstimateBytes: 600_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: mac32,
            env: [:]
        )
        XCTAssertEqual(largeDecision, .embedded(contextWindow: 32_768, backend: .auto))

        // 16GB unified Mac -> usable ~12GB: 8.5GB model leaves 3.5GB headroom -> 16K compact Scout.
        let mac16 = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 16_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        let compactDecision = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen3.5-9b",
                mainModelEstimatedBytes: 8_500_000_000,
                mainContextKVEstimateBytes: 300_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: mac16,
            env: [:]
        )
        XCTAssertEqual(compactDecision, .embedded(contextWindow: 16_384, backend: .auto))

        // 16GB unified Mac running a 12.4GB main model -> OS reserve protects against OOM/swap -> disabled.
        let tightDecision = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "inkling-2-mini",
                mainModelEstimatedBytes: 12_400_000_000,
                mainContextKVEstimateBytes: 600_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: mac16,
            env: [:]
        )
        XCTAssertFalse(tightDecision.isEmbedded)

        // 16GB unified Mac connected to a REMOTE da serve -> main model uses 0 local RAM -> full 32K Scout!
        let remoteDecision = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_700_000_000,
                mainContextKVEstimateBytes: 1_500_000_000,
                isRemoteMainModel: true,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: mac16,
            env: [:]
        )
        XCTAssertEqual(remoteDecision, .embedded(contextWindow: 32_768, backend: .auto))
    }

    func testPlanDiscreteGPUAndCPUFallback() {
        let gpu24 = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 64_000_000_000,
            unifiedMemory: false,
            gpuMemoryBytes: 24_000_000_000
        )
        let fitsGPU = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "muse-glimmer-1.5",
                mainModelEstimatedBytes: 16_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: gpu24,
            env: [:]
        )
        XCTAssertEqual(fitsGPU, .embedded(contextWindow: 32_768, backend: .auto))

        // Main model fills VRAM -> falls back to CPU Scout so GPU VRAM stays reserved.
        let gpu16Tight = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 32_000_000_000,
            unifiedMemory: false,
            gpuMemoryBytes: 16_000_000_000
        )
        let cpuFallback = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "muse-glimmer-1.5",
                mainModelEstimatedBytes: 15_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: gpu16Tight,
            env: [:]
        )
        XCTAssertEqual(cpuFallback, .embedded(contextWindow: 32_768, backend: .cpu))

        // Explicit --backend cpu on discrete GPU evaluates host RAM rather than VRAM.
        let explicitCPU = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "muse-glimmer-1.5",
                mainModelEstimatedBytes: 16_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false,
                preferredBackend: .cpu
            ),
            memory: gpu24,
            env: [:]
        )
        XCTAssertEqual(explicitCPU, .embedded(contextWindow: 32_768, backend: .cpu))

        // Tight VRAM + tight host RAM -> cleanly disabled.
        let tinyHost = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 8_000_000_000,
            unifiedMemory: false,
            gpuMemoryBytes: 8_000_000_000
        )
        let skipped = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen3.5-9b",
                mainModelEstimatedBytes: 7_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: tinyHost,
            env: [:]
        )
        XCTAssertFalse(skipped.isEmbedded)
    }

    func testPlanSafetyGuardsAndOverrides() {
        let plenty = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 96_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        // Private server child never loads Scout.
        XCTAssertFalse(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: true
            ),
            memory: plenty,
            env: [:]
        ).isEmbedded)

        // Explicit --no-scout preserves custom disable reason.
        let explicitOff = ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                explicitNoScout: true,
                explicitDisableReason: "turned off with /scout off",
                isPrivateServerProcess: false
            ),
            memory: plenty,
            env: [:]
        )
        XCTAssertEqual(explicitOff, .disabled(reason: "turned off with /scout off"))

        // DESERTANT_NO_SCOUT=1 disables Scout by default, but `/scout on` (overrideEnvNoScout) re-enables it.
        XCTAssertFalse(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: plenty,
            env: ["DESERTANT_NO_SCOUT": "1"]
        ).isEmbedded)
        XCTAssertEqual(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                overrideEnvNoScout: true,
                isPrivateServerProcess: false
            ),
            memory: plenty,
            env: ["DESERTANT_NO_SCOUT": "1"]
        ), .embedded(contextWindow: 32_768, backend: .auto))

        // Both helper and critic external -> pure externalHTTP.
        XCTAssertEqual(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false,
                externalHelperURL: "http://127.0.0.1:18438",
                externalCriticURL: "http://127.0.0.1:18438"
            ),
            memory: plenty,
            env: [:]
        ), .externalHTTP)

        // Setting ONLY DESERTANT_HELPER_URL keeps embedded Scout active for critic calls.
        XCTAssertEqual(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false,
                externalHelperURL: "http://127.0.0.1:18438"
            ),
            memory: plenty,
            env: [:]
        ), .embedded(contextWindow: 32_768, backend: .auto))

        // No workspace -> disabled.
        XCTAssertFalse(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "qwen4-35b-a3b",
                mainModelEstimatedBytes: 24_000_000_000,
                hasWorkspace: false,
                isPrivateServerProcess: false
            ),
            memory: plenty,
            env: [:]
        ).isEmbedded)

        // Scout never assists itself.
        XCTAssertFalse(ScoutRuntime.Plan.evaluate(
            options: ScoutRuntime.SessionOptions(
                mainModelID: "ant-scout",
                mainModelEstimatedBytes: 1_100_000_000,
                hasWorkspace: true,
                isPrivateServerProcess: false
            ),
            memory: plenty,
            env: [:]
        ).isEmbedded)
    }

    // MARK: - Local Weight Discovery & Directory Handling

    func testResolveLocalWeightsFromEnvDirectoryAndFallbackHome() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("scout-weights-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let scoutRoot = tmp.appendingPathComponent(".local/share/ant-scout", isDirectory: true)
        let antDir = scoutRoot.appendingPathComponent("ant", isDirectory: true)
        try FileManager.default.createDirectory(at: antDir, withIntermediateDirectories: true)
        let weightURL = antDir.appendingPathComponent("ant-scout.antk")
        let tokURL = scoutRoot.appendingPathComponent("tokenizer.json")
        try Data("fake".utf8).write(to: weightURL)
        try Data("{}".utf8).write(to: tokURL)

        // Explicit DESERTANT_SCOUT_PATH file resolves both weights and parent tokenizer.json.
        let fromFile = ScoutRuntime.resolveLocalWeights(
            modelDir: nil,
            env: ["DESERTANT_SCOUT_PATH": weightURL.path],
            homeDirectory: "/nonexistent-home-\(UUID().uuidString)"
        )
        XCTAssertEqual(fromFile?.weightPath, weightURL.path)
        XCTAssertEqual(fromFile?.tokenizerPath, tokURL.path)

        // Explicit DESERTANT_SCOUT_PATH directory resolves ant/ant-scout.antk + tokenizer.json safely.
        let fromDir = ScoutRuntime.resolveLocalWeights(
            modelDir: nil,
            env: ["DESERTANT_SCOUT_PATH": scoutRoot.path],
            homeDirectory: "/nonexistent-home-\(UUID().uuidString)"
        )
        XCTAssertEqual(fromDir?.weightPath, weightURL.path)
        XCTAssertEqual(fromDir?.tokenizerPath, tokURL.path)

        // LLMCatalog.findTokenizer finds parentDir/tokenizer.json before searching unrelated directories.
        let decoyDir = tmp.appendingPathComponent("decoy", isDirectory: true)
        try FileManager.default.createDirectory(at: decoyDir, withIntermediateDirectories: true)
        let decoyTok = decoyDir.appendingPathComponent("tokenizer.json")
        try Data("{\"decoy\":true}".utf8).write(to: decoyTok)
        let foundTok = LLMCatalog.findTokenizer(
            near: weightURL.path,
            entry: LLMCatalog.resolve("ant-scout"),
            searchDirs: [decoyDir.path]
        )
        XCTAssertEqual(foundTok, tokURL.path)
    }

    // MARK: - Activate Idempotency, Status Observer, & Status File Contract

    func testActivateIdempotencyAndStatusObserverCleanup() {
        let rt = ScoutRuntime()
        let plenty = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 96_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        final class SnapshotRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [ScoutRuntime.StatusSnapshot] = []
            func append(_ snap: ScoutRuntime.StatusSnapshot) { lock.withLock { items.append(snap) } }
            var count: Int { lock.withLock { items.count } }
        }
        let recorder = SnapshotRecorder()
        rt.setStatusObserver { snap in
            recorder.append(snap)
        }

        let opts = ScoutRuntime.SessionOptions(
            mainModelID: "qwen4-35b-a3b",
            mainModelEstimatedBytes: 24_000_000_000,
            hasWorkspace: true,
            isPrivateServerProcess: false,
            allowDownload: false
        )
        let d1 = rt.activate(options: opts, memory: plenty, env: ["DESERTANT_SCOUT_PATH": "/nonexistent/nope.antk"])
        XCTAssertEqual(d1, .embedded(contextWindow: 32_768, backend: .auto))
        XCTAssertEqual(recorder.count, 1)

        // Repeated identical activate() calls must be no-ops (no repeated observer fire or probe churn).
        _ = rt.activate(options: opts, memory: plenty, env: ["DESERTANT_SCOUT_PATH": "/nonexistent/nope.antk"])
        XCTAssertEqual(recorder.count, 1)

        // StatusSnapshot converts cleanly into ChatStatusFile.ScoutStatus JSON for Swarm.
        let wire = ChatStatusFile.ScoutStatus.from(rt.currentStatus)
        XCTAssertEqual(wire.mode, "embedded")
        XCTAssertEqual(wire.contextWindow, 32_768)
        XCTAssertFalse(wire.downloading)
        let encoded = try? JSONEncoder().encode(wire)
        XCTAssertNotNil(encoded)
        let decoded = encoded.flatMap { try? JSONDecoder().decode(ChatStatusFile.ScoutStatus.self, from: $0) }
        XCTAssertEqual(decoded, wire)

        // resetTestOverride() clears statusObserver so no callbacks fire afterward.
        rt.resetTestOverride()
        rt.disable(reason: "after reset")
        XCTAssertEqual(recorder.count, 1)
    }

    // MARK: - LocalHelperClient Embedded Routing & Critic Input Bounding

    func testLocalHelperClientRoutesDistillApplyAndCriticThroughEmbeddedScout() async {
        ScoutRuntime.shared.setTestOverride(
            decision: .embedded(contextWindow: 32_768, backend: .auto)
        ) { messages, _, _, _, _ in
            let sys = messages.first?.content ?? ""
            if sys.contains("tool output distiller") {
                return "<think>checking</think>\nERROR src/app.swift:42 missing return value"
            }
            if sys.contains("recover failed file edits") {
                return #"{"old_text": "let x = 1", "new_text": "let x = 2"}"#
            }
            return "PASS"
        }

        let cfg = LocalHelperClient.Config.fromEnvironment([:], embeddedScoutActive: true)
        XCTAssertTrue(cfg.useEmbeddedScout)
        XCTAssertTrue(cfg.useEmbeddedCritic)
        XCTAssertTrue(cfg.distillEnabled)
        XCTAssertTrue(cfg.applyEnabled)
        XCTAssertTrue(cfg.criticEnabled)

        // Hook 1: Distill
        let rawNoise = String(repeating: "ok line\n", count: 2_500) + "ERROR src/app.swift:42 missing return value\n"
        let distilled = await LocalHelperClient.distillToolOutput(
            taskContext: "Fix compile error in app.swift",
            toolName: "workspace_run",
            toolArgs: "swift build",
            rawOutput: rawNoise,
            config: cfg
        )
        XCTAssertEqual(distilled, "ERROR src/app.swift:42 missing return value")

        // Hook 2: Semantic edit recovery
        let anchors = await LocalHelperClient.applySemanticEdit(
            path: "app.swift",
            originalContent: "func f() {\n    let x = 1\n}\n",
            requestedEdit: "change x to 2",
            errorMessage: "old_text not found",
            config: cfg
        )
        XCTAssertEqual(anchors, [LocalHelperClient.SemanticEditAnchor(oldText: "let x = 1", newText: "let x = 2")])

        // Hook 3: Critic
        let critic = await LocalHelperClient.completeCritic(
            messages: [
                HarnessEngine.Message(role: "system", content: "Audit changes"),
                HarnessEngine.Message(role: "user", content: "Did everything pass?"),
            ],
            maxTokens: 128,
            temperature: 0.0,
            config: cfg
        )
        XCTAssertEqual(critic, "PASS")
        XCTAssertEqual(ScoutRuntime.shared.currentStatus.stats.calls, 3)
        XCTAssertEqual(ScoutRuntime.shared.currentStatus.stats.successes, 3)
        XCTAssertEqual(ScoutRuntime.shared.currentStatus.stats.failures, 0)
    }

    func testBoundCriticMessagesPreservesSystemAndTopInstructions() {
        let sys = HarnessEngine.Message(role: "system", content: "SYSTEM_RULES_MUST_SURVIVE")
        let hugeUser = HarnessEngine.Message(
            role: "user",
            content: "TOP_TASK_HEADER\n" + String(repeating: "middle noise line\n", count: 4_000) + "BOTTOM_TAIL_VALUE"
        )
        let bounded = LocalHelperClient.boundCriticMessages([sys, hugeUser], maxTotalBytes: 8_000)
        XCTAssertEqual(bounded.count, 2)
        XCTAssertEqual(bounded[0].content, "SYSTEM_RULES_MUST_SURVIVE")
        XCTAssertTrue(bounded[1].content.contains("TOP_TASK_HEADER"))
        XCTAssertTrue(bounded[1].content.contains("BOTTOM_TAIL_VALUE"))
        XCTAssertLessThanOrEqual(bounded[1].content.utf8.count, 8_500)
    }

    func testExternalURLAndDisableFlagsTakePrecedenceOverEmbeddedScout() {
        let external = LocalHelperClient.Config.fromEnvironment(
            ["DESERTANT_HELPER_URL": "http://127.0.0.1:18438"],
            embeddedScoutActive: true
        )
        XCTAssertEqual(external.helperURL, "http://127.0.0.1:18438")
        XCTAssertFalse(external.useEmbeddedScout)
        XCTAssertTrue(external.useEmbeddedCritic)
        XCTAssertTrue(external.distillEnabled)

        let noScout = LocalHelperClient.Config.fromEnvironment(
            ["DESERTANT_NO_SCOUT": "1"],
            embeddedScoutActive: true
        )
        XCTAssertFalse(noScout.useEmbeddedScout)
        XCTAssertFalse(noScout.useEmbeddedCritic)
        XCTAssertFalse(noScout.distillEnabled)
        XCTAssertFalse(noScout.applyEnabled)
        XCTAssertFalse(noScout.criticEnabled)
    }

    // MARK: - Init Prefetch, Offline, & Disk Guards

    func testShouldPrefetchInInitPolicyAndGuards() {
        let mac32 = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 32_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        let mac16 = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 16_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )

        // 32GB Mac + working folder + headroom + 10GB free disk + not cached -> prefetch in da init.
        XCTAssertTrue(ScoutRuntime.shouldPrefetchInInit(
            mainModelID: "muse-glimmer-1.5",
            mainModelEstimatedBytes: 16_000_000_000,
            hasWorkspace: true,
            isHarnessEnabled: true,
            memory: mac32,
            freeDiskBytes: 10_000_000_000,
            alreadyCached: false,
            env: [:]
        ))

        // No workspace -> skip.
        XCTAssertFalse(ScoutRuntime.shouldPrefetchInInit(
            mainModelID: "muse-glimmer-1.5",
            mainModelEstimatedBytes: 16_000_000_000,
            hasWorkspace: false,
            isHarnessEnabled: true,
            memory: mac32,
            freeDiskBytes: 10_000_000_000,
            alreadyCached: false,
            env: [:]
        ))

        // Already cached -> skip.
        XCTAssertFalse(ScoutRuntime.shouldPrefetchInInit(
            mainModelID: "muse-glimmer-1.5",
            mainModelEstimatedBytes: 16_000_000_000,
            hasWorkspace: true,
            isHarnessEnabled: true,
            memory: mac32,
            freeDiskBytes: 10_000_000_000,
            alreadyCached: true,
            env: [:]
        ))

        // Tight 16GB Mac with 12.4GB model -> no headroom -> skip.
        XCTAssertFalse(ScoutRuntime.shouldPrefetchInInit(
            mainModelID: "inkling-2-mini",
            mainModelEstimatedBytes: 12_400_000_000,
            hasWorkspace: true,
            isHarnessEnabled: true,
            memory: mac16,
            freeDiskBytes: 10_000_000_000,
            alreadyCached: false,
            env: [:]
        ))

        // Low disk (< 2GB free) -> skip.
        XCTAssertFalse(ScoutRuntime.shouldPrefetchInInit(
            mainModelID: "muse-glimmer-1.5",
            mainModelEstimatedBytes: 16_000_000_000,
            hasWorkspace: true,
            isHarnessEnabled: true,
            memory: mac32,
            freeDiskBytes: 1_500_000_000,
            alreadyCached: false,
            env: [:]
        ))

        // Offline / CI / DESERTANT_NO_SCOUT -> skip.
        for env in [
            ["DESERTANT_OFFLINE": "1"],
            ["HF_HUB_OFFLINE": "1"],
            ["CI": "true"],
            ["DESERTANT_NO_SCOUT": "1"],
        ] {
            XCTAssertFalse(ScoutRuntime.shouldPrefetchInInit(
                mainModelID: "muse-glimmer-1.5",
                mainModelEstimatedBytes: 16_000_000_000,
                hasWorkspace: true,
                isHarnessEnabled: true,
                memory: mac32,
                freeDiskBytes: 10_000_000_000,
                alreadyCached: false,
                env: env
            ))
        }
    }

    func testBackgroundPrefetchRespectsOfflineAndLowDiskGuards() {
        let rt = ScoutRuntime()
        let plenty = ScoutRuntime.SystemMemory(
            totalMemoryBytes: 96_000_000_000,
            unifiedMemory: true,
            gpuMemoryBytes: nil
        )
        let opts = ScoutRuntime.SessionOptions(
            mainModelID: "qwen4-35b-a3b",
            mainModelEstimatedBytes: 24_000_000_000,
            hasWorkspace: true,
            isPrivateServerProcess: false,
            allowDownload: true
        )
        // Use a temp dir with no cached weights by pointing DESERTANT_SCOUT_PATH away and checking offline guard.
        _ = rt.activate(options: opts, memory: plenty, env: ["DESERTANT_SCOUT_PATH": "/nonexistent/nope.antk"])
        if rt.currentStatus.weightPath == nil {
            XCTAssertFalse(rt.prefetchInBackgroundIfNeeded(env: ["DESERTANT_OFFLINE": "1"], freeDiskBytes: 50_000_000_000))
            XCTAssertFalse(rt.currentStatus.isDownloading)

            let rtLowDisk = ScoutRuntime()
            _ = rtLowDisk.activate(options: opts, memory: plenty, env: ["DESERTANT_SCOUT_PATH": "/nonexistent/nope.antk"])
            XCTAssertFalse(rtLowDisk.prefetchInBackgroundIfNeeded(env: [:], freeDiskBytes: 500_000_000))
            XCTAssertFalse(rtLowDisk.currentStatus.isDownloading)
        }
    }

    // MARK: - Stride Manifest, Lockfile, Catalog & Model Card Parity

    func testStrideManifestLockfileCatalogAndModelCardParity() throws {
        func isHex64(_ value: String) -> Bool {
            value.count == 64 && value.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // DesertAntCLITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root

        let manifestURL = repoRoot.appendingPathComponent("stride-manifest.json")
        let lockURL = repoRoot.appendingPathComponent("stride.lock.json")
        let cardURL = repoRoot.appendingPathComponent("docs/models/ant-scout.md")

        let diskManifest = try String(contentsOf: manifestURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(
            Embedded.strideManifest.trimmingCharacters(in: .whitespacesAndNewlines),
            diskManifest,
            "Embedded.strideManifest is out of sync with stride-manifest.json (run Tools/embed)"
        )

        let manifestJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(diskManifest.utf8)) as? [String: Any]
        )
        let lockJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try Data(contentsOf: lockURL)) as? [String: Any]
        )

        let strideVersion = try XCTUnwrap(manifestJSON["strideVersion"] as? String)
        let lockVersion = try XCTUnwrap(lockJSON["version"] as? String)
        let manifestABI = try XCTUnwrap(manifestJSON["abi"] as? Int)
        let lockABI = try XCTUnwrap(lockJSON["abi"] as? Int)
        XCTAssertEqual(strideVersion, lockVersion, "stride-manifest.json strideVersion must match stride.lock.json version")
        XCTAssertEqual(manifestABI, lockABI, "stride-manifest.json abi must match stride.lock.json abi")
        if let linkedVersion = StrideLibrary.version {
            XCTAssertEqual(linkedVersion, lockVersion, "Linked libantstride version must match stride.lock.json")
        }

        let artifacts = try XCTUnwrap(lockJSON["artifacts"] as? [String: [String: Any]])
        XCTAssertEqual(artifacts.count, 4, "stride.lock.json must pin all four release platforms")
        for (name, meta) in artifacts {
            let url = try XCTUnwrap(meta["url"] as? String, "Missing url for \(name)")
            let sha = try XCTUnwrap(meta["sha256"] as? String, "Missing sha256 for \(name)")
            let bytes = try XCTUnwrap(meta["bytes"] as? Int, "Missing bytes for \(name)")
            XCTAssertTrue(url.contains("/v\(lockVersion)/\(name)"), "Artifact URL mismatch for \(name): \(url)")
            XCTAssertTrue(isHex64(sha), "Invalid SHA-256 for \(name): \(sha)")
            XCTAssertGreaterThan(bytes, 0, "Invalid byte count for \(name)")
        }

        let models = try XCTUnwrap(manifestJSON["models"] as? [[String: Any]])
        let scout = try XCTUnwrap(models.first { ($0["id"] as? String) == "ant-scout" })
        XCTAssertEqual(scout["visibility"] as? String, "public")
        let weights = try XCTUnwrap(scout["weights"] as? [String: Any])
        let tokenizer = try XCTUnwrap(scout["tokenizer"] as? [String: Any])
        let tokenizerConfig = try XCTUnwrap(scout["tokenizerConfig"] as? [String: Any])
        let runtime = try XCTUnwrap(scout["runtime"] as? [String: Any])

        let repo = try XCTUnwrap(weights["repo"] as? String)
        let revision = try XCTUnwrap(weights["revision"] as? String)
        let file = try XCTUnwrap(weights["file"] as? String)
        let weightSHA = try XCTUnwrap(weights["sha256"] as? String)
        let weightBytes = try XCTUnwrap(weights["bytes"] as? Int)
        let tokFile = try XCTUnwrap(tokenizer["file"] as? String)
        let tokSHA = try XCTUnwrap(tokenizer["sha256"] as? String)
        let tokCfgSHA = try XCTUnwrap(tokenizerConfig["sha256"] as? String)
        let maxPositions = try XCTUnwrap(runtime["maxPositions"] as? Int)

        XCTAssertEqual(repo, "desert-ant-labs/ant-scout")
        XCTAssertTrue(revision.hasPrefix("v"), "Scout revision must be a semver tag: \(revision)")
        XCTAssertTrue(isHex64(weightSHA))
        XCTAssertTrue(isHex64(tokSHA))
        XCTAssertTrue(isHex64(tokCfgSHA))
        XCTAssertGreaterThan(weightBytes, 0)

        XCTAssertNil(
            LLMCatalog.all.first { $0.id == "ant-scout" },
            "ant-scout is a companion model and must stay out of primary chat model pickers"
        )
        let entry = try XCTUnwrap(
            LLMCatalog.companionModels.first { $0.id == "ant-scout" },
            "LLMCatalog.companionModels must load ant-scout from Embedded.strideManifest"
        )
        XCTAssertEqual(LLMCatalog.resolve("ant-scout")?.id, "ant-scout")
        XCTAssertEqual(LLMCatalog.resolve("scout")?.id, "ant-scout")
        let desc = try XCTUnwrap(entry.descriptor)
        XCTAssertEqual(desc.repo, repo)
        XCTAssertEqual(desc.revision, revision)
        XCTAssertEqual(desc.file, file)
        XCTAssertEqual(desc.sha256, weightSHA)
        XCTAssertEqual(desc.tokenizerFile, tokFile)
        XCTAssertEqual(desc.approximateBytes, UInt64(weightBytes))
        XCTAssertEqual(desc.maxPositions, maxPositions)

        let card = try String(contentsOf: cardURL, encoding: .utf8)
        XCTAssertTrue(card.contains(revision), "docs/models/ant-scout.md must reference revision \(revision)")
        XCTAssertTrue(card.contains(weightSHA), "docs/models/ant-scout.md must match weights.sha256")
        XCTAssertTrue(card.contains(tokSHA), "docs/models/ant-scout.md must match tokenizer.sha256")
        XCTAssertTrue(card.contains(tokCfgSHA), "docs/models/ant-scout.md must match tokenizerConfig.sha256")
    }
}
