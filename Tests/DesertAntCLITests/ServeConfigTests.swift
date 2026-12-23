import XCTest
@testable import DesertAntCLI

final class ServeConfigTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-serve-config-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testMissingConfigReturnsBuiltInDefaults() throws {
        let dir = try makeTempDir()
        let missing = dir.appendingPathComponent("config.json")
        let resolved = try ServeConfig.resolve(
            cli: .empty,
            configURL: missing,
            envFilePath: nil,
            processEnvironment: [:]
        )
        XCTAssertNil(resolved.model)
        XCTAssertEqual(resolved.host, "127.0.0.1")
        XCTAssertEqual(resolved.port, 11437)
        XCTAssertFalse(resolved.portExplicit)
        XCTAssertEqual(resolved.backend, .auto)
        XCTAssertFalse(resolved.tailscaleHTTPS)
        XCTAssertFalse(resolved.noOpen)
        XCTAssertFalse(resolved.readOnly)
    }

    func testConfigFileSupportsCamelCaseAndSnakeCase() throws {
        let dir = try makeTempDir()
        let configURL = dir.appendingPathComponent("config.json")
        let json = """
        {
          "serve": {
            "model": "qwen4-35b-a3b",
            "host": "127.0.0.1",
            "port": 9090,
            "context": 32768,
            "edition": "standard",
            "backend": "metal",
            "tailscaleHttps": true,
            "no_open": true,
            "read_only": true,
            "dir": "~/Notes"
          }
        }
        """
        try Data(json.utf8).write(to: configURL)

        let resolved = try ServeConfig.resolve(
            cli: .empty,
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: [:]
        )
        XCTAssertEqual(resolved.model, "qwen4-35b-a3b")
        XCTAssertEqual(resolved.port, 9090)
        XCTAssertTrue(resolved.portExplicit)
        XCTAssertEqual(resolved.context, .exact(32768))
        XCTAssertEqual(resolved.edition, .standard)
        XCTAssertEqual(resolved.backend, .metal)
        XCTAssertTrue(resolved.tailscaleHTTPS)
        XCTAssertTrue(resolved.noOpen)
        XCTAssertTrue(resolved.readOnly)
        XCTAssertEqual(resolved.dir, "~/Notes")
    }

    func testPrecedenceConfigEnvFileProcessEnvCLI() throws {
        let dir = try makeTempDir()
        let configURL = dir.appendingPathComponent("config.json")
        let envFileURL = dir.appendingPathComponent("serve.env")

        try Data("""
        {
          "serve": {
            "model": "from-config",
            "port": 8081,
            "context": 8192,
            "noOpen": true,
            "tailscaleHttps": true,
            "dir": "/tmp/from-config"
          }
        }
        """.utf8).write(to: configURL)

        try """
        # Comment line
        export DESERTANT_MODEL="from-env-file"
        DESERTANT_PORT=8082
        DESERTANT_CONTEXT=16384 # inline comment
        DESERTANT_ALLOWED_HOSTS='myhost.local'
        """.write(to: envFileURL, atomically: true, encoding: .utf8)

        let procEnv = [
            "DESERTANT_PORT": "8083",
            "DESERTANT_TAILSCALE_HTTPS": "0",
        ]

        var cli = ServeConfig.Layer.empty
        cli.model = "from-cli"
        cli.open = true
        cli.noDir = true

        let resolved = try ServeConfig.resolve(
            cli: cli,
            configURL: configURL,
            envFilePath: envFileURL.path,
            processEnvironment: procEnv
        )

        XCTAssertEqual(resolved.model, "from-cli")
        XCTAssertEqual(resolved.port, 8083)
        XCTAssertTrue(resolved.portExplicit)
        XCTAssertEqual(resolved.context, .exact(16384))
        XCTAssertFalse(resolved.tailscaleHTTPS)
        XCTAssertTrue(resolved.open)
        XCTAssertFalse(resolved.noOpen, "CLI --open should override lower-layer noOpen")
        XCTAssertTrue(resolved.noDir)
        XCTAssertNil(resolved.dir, "CLI --no-dir should clear lower-layer dir")
        XCTAssertEqual(resolved.envOverrides["DESERTANT_ALLOWED_HOSTS"], "myhost.local")
    }

    func testInvalidConfigThrowsRunError() throws {
        let dir = try makeTempDir()
        let configURL = dir.appendingPathComponent("config.json")
        try Data(#"{ "serve": { "port": 99999 } }"#.utf8).write(to: configURL)
        XCTAssertThrowsError(try ServeConfig.loadFile(at: configURL)) { error in
            XCTAssertTrue("\(error)".contains("port"), "\(error)")
        }

        try Data(#"{ "serve": { "edition": "ultra" } }"#.utf8).write(to: configURL)
        XCTAssertThrowsError(try ServeConfig.loadFile(at: configURL)) { error in
            XCTAssertTrue("\(error)".contains("edition"), "\(error)")
        }
    }

    func testParseEnvFileHandlesQuotesAndRejectsMalformedLines() throws {
        let parsed = try ServeConfig.parseEnvFile("""
        # header
        DESERTANT_MODEL="qwen3.5-4b"
        DESERTANT_DIR='~/My Notes'
        export DESERTANT_NO_OPEN=true
        """)
        XCTAssertEqual(parsed["DESERTANT_MODEL"], "qwen3.5-4b")
        XCTAssertEqual(parsed["DESERTANT_DIR"], "~/My Notes")
        XCTAssertEqual(parsed["DESERTANT_NO_OPEN"], "true")

        XCTAssertThrowsError(try ServeConfig.parseEnvFile("NOT_A_VALID_LINE"))
    }

    func testContextShorthandsInConfigAndEnvironment() throws {
        let dir = try makeTempDir()
        let configURL = dir.appendingPathComponent("config.json")
        try Data(#"{ "serve": { "context": "128k" } }"#.utf8).write(to: configURL)

        let fromFile = try ServeConfig.resolve(
            cli: .empty,
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: [:]
        )
        XCTAssertEqual(fromFile.context, .exact(131_072))

        let fromEnv = try ServeConfig.resolve(
            cli: .empty,
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: ["DESERTANT_CONTEXT": "1m"]
        )
        XCTAssertEqual(fromEnv.context, .exact(1_048_576))

        let fromEnvMax = try ServeConfig.resolve(
            cli: .empty,
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: ["DESERTANT_CONTEXT": "max"]
        )
        XCTAssertEqual(fromEnvMax.context, .max)

        var cliAuto = ServeConfig.Layer.empty
        cliAuto.context = .auto
        let overrideAuto = try ServeConfig.resolve(
            cli: cliAuto,
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: ["DESERTANT_CONTEXT": "1m"]
        )
        XCTAssertEqual(overrideAuto.context, .auto)
    }

    func testServeDirectRespectsConfigFileAndEnvironmentPrecedence() throws {
        let dir = try makeTempDir()
        let configURL = dir.appendingPathComponent("config.json")
        try Data("""
        {
          "serve": {
            "host": "127.0.0.2",
            "port": 11501,
            "backend": "cpu"
          }
        }
        """.utf8).write(to: configURL)

        let cmd = try Serve.direct(model: "qwen4-35b-a3b", open: true, global: GlobalOptions.parse([]))
        XCTAssertNil(cmd.host)
        XCTAssertNil(cmd.port)
        XCTAssertNil(cmd.backend)

        let fromConfig = try ServeConfig.resolve(
            cli: cmd.makeCLILayer(),
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: [:]
        )
        XCTAssertEqual(fromConfig.model, "qwen4-35b-a3b")
        XCTAssertEqual(fromConfig.host, "127.0.0.2")
        XCTAssertEqual(fromConfig.port, 11501)
        XCTAssertTrue(fromConfig.portExplicit)
        XCTAssertEqual(fromConfig.backend, .cpu)
        XCTAssertTrue(fromConfig.open)

        let fromEnv = try ServeConfig.resolve(
            cli: cmd.makeCLILayer(),
            configURL: configURL,
            envFilePath: nil,
            processEnvironment: [
                "DESERTANT_HOST": "localhost",
                "DESERTANT_PORT": "11502",
                "DESERTANT_BACKEND": "metal",
            ]
        )
        XCTAssertEqual(fromEnv.host, "localhost")
        XCTAssertEqual(fromEnv.port, 11502)
        XCTAssertTrue(fromEnv.portExplicit)
        XCTAssertEqual(fromEnv.backend, .metal)
    }
}
