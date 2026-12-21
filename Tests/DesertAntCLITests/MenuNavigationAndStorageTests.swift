import XCTest
@testable import DesertAntCLI

final class MenuNavigationAndStorageTests: XCTestCase {
    // MARK: - Arrow-Key Menu Navigation

    func testDecodeKeyEventArrowsAndBackNavigation() {
        // CSI arrows
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x5B, 0x41], allowBack: false), .up)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x5B, 0x42], allowBack: false), .down)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x5B, 0x43], allowBack: false), .enter)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x5B, 0x44], allowBack: false), .other)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x5B, 0x44], allowBack: true), .back)

        // SS3 arrows (application cursor mode)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x4F, 0x43], allowBack: true), .enter)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B, 0x4F, 0x44], allowBack: true), .back)

        // Bare Escape backs out on sub-menus and cancels on root menus
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B], allowBack: true), .back)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x1B], allowBack: false), .cancel)

        // Backspace and h/l vim keys
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x7F], allowBack: true), .back)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x7F], allowBack: false), .other)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x68], allowBack: true), .back)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x6C], allowBack: true), .enter)

        // q and Ctrl-C always cancel / interrupt even when allowBack is true
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x71], allowBack: true), .cancel)
        XCTAssertEqual(TerminalPrompt.decodeKeyEvent(bytes: [0x03], allowBack: true), .interrupt)
    }

    func testFormatMenuLinesShowsBackHintOnlyWhenAllowed() {
        let choices = [
            PromptChoice(value: "a", title: "Local"),
            PromptChoice(value: "b", title: "Tailnet"),
        ]
        let rootLines = TerminalPrompt.formatMenuLines(
            title: "Serve Web Chat on:",
            hint: nil,
            choices: choices,
            selected: 0,
            allowBack: false,
            palette: Palette(enabled: false)
        )
        XCTAssertFalse(rootLines.joined(separator: "\n").contains("← back"))
        XCTAssertTrue(rootLines.joined(separator: "\n").contains("→/enter select"))

        let subLines = TerminalPrompt.formatMenuLines(
            title: "Serve Web Chat on:",
            hint: nil,
            choices: choices,
            selected: 0,
            allowBack: true,
            palette: Palette(enabled: false)
        )
        XCTAssertTrue(subLines.joined(separator: "\n").contains("← back"))
        XCTAssertTrue(subLines.joined(separator: "\n").contains("→/enter select"))
    }

    // MARK: - Model Cache Config & Storage Picker

    func testNormalizeCacheRootStripsTrailingModelsFolderAndSlashes() {
        XCTAssertEqual(
            ModelCacheConfig.normalizeCacheRoot("/Volumes/SSD/desert-ant-models/"),
            "/Volumes/SSD"
        )
        XCTAssertEqual(
            ModelCacheConfig.normalizeCacheRoot("/Volumes/SSD/my-models/"),
            "/Volumes/SSD/my-models"
        )
        XCTAssertEqual(
            ModelCacheConfig.normalizeCacheRoot("  ~/Models/desert-ant-models  "),
            URL(fileURLWithPath: userHomeDirectory()).appendingPathComponent("Models").path
        )
    }

    func testModelCacheConfigSaveLoadAndPrecedence() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-cache-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let configURL = tmp.appendingPathComponent("cache.json")
        let storageDir = tmp.appendingPathComponent("external-ssd", isDirectory: true)

        // Initially unset -> default source
        XCTAssertNil(ModelCacheConfig.load(from: configURL))
        XCTAssertEqual(CacheLocation.source(env: [:], configURL: configURL), .default)
        XCTAssertNil(CacheLocation.cacheRootOverride(env: [:], configURL: configURL))

        // Save custom folder (even when passing .../desert-ant-models)
        let saved = try ModelCacheConfig.save(
            cacheRoot: storageDir.appendingPathComponent("desert-ant-models").path,
            to: configURL
        )
        XCTAssertEqual(saved, storageDir.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageDir.appendingPathComponent("desert-ant-models").path))
        XCTAssertEqual(CacheLocation.source(env: [:], configURL: configURL), .saved)
        XCTAssertEqual(CacheLocation.cacheRootOverride(env: [:], configURL: configURL), storageDir.path)

        // DAL_CACHE_DIR env var takes precedence over saved config
        let envDir = tmp.appendingPathComponent("env-override").path
        XCTAssertEqual(CacheLocation.source(env: ["DAL_CACHE_DIR": envDir], configURL: configURL), .environment)
        XCTAssertEqual(CacheLocation.cacheRootOverride(env: ["DAL_CACHE_DIR": envDir], configURL: configURL), envDir)

        // Resetting to default preserves an explicit default record (so init won't re-prompt)
        try ModelCacheConfig.saveDefault(to: configURL)
        let loadedDefault = try XCTUnwrap(ModelCacheConfig.load(from: configURL))
        XCTAssertNil(loadedDefault.path)
        XCTAssertEqual(CacheLocation.source(env: [:], configURL: configURL), .default)
        XCTAssertNil(CacheLocation.cacheRootOverride(env: [:], configURL: configURL))
    }

    func testUnmountedVolumeDetectionAndValidation() {
        #if os(macOS)
        let missing = "/Volumes/DAL-Definitely-Not-Mounted-\(UUID().uuidString)"
        XCTAssertEqual(CacheLocation.unmountedVolumePath(for: "\(missing)/desert-ant-models"), missing)
        XCTAssertThrowsError(try ModelCacheConfig.validateDirectoryForStorage(missing)) { error in
            XCTAssertTrue(String(describing: error).contains("not mounted"), "Unexpected error: \(error)")
        }
        #endif
    }

    func testStoragePickerChoicesHighlightActiveVolumeAndIncludeCustom() {
        let ssd = StorageVolume(
            name: "FastSSD",
            mountPath: "/Volumes/FastSSD",
            cacheRoot: "/Volumes/FastSSD",
            modelsPath: "/Volumes/FastSSD/desert-ant-models",
            freeBytes: 1_500_000_000_000,
            totalBytes: 2_000_000_000_000,
            existingCacheBytes: 4_000_000_000
        )

        // Default active
        let planDefault = ModelStoragePicker.buildChoices(
            volumes: [ssd],
            savedPath: nil,
            defaultRoot: "/Users/test/Library/Caches/desert-ant-models",
            defaultFreeBytes: 120_000_000_000,
            defaultExistingBytes: 0
        )
        XCTAssertEqual(planDefault.defaultIndex, 0)
        XCTAssertEqual(planDefault.choices.count, 3)
        XCTAssertEqual(planDefault.choices[0].badge, "current")
        XCTAssertEqual(planDefault.choices[1].title, "FastSSD")
        XCTAssertEqual(planDefault.choices[1].badge, "external")
        XCTAssertTrue(planDefault.choices[1].subtitle?.contains("4GB cached") == true)
        XCTAssertEqual(planDefault.choices[2].title, "Custom folder")

        // External SSD active
        let planSSD = ModelStoragePicker.buildChoices(
            volumes: [ssd],
            savedPath: "/Volumes/FastSSD",
            defaultRoot: "/Users/test/Library/Caches/desert-ant-models",
            defaultFreeBytes: 120_000_000_000,
            defaultExistingBytes: 0
        )
        XCTAssertEqual(planSSD.defaultIndex, 1)
        XCTAssertEqual(planSSD.choices[0].badge, "default")
        XCTAssertEqual(planSSD.choices[1].badge, "current")

        // Saved custom folder active
        let planCustom = ModelStoragePicker.buildChoices(
            volumes: [ssd],
            savedPath: "/tmp/my-custom-models",
            defaultRoot: "/Users/test/Library/Caches/desert-ant-models",
            defaultFreeBytes: 120_000_000_000,
            defaultExistingBytes: 0
        )
        XCTAssertEqual(planCustom.choices.count, 4)
        XCTAssertEqual(planCustom.defaultIndex, 2)
        XCTAssertEqual(planCustom.choices[2].title, "Saved custom folder")
    }

    func testCacheLocationCommandParsingValidation() throws {
        let locDefault = try XCTUnwrap(DesertAnt.parseAsRoot(["cache", "location", "--default"]) as? Cache)
        XCTAssertTrue(locDefault.wantsLocation)
        XCTAssertTrue(locDefault.default)

        let locPath = try XCTUnwrap(DesertAnt.parseAsRoot(["cache", "set", "/tmp/models"]) as? Cache)
        XCTAssertTrue(locPath.wantsLocation)
        XCTAssertEqual(locPath.directory, "/tmp/models")

        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["cache", "location", "/tmp/models", "--default"]))
        XCTAssertThrowsError(try DesertAnt.parseAsRoot(["cache", "--default"]))
    }

    func testResetCollectsCacheConfigFile() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-reset-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cacheConfig = tmp.appendingPathComponent("cache.json")
        try ModelCacheConfig.saveDefault(to: cacheConfig)

        let targets = Reset.collectTargets(
            keepModels: true,
            includeGlobalSkills: false,
            apiKeyFile: tmp.appendingPathComponent("missing-api-key"),
            updateCacheFile: tmp.appendingPathComponent("missing-update"),
            onboardingFile: tmp.appendingPathComponent("missing-onboarding"),
            workspaceConfigFile: tmp.appendingPathComponent("missing-workspace"),
            cacheConfigFile: cacheConfig,
            modelCacheRoot: tmp.appendingPathComponent("missing-cache").path,
            skillPaths: []
        )
        XCTAssertEqual(targets.map(\.kind), [.cacheConfig])
    }

    // MARK: - Same-Machine Tailscale Local Client Detection

    func testIsLocalClientAllowsSameMachineOverTailscaleAndBlocksRemote() throws {
        let localIPs: Set<String> = ["127.0.0.1", "::1", "100.64.0.10", "fd7a:115c:a1e0::10"]

        // Direct loopback
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "127.0.0.1",
            headers: [:],
            trustForwardedForFromLoopback: false,
            localIPs: localIPs
        ))
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "::ffff:127.0.0.1",
            headers: [:],
            trustForwardedForFromLoopback: false,
            localIPs: localIPs
        ))

        // Direct same-machine connection to its own Tailscale IPv4 or IPv6
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "100.64.0.10",
            headers: [:],
            trustForwardedForFromLoopback: false,
            localIPs: localIPs
        ))
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "fd7a:115c:a1e0::10",
            headers: [:],
            trustForwardedForFromLoopback: false,
            localIPs: localIPs
        ))

        // Remote Tailscale device connecting directly to --tailscale HTTP
        XCTAssertFalse(ServeRequestGuard.isLocalClient(
            peerIP: "100.64.0.99",
            headers: ["x-forwarded-for": "127.0.0.1"],
            trustForwardedForFromLoopback: false,
            localIPs: localIPs
        ))

        // Local tailscale serve HTTPS proxy: same machine via X-Forwarded-For
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "127.0.0.1",
            headers: ["x-forwarded-for": "100.64.0.10"],
            trustForwardedForFromLoopback: true,
            localIPs: localIPs
        ))
        XCTAssertTrue(ServeRequestGuard.isLocalClient(
            peerIP: "::1",
            headers: ["x-forwarded-for": "fd7a:115c:a1e0::10"],
            trustForwardedForFromLoopback: true,
            localIPs: localIPs
        ))

        // Local tailscale serve HTTPS proxy: remote device (even if spoofing X-Forwarded-For prefix!)
        XCTAssertFalse(ServeRequestGuard.isLocalClient(
            peerIP: "127.0.0.1",
            headers: ["x-forwarded-for": "100.64.0.99"],
            trustForwardedForFromLoopback: true,
            localIPs: localIPs
        ))
        XCTAssertFalse(ServeRequestGuard.isLocalClient(
            peerIP: "127.0.0.1",
            headers: ["x-forwarded-for": "127.0.0.1, 100.64.0.99"],
            trustForwardedForFromLoopback: true,
            localIPs: localIPs
        ))

        // Tailscale HTTPS same-account owner identity (`Tailscale-User-Login` injected by local `tailscale serve`).
        XCTAssertTrue(ServeRequestGuard.isTailscaleOwner(
            peerIP: "127.0.0.1",
            headers: ["tailscale-user-login": "paul@example.com"],
            trustTailscaleProxy: true,
            ownerLogin: "paul@example.com"
        ))
        // Case-insensitive match over IPv6 loopback.
        XCTAssertTrue(ServeRequestGuard.isTailscaleOwner(
            peerIP: "::1",
            headers: ["tailscale-user-login": "Paul@Example.com"],
            trustTailscaleProxy: true,
            ownerLogin: "paul@example.com"
        ))
        // Different Tailscale user on a shared tailnet stays restricted.
        XCTAssertFalse(ServeRequestGuard.isTailscaleOwner(
            peerIP: "127.0.0.1",
            headers: ["tailscale-user-login": "teammate@example.com"],
            trustTailscaleProxy: true,
            ownerLogin: "paul@example.com"
        ))
        // Header spoofing rejected when NOT running behind local `tailscale serve` HTTPS proxy.
        XCTAssertFalse(ServeRequestGuard.isTailscaleOwner(
            peerIP: "127.0.0.1",
            headers: ["tailscale-user-login": "paul@example.com"],
            trustTailscaleProxy: false,
            ownerLogin: "paul@example.com"
        ))
        // Header spoofing rejected from any non-loopback TCP peer.
        XCTAssertFalse(ServeRequestGuard.isTailscaleOwner(
            peerIP: "100.64.0.99",
            headers: ["tailscale-user-login": "paul@example.com"],
            trustTailscaleProxy: true,
            ownerLogin: "paul@example.com"
        ))

        // Tailscale status JSON extracts ownerLogin from Self.UserID -> User[id].LoginName.
        let statusJSON = Data("""
        {
          "BackendState": "Running",
          "TailscaleIPs": ["100.64.0.10"],
          "Self": {
            "HostName": "pv-mini",
            "DNSName": "pv-mini.tailnet.ts.net.",
            "TailscaleIPs": ["100.64.0.10"],
            "UserID": 42
          },
          "User": {
            "42": { "LoginName": "Paul@Example.com" }
          }
        }
        """.utf8)
        let parsedNode = try TailscaleSupport.parseStatusJSON(statusJSON)
        XCTAssertEqual(parsedNode.ownerLogin, "paul@example.com")

        // Default single-user Tailscale gate blocks non-owner users unless --public is set.
        XCTAssertEqual(
            ServeRequestGuard.checkTailscaleAccess(restrictToOwner: true, isLocalClient: true, isTailscaleOwner: false),
            .allow
        )
        XCTAssertEqual(
            ServeRequestGuard.checkTailscaleAccess(restrictToOwner: true, isLocalClient: false, isTailscaleOwner: true),
            .allow
        )
        if case .forbidden(let msg) = ServeRequestGuard.checkTailscaleAccess(restrictToOwner: true, isLocalClient: false, isTailscaleOwner: false) {
            XCTAssertTrue(msg.contains("--public"))
        } else {
            XCTFail("Expected non-owner Tailscale client to be rejected when --public is not set")
        }
        XCTAssertEqual(
            ServeRequestGuard.checkTailscaleAccess(restrictToOwner: false, isLocalClient: false, isTailscaleOwner: false),
            .allow
        )
    }
}
