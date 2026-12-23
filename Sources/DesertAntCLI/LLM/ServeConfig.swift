import ArgumentParser
import Foundation
import LLM

/// Default configuration and environment variable resolution for `da serve`.
///
/// Precedence from lowest to highest:
/// 1. Built-in defaults (`127.0.0.1`, port `11437`, backend `auto`)
/// 2. User config file (`~/.config/desertant/config.json`, under the `"serve"` object)
/// 3. Explicit `--env-file <path>` (only when passed on the command line; never auto-loaded from cwd)
/// 4. Process environment (`DESERTANT_*`)
/// 5. Explicit CLI flags on `da serve`
enum ServeConfig {
    static let defaultPort: UInt16 = 11437

    struct Layer: Sendable, Equatable {
        var model: String?
        var host: String?
        var port: UInt16?
        var context: LLMContextOption?
        var edition: LLMEditionPreference?
        var standard: Bool?
        var noSpec: Bool?
        var backend: LLMBackendPreference?
        var noHardwareCheck: Bool?
        var modelPath: String?
        var modelDir: String?
        var noUI: Bool?
        var open: Bool?
        var noOpen: Bool?
        var tailscale: Bool?
        var tailscaleHTTPS: Bool?
        var publicAccess: Bool?
        var keepWarm: Bool?
        var dir: String?
        var noDir: Bool?
        var readOnly: Bool?

        static let empty = Layer()
    }

    struct Resolved: Sendable, Equatable {
        var model: String?
        var host: String
        var port: UInt16
        var portExplicit: Bool = false
        var context: LLMContextOption?
        var edition: LLMEditionPreference?
        var noSpec: Bool
        var backend: LLMBackendPreference
        var noHardwareCheck: Bool
        var modelPath: String?
        var modelDir: String?
        var noUI: Bool
        var open: Bool
        var noOpen: Bool
        var tailscale: Bool
        var tailscaleHTTPS: Bool
        var publicAccess: Bool
        var keepWarm: Bool
        var dir: String?
        var noDir: Bool
        var readOnly: Bool
        var envOverrides: [String: String]
    }

    private struct FileDocument: Decodable {
        let serve: ServeSection?
    }

    private struct ServeSection: Decodable {
        let model: String?
        let host: String?
        let port: Int?
        let contextRaw: String?
        let contextInt: Int?
        let edition: String?
        let standard: Bool?
        let noSpec: Bool?
        let backend: String?
        let noHardwareCheck: Bool?
        let modelPath: String?
        let modelDir: String?
        let noUI: Bool?
        let open: Bool?
        let noOpen: Bool?
        let tailscale: Bool?
        let tailscaleHTTPS: Bool?
        let publicAccess: Bool?
        let keepWarm: Bool?
        let dir: String?
        let noDir: Bool?
        let readOnly: Bool?

        enum CodingKeys: String, CodingKey {
            case model, host, port, context, edition, standard, backend, open, tailscale, dir
            case noSpec, no_spec
            case noHardwareCheck, no_hardware_check
            case modelPath, model_path
            case modelDir, model_dir
            case noUI, noUi, no_ui
            case noOpen, no_open
            case tailscaleHttps, tailscaleHTTPS, tailscale_https
            case `public`, publicAccess, public_access
            case keepWarm, keep_warm
            case noDir, no_dir
            case readOnly, read_only
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            model = try c.decodeIfPresent(String.self, forKey: .model)
            host = try c.decodeIfPresent(String.self, forKey: .host)
            port = try c.decodeIfPresent(Int.self, forKey: .port)
            if let intVal = try? c.decodeIfPresent(Int.self, forKey: .context) {
                contextInt = intVal
                contextRaw = nil
            } else {
                contextInt = nil
                contextRaw = try c.decodeIfPresent(String.self, forKey: .context)
            }
            edition = try c.decodeIfPresent(String.self, forKey: .edition)
            standard = try c.decodeIfPresent(Bool.self, forKey: .standard)
            noSpec = try c.decodeIfPresent(Bool.self, forKey: .noSpec)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .no_spec))
            backend = try c.decodeIfPresent(String.self, forKey: .backend)
            noHardwareCheck = try c.decodeIfPresent(Bool.self, forKey: .noHardwareCheck)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .no_hardware_check))
            modelPath = try c.decodeIfPresent(String.self, forKey: .modelPath)
                ?? (try c.decodeIfPresent(String.self, forKey: .model_path))
            modelDir = try c.decodeIfPresent(String.self, forKey: .modelDir)
                ?? (try c.decodeIfPresent(String.self, forKey: .model_dir))
            noUI = try c.decodeIfPresent(Bool.self, forKey: .noUI)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .noUi))
                ?? (try c.decodeIfPresent(Bool.self, forKey: .no_ui))
            open = try c.decodeIfPresent(Bool.self, forKey: .open)
            noOpen = try c.decodeIfPresent(Bool.self, forKey: .noOpen)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .no_open))
            tailscale = try c.decodeIfPresent(Bool.self, forKey: .tailscale)
            tailscaleHTTPS = try c.decodeIfPresent(Bool.self, forKey: .tailscaleHttps)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .tailscaleHTTPS))
                ?? (try c.decodeIfPresent(Bool.self, forKey: .tailscale_https))
            publicAccess = try c.decodeIfPresent(Bool.self, forKey: .`public`)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .publicAccess))
                ?? (try c.decodeIfPresent(Bool.self, forKey: .public_access))
            keepWarm = try c.decodeIfPresent(Bool.self, forKey: .keepWarm)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .keep_warm))
            dir = try c.decodeIfPresent(String.self, forKey: .dir)
            noDir = try c.decodeIfPresent(Bool.self, forKey: .noDir)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .no_dir))
            readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly)
                ?? (try c.decodeIfPresent(Bool.self, forKey: .read_only))
        }
    }

    static var file: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("config.json")
    }

    /// Loads the `"serve"` section from `~/.config/desertant/config.json`.
    /// Returns `.empty` when the file does not exist; throws `RunError` when the file exists but is invalid.
    static func loadFile(at url: URL = file) throws -> Layer {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .empty
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw RunError("Could not read \(url.path): \(error.localizedDescription)")
        }
        let doc: FileDocument
        do {
            doc = try JSONDecoder().decode(FileDocument.self, from: data)
        } catch {
            throw RunError("Invalid configuration in \(url.path): \(error.localizedDescription)")
        }
        guard let section = doc.serve else {
            return .empty
        }
        return try validate(section, sourceLabel: url.path)
    }

    /// Loads a `.env` file explicitly requested with `--env-file`.
    static func loadEnvFile(path rawPath: String) throws -> [String: String] {
        let expanded = WorkspaceConfig.expandPath(rawPath)
        guard !expanded.isEmpty else {
            throw RunError("--env-file path cannot be empty.")
        }
        let url = URL(fileURLWithPath: expanded)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RunError("Env file not found: \(url.path)")
        }
        let contents: String
        do {
            contents = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw RunError("Could not read env file \(url.path): \(error.localizedDescription)")
        }
        return try parseEnvFile(contents, sourceLabel: url.path)
    }

    /// Parses standard `.env` lines (`KEY=VALUE`, optional `export `, quotes, and `#` comments).
    static func parseEnvFile(_ contents: String, sourceLabel: String = ".env") throws -> [String: String] {
        var result: [String: String] = [:]
        let lines = contents.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            var line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("export "), line.count > 7 {
                line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else {
                throw RunError("Invalid line \(idx + 1) in \(sourceLabel): expected KEY=VALUE.")
            }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                throw RunError("Invalid line \(idx + 1) in \(sourceLabel): empty key before '='.")
            }
            let rawVal = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            result[key] = parseEnvValue(rawVal)
        }
        return result
    }

    static func fromEnvironment(_ env: [String: String], sourceLabel: String = "environment") throws -> Layer {
        var layer = Layer.empty
        if let v = nonEmpty(env["DESERTANT_MODEL"]) { layer.model = v }
        if let v = nonEmpty(env["DESERTANT_HOST"]) { layer.host = v }
        if let raw = nonEmpty(env["DESERTANT_PORT"]) {
            guard let p = UInt16(raw), p > 0 else {
                throw RunError("Invalid DESERTANT_PORT in \(sourceLabel): '\(raw)'. Use a port between 1 and 65535.")
            }
            layer.port = p
        }
        if let raw = nonEmpty(env["DESERTANT_CONTEXT"]) {
            guard let c = LLMContextOption.parse(raw) else {
                throw RunError("Invalid DESERTANT_CONTEXT in \(sourceLabel): '\(raw)'. Use a size like 32k, 128k, 1m, max, auto, or an integer >= 64.")
            }
            layer.context = c
        }
        if let raw = nonEmpty(env["DESERTANT_EDITION"]) {
            guard let ed = LLMEditionPreference(argument: raw.lowercased()) else {
                throw RunError("Invalid DESERTANT_EDITION in \(sourceLabel): '\(raw)'. Use silver or standard.")
            }
            layer.edition = ed
        }
        if let raw = nonEmpty(env["DESERTANT_BACKEND"]) {
            guard let b = LLMBackendPreference(argument: raw.lowercased()) else {
                throw RunError("Invalid DESERTANT_BACKEND in \(sourceLabel): '\(raw)'. Use auto, gpu, metal, cuda, vulkan, or cpu.")
            }
            layer.backend = b
        }
        if let v = nonEmpty(env["DESERTANT_MODEL_PATH"]) { layer.modelPath = WorkspaceConfig.expandPath(v) }
        if let v = nonEmpty(env["DESERTANT_MODEL_DIR"]) { layer.modelDir = WorkspaceConfig.expandPath(v) }
        if let v = nonEmpty(env["DESERTANT_DIR"]) { layer.dir = v }

        layer.standard = try parseEnvBool(env["DESERTANT_STANDARD"], key: "DESERTANT_STANDARD", sourceLabel: sourceLabel)
        layer.noSpec = try parseEnvBool(env["DESERTANT_NO_SPEC"], key: "DESERTANT_NO_SPEC", sourceLabel: sourceLabel)
        layer.noHardwareCheck = try parseEnvBool(env["DESERTANT_NO_HARDWARE_CHECK"], key: "DESERTANT_NO_HARDWARE_CHECK", sourceLabel: sourceLabel)
        layer.noUI = try parseEnvBool(env["DESERTANT_NO_UI"], key: "DESERTANT_NO_UI", sourceLabel: sourceLabel)
        layer.open = try parseEnvBool(env["DESERTANT_OPEN"], key: "DESERTANT_OPEN", sourceLabel: sourceLabel)
        layer.noOpen = try parseEnvBool(env["DESERTANT_NO_OPEN"], key: "DESERTANT_NO_OPEN", sourceLabel: sourceLabel)
        layer.tailscale = try parseEnvBool(env["DESERTANT_TAILSCALE"], key: "DESERTANT_TAILSCALE", sourceLabel: sourceLabel)
        layer.tailscaleHTTPS = try parseEnvBool(env["DESERTANT_TAILSCALE_HTTPS"], key: "DESERTANT_TAILSCALE_HTTPS", sourceLabel: sourceLabel)
        layer.publicAccess = try parseEnvBool(env["DESERTANT_PUBLIC"], key: "DESERTANT_PUBLIC", sourceLabel: sourceLabel)
        layer.keepWarm = try parseEnvBool(env["DESERTANT_KEEP_WARM"], key: "DESERTANT_KEEP_WARM", sourceLabel: sourceLabel)
        layer.noDir = try parseEnvBool(env["DESERTANT_NO_DIR"], key: "DESERTANT_NO_DIR", sourceLabel: sourceLabel)
        layer.readOnly = try parseEnvBool(env["DESERTANT_READ_ONLY"], key: "DESERTANT_READ_ONLY", sourceLabel: sourceLabel)
        return layer
    }

    static func resolve(
        cli: Layer,
        configURL: URL = file,
        envFilePath: String? = nil,
        processEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Resolved {
        let fileLayer = try loadFile(at: configURL)
        let envFileDict = try envFilePath.map { try loadEnvFile(path: $0) } ?? [:]
        let envFileLayer = try fromEnvironment(envFileDict, sourceLabel: envFilePath ?? "--env-file")
        let processEnvLayer = try fromEnvironment(processEnvironment, sourceLabel: "environment")

        var merged = Resolved(
            model: nil,
            host: "127.0.0.1",
            port: defaultPort,
            portExplicit: false,
            context: nil,
            edition: nil,
            noSpec: false,
            backend: .auto,
            noHardwareCheck: false,
            modelPath: nil,
            modelDir: nil,
            noUI: false,
            open: false,
            noOpen: false,
            tailscale: false,
            tailscaleHTTPS: false,
            publicAccess: false,
            keepWarm: false,
            dir: nil,
            noDir: false,
            readOnly: false,
            envOverrides: envFileDict.merging(processEnvironment) { _, proc in proc }
        )

        for layer in [fileLayer, envFileLayer, processEnvLayer, cli] {
            apply(layer, onto: &merged)
        }
        return merged
    }

    private static func validate(_ section: ServeSection, sourceLabel: String) throws -> Layer {
        var layer = Layer.empty
        if let v = nonEmpty(section.model) { layer.model = v }
        if let v = nonEmpty(section.host) { layer.host = v }
        if let p = section.port {
            guard p >= 1 && p <= Int(UInt16.max) else {
                throw RunError("Invalid \"port\" in \(sourceLabel): \(p). Use a port between 1 and 65535.")
            }
            layer.port = UInt16(p)
        }
        if let c = section.contextInt {
            guard c >= LLMContextOption.minTokens && c <= LLMContextOption.maxTokens else {
                throw RunError("Invalid \"context\" in \(sourceLabel): \(c). Must be at least 64.")
            }
            layer.context = .exact(c)
        } else if let raw = nonEmpty(section.contextRaw) {
            guard let parsed = LLMContextOption.parse(raw) else {
                throw RunError("Invalid \"context\" in \(sourceLabel): '\(raw)'. Use a size like 32k, 128k, 1m, max, auto, or an integer >= 64.")
            }
            layer.context = parsed
        }
        if let rawEd = nonEmpty(section.edition) {
            guard let ed = LLMEditionPreference(argument: rawEd.lowercased()) else {
                throw RunError("Invalid \"edition\" in \(sourceLabel): '\(rawEd)'. Use silver or standard.")
            }
            layer.edition = ed
        }
        if let rawBack = nonEmpty(section.backend) {
            guard let b = LLMBackendPreference(argument: rawBack.lowercased()) else {
                throw RunError("Invalid \"backend\" in \(sourceLabel): '\(rawBack)'. Use auto, gpu, metal, cuda, vulkan, or cpu.")
            }
            layer.backend = b
        }
        if let v = nonEmpty(section.modelPath) { layer.modelPath = WorkspaceConfig.expandPath(v) }
        if let v = nonEmpty(section.modelDir) { layer.modelDir = WorkspaceConfig.expandPath(v) }
        if let v = nonEmpty(section.dir) { layer.dir = v }

        layer.standard = section.standard
        layer.noSpec = section.noSpec
        layer.noHardwareCheck = section.noHardwareCheck
        layer.noUI = section.noUI
        layer.open = section.open
        layer.noOpen = section.noOpen
        layer.tailscale = section.tailscale
        layer.tailscaleHTTPS = section.tailscaleHTTPS
        layer.publicAccess = section.publicAccess
        layer.keepWarm = section.keepWarm
        layer.noDir = section.noDir
        layer.readOnly = section.readOnly
        return layer
    }

    private static func apply(_ layer: Layer, onto target: inout Resolved) {
        if let v = layer.model { target.model = v }
        if let v = layer.host { target.host = v }
        if let v = layer.port {
            target.port = v
            target.portExplicit = true
        }
        if let v = layer.context { target.context = v }

        if let v = layer.edition {
            target.edition = v
        } else if let std = layer.standard {
            target.edition = std ? .standard : .silver
        }

        if let v = layer.noSpec { target.noSpec = v }
        if let v = layer.backend { target.backend = v }
        if let v = layer.noHardwareCheck { target.noHardwareCheck = v }
        if let v = layer.modelPath { target.modelPath = v }
        if let v = layer.modelDir { target.modelDir = v }

        // Handle mutually exclusive pairs across layers: a higher layer overrides a lower layer's opposite flag.
        if let v = layer.noUI {
            target.noUI = v
            if v && layer.open != true { target.open = false }
        }
        if let v = layer.open {
            target.open = v
            if v && layer.noOpen != true { target.noOpen = false }
            if v && layer.noUI != true { target.noUI = false }
        }
        if let v = layer.noOpen {
            target.noOpen = v
            if v && layer.open != true { target.open = false }
        }

        if let v = layer.tailscale { target.tailscale = v }
        if let v = layer.tailscaleHTTPS { target.tailscaleHTTPS = v }
        if let v = layer.publicAccess { target.publicAccess = v }
        if let v = layer.keepWarm { target.keepWarm = v }

        if let v = layer.dir {
            target.dir = v
            if layer.noDir != true { target.noDir = false }
        }
        if let v = layer.noDir {
            target.noDir = v
            if v && layer.dir == nil { target.dir = nil }
        }
        if let v = layer.readOnly { target.readOnly = v }
    }

    private static func parseEnvBool(_ raw: String?, key: String, sourceLabel: String) throws -> Bool? {
        guard let trimmed = nonEmpty(raw)?.lowercased() else { return nil }
        switch trimmed {
        case "1", "true", "yes", "on": return true
        case "0", "false", "no", "off": return false
        default:
            throw RunError("Invalid \(key) in \(sourceLabel): '\(trimmed)'. Use 1/true or 0/false.")
        }
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func parseEnvValue(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        if raw.hasPrefix("\""), raw.hasSuffix("\""), raw.count >= 2 {
            let inner = String(raw.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\r", with: "\r")
                .replacingOccurrences(of: "\\t", with: "\t")
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if raw.hasPrefix("'"), raw.hasSuffix("'"), raw.count >= 2 {
            return String(raw.dropFirst().dropLast())
        }
        if let range = raw.range(of: " #") ?? raw.range(of: "\t#") {
            return raw[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
        }
        return raw
    }
}
