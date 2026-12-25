import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Registry and auto-discovery for running `da serve` instances on this machine
/// (loopback, LAN, or Tailscale) so multiple `da chat` sessions can share one loaded model.
enum ServeDiscovery {
    struct ServerRecord: Codable, Equatable, Sendable {
        var schemaVersion: Int = 1
        let pid: Int
        let url: String
        let directURL: String
        let bindHost: String
        let port: UInt16
        let model: String
        let edition: String
        let contextWindow: Int
        let startedAt: String

        enum CodingKeys: String, CodingKey {
            case schemaVersion, pid, url, directURL, bindHost, port, model, edition, contextWindow, startedAt
        }

        init(
            schemaVersion: Int = 1,
            pid: Int,
            url: String,
            directURL: String,
            bindHost: String,
            port: UInt16,
            model: String,
            edition: String,
            contextWindow: Int,
            startedAt: String
        ) {
            self.schemaVersion = schemaVersion
            self.pid = pid
            self.url = url
            self.directURL = directURL
            self.bindHost = bindHost
            self.port = port
            self.model = model
            self.edition = edition
            self.contextWindow = contextWindow
            self.startedAt = startedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
            self.pid = try c.decode(Int.self, forKey: .pid)
            self.url = try c.decode(String.self, forKey: .url)
            self.directURL = try c.decode(String.self, forKey: .directURL)
            self.bindHost = try c.decode(String.self, forKey: .bindHost)
            self.port = try c.decode(UInt16.self, forKey: .port)
            self.model = try c.decode(String.self, forKey: .model)
            self.edition = try c.decode(String.self, forKey: .edition)
            self.contextWindow = try c.decode(Int.self, forKey: .contextWindow)
            self.startedAt = try c.decode(String.self, forKey: .startedAt)
        }
    }

    struct HealthResponse: Decodable, Equatable, Sendable {
        struct LoadingInfo: Decodable, Equatable, Sendable {
            let model: String
            let displayName: String
            let elapsedMs: Int

            private enum CodingKeys: String, CodingKey {
                case model
                case displayName = "display_name"
                case elapsedMs = "elapsed_ms"
            }
        }

        struct WarmingInfo: Decodable, Equatable, Sendable {
            let model: String
            let displayName: String
            let bytesWarmed: UInt64
            let bytesTotal: UInt64
            let percent: Int
            let elapsedMs: Int

            private enum CodingKeys: String, CodingKey {
                case model
                case displayName = "display_name"
                case bytesWarmed = "bytes_warmed"
                case bytesTotal = "bytes_total"
                case percent
                case elapsedMs = "elapsed_ms"
            }
        }

        let status: String
        let model: String
        let edition: String
        let backend: String
        let contextWindow: Int
        let maxContextWindow: Int?
        let contextNote: String?
        let contextMode: String?
        let warmed: Bool?
        let phase: String?
        let weightBytes: UInt64?
        let loading: LoadingInfo?
        let warming: WarmingInfo?
        /// Nil on servers from before 1.4, which only take a plain tool choice.
        let supportsAllowedTools: Bool?

        /// True only when the server is actively loading/swapping weights, running its
        /// initial background warm-up, or warming GPU memory on its first cold turn.
        var isLoadingModel: Bool {
            if let phase, !phase.isEmpty {
                return phase == "loading_model" || phase == "warming_model"
            }
            return loading != nil || warming != nil
        }

        /// Normalized edition slug (`"silver"` or `"standard"`) parsed from `/health`'s `edition` string.
        var editionSlug: String {
            edition.lowercased().contains("standard") ? "standard" : "silver"
        }

        /// True when `/health` reports the requested model ID and edition slug.
        func matches(modelID: String, editionSlug targetEdition: String) -> Bool {
            model == modelID && editionSlug == targetEdition.lowercased()
        }

        private enum CodingKeys: String, CodingKey {
            case status, model, edition, backend, warmed, phase, loading, warming
            case contextWindow = "context_window"
            case maxContextWindow = "max_context_window"
            case contextNote = "context_note"
            case contextMode = "context_mode"
            case weightBytes = "weight_bytes"
            case supportsAllowedTools = "supports_allowed_tools"
        }
    }

    struct LiveServer: Equatable, Sendable {
        /// Base URL used for API calls (prefers direct local address when available).
        let url: String
        /// User-facing URL (for example the Tailscale HTTPS URL or explicit `--server` URL). Empty for a chat's own server.
        let displayURL: String
        var place: String { displayURL.isEmpty ? "started by this chat" : displayURL }
        let modelID: String
        let displayName: String
        let edition: String
        let backend: String
        let contextWindow: Int
        var maxContextWindow: Int? = nil
        var contextNote: String? = nil
        var contextMode: String? = nil
        let pid: Int?
    }

    static func defaultRegistryDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        (DownloadState.cliCacheBaseDirectory(env: env) as NSString)
            .appendingPathComponent("servers")
    }

    static func register(
        _ record: ServerRecord,
        directory: String = defaultRegistryDirectory()
    ) {
        let path = (directory as NSString).appendingPathComponent("\(record.pid).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? enc.encode(record) else { return }
        try? IntegrationFileIO.writePrivateAtomic(data, to: URL(fileURLWithPath: path))
    }

    static func unregister(
        pid: Int = Int(ProcessInfo.processInfo.processIdentifier),
        directory: String = defaultRegistryDirectory()
    ) {
        let path = (directory as NSString).appendingPathComponent("\(pid).json")
        try? FileManager.default.removeItem(atPath: path)
    }

    static func listRegistered(
        directory: String = defaultRegistryDirectory(),
        checkPIDAlive: Bool = true
    ) -> [ServerRecord] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        let dec = JSONDecoder()
        var records: [ServerRecord] = []
        for file in files where file.hasSuffix(".json") {
            let path = (directory as NSString).appendingPathComponent(file)
            guard let data = fm.contents(atPath: path),
                  let rec = try? dec.decode(ServerRecord.self, from: data) else {
                continue
            }
            if checkPIDAlive && !isProcessAlive(rec.pid) {
                try? fm.removeItem(atPath: path)
                continue
            }
            records.append(rec)
        }
        records.sort { $0.startedAt > $1.startedAt }
        return records
    }

    static func isProcessAlive(_ pid: Int) -> Bool {
        DownloadState.isProcessAlive(pid)
    }

    /// Normalizes a user-supplied `--server` URL (`127.0.0.1:11437`, `https://host/v1`, etc.).
    static func normalizeBaseURL(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.contains("://") {
            s = "http://\(s)"
        }
        while s.hasSuffix("/") { s.removeLast() }
        if s.hasSuffix("/v1") {
            s = String(s.dropLast(3))
        }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// Connects to an explicitly requested `--server <url>`, failing clearly if unreachable.
    static func connect(explicitURL: String, timeout: TimeInterval = 3.0) async throws -> LiveServer {
        let normalized = normalizeBaseURL(explicitURL)
        guard let health = await probeHealth(baseURL: normalized, timeout: timeout, requireDesertAntHeader: false) else {
            throw RunError("Could not reach Desert Ant server at \(normalized). Start it with `\(Invocation.name) serve` or drop `--server` to load locally.")
        }
        return makeLiveServer(
            url: normalized,
            displayURL: normalized,
            health: health,
            pid: nil
        )
    }

    /// Automatically finds a running `da serve` on this machine (loopback, LAN, or Tailscale).
    /// When `requestedModel` is given, only attaches if the running server already serves that
    /// model (and edition, when specified), so another session's loaded model is never evicted.
    static func autoDiscover(
        requestedModel: String?,
        requestedEdition: LLMEditionPreference?,
        registryDirectory: String = defaultRegistryDirectory(),
        probeDefaultPort: Bool = true
    ) async -> LiveServer? {
        let canonicalTarget: (id: String, edition: String?)? = {
            guard let raw = requestedModel, !raw.isEmpty else { return nil }
            let (query, suffixEd) = LLMCatalog.parseModelSpec(raw)
            let resolvedID = LLMCatalog.resolve(query)?.id ?? query
            let effEd = (requestedEdition ?? suffixEd)?.rawValue
            return (resolvedID.lowercased(), effEd?.lowercased())
        }()

        func normalizeEdition(_ raw: String) -> String {
            let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.contains("silver") { return "silver" }
            if lower.contains("standard") || lower == "desert ant" || lower == "desertant" { return "standard" }
            return lower
        }

        func matches(_ health: HealthResponse) -> Bool {
            guard let target = canonicalTarget else { return true }
            let serverModel = (LLMCatalog.resolve(health.model)?.id ?? health.model).lowercased()
            guard serverModel == target.id else { return false }
            if let wantedEd = target.edition {
                return normalizeEdition(health.edition) == normalizeEdition(wantedEd)
            }
            return true
        }

        let records = listRegistered(directory: registryDirectory)
        var probedURLs: Set<String> = []

        for rec in records {
            let candidates = [rec.directURL, rec.url]
                .map(normalizeBaseURL)
                .filter { !$0.isEmpty }
            for base in candidates {
                guard probedURLs.insert(base).inserted else { continue }
                if let health = await probeHealth(baseURL: base, timeout: 0.6, requireDesertAntHeader: true),
                   matches(health) {
                    return makeLiveServer(
                        url: base,
                        displayURL: rec.url,
                        health: health,
                        pid: rec.pid
                    )
                }
            }
        }

        if probeDefaultPort {
            let fallback = "http://127.0.0.1:\(ServeConfig.defaultPort)"
            if probedURLs.insert(fallback).inserted,
               let health = await probeHealth(baseURL: fallback, timeout: 0.4, requireDesertAntHeader: true),
               matches(health) {
                return makeLiveServer(
                    url: fallback,
                    displayURL: fallback,
                    health: health,
                    pid: nil
                )
            }
        }

        return nil
    }

    static func probeHealth(
        baseURL: String,
        timeout: TimeInterval = 0.8,
        requireDesertAntHeader: Bool = true
    ) async -> HealthResponse? {
        guard let url = URL(string: "\(baseURL)/health") else { return nil }
        let timeout = timeout.asURLTimeout
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, let response {
                        continuation.resume(returning: (data, response))
                    } else {
                        continuation.resume(throwing: URLError(.badServerResponse))
                    }
                }
                task.resume()
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            if requireDesertAntHeader {
                let headerVal = http.value(forHTTPHeaderField: "X-Desert-Ant-Server")
                guard headerVal == "1" else { return nil }
            }
            let health = try JSONDecoder().decode(HealthResponse.self, from: data)
            guard health.status.lowercased() == "ok" else { return nil }
            return health
        } catch {
            return nil
        }
    }

    /// Polls `/health` until the shared server comes back, `isCancelled()` turns true, or
    /// `maxWaitSeconds` elapses. Used by `da chat` when a shared `da serve` restarts mid-session.
    static func waitForServer(
        baseURL: String,
        maxWaitSeconds: TimeInterval = 60.0,
        pollIntervalMs: UInt64 = 500,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        probe: (@Sendable (String) async -> HealthResponse?)? = nil
    ) async -> HealthResponse? {
        let deadline = Date().addingTimeInterval(max(0, maxWaitSeconds))
        let sleepNs = max(10, pollIntervalMs) * 1_000_000
        let runProbe: @Sendable (String) async -> HealthResponse? = probe ?? { url in
            await probeHealth(baseURL: url, timeout: 0.8, requireDesertAntHeader: false)
        }
        while !Task.isCancelled && !isCancelled() {
            if let health = await runProbe(baseURL) {
                return health
            }
            if Date() >= deadline || Task.isCancelled || isCancelled() {
                return nil
            }
            try? await Task.sleep(nanoseconds: sleepNs)
        }
        return nil
    }

    struct ContextUpdateResponse: Decodable, Equatable, Sendable {
        let contextWindow: Int
        let maxContextWindow: Int?
        let contextNote: String?
        let contextMode: String?

        private enum CodingKeys: String, CodingKey {
            case contextWindow = "context_window"
            case maxContextWindow = "max_context_window"
            case contextNote = "context_note"
            case contextMode = "context_mode"
        }
    }

    enum ContextUpdateError: Error, LocalizedError {
        case unsupported
        case serverError(String)

        var errorDescription: String? {
            switch self {
            case .unsupported:
                return "This server does not support live context changes. Restart `da serve` with --context."
            case .serverError(let msg):
                return msg
            }
        }
    }

    /// Requests a live context window change on a running `da serve` instance via `POST /v1/context`.
    static func setContext(
        baseURL: String,
        option: LLMContextOption,
        timeout: TimeInterval = 180.0
    ) async throws -> ContextUpdateResponse {
        guard let url = URL(string: "\(baseURL)/v1/context") else {
            throw ContextUpdateError.serverError("Invalid server URL: \(baseURL)")
        }
        let timeout = timeout.asURLTimeout
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let payload: [String: String] = ["context": option.wireString]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let (data, response): (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
            let task = session.dataTask(with: request) { data, response, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data, let response {
                    continuation.resume(returning: (data, response))
                } else {
                    continuation.resume(throwing: URLError(.badServerResponse))
                }
            }
            task.resume()
        }

        guard let http = response as? HTTPURLResponse else {
            throw ContextUpdateError.serverError("Unexpected server response.")
        }
        if http.statusCode == 404 {
            throw ContextUpdateError.unsupported
        }
        guard (200..<300).contains(http.statusCode) else {
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any],
               let msg = err["message"] as? String, !msg.isEmpty {
                throw ContextUpdateError.serverError(msg)
            }
            throw ContextUpdateError.serverError("Server returned HTTP \(http.statusCode).")
        }
        return try JSONDecoder().decode(ContextUpdateResponse.self, from: data)
    }

    /// Computes the direct local HTTP URL for a `da serve` bind host/port.
    static func directLocalURL(bindHost: String, port: UInt16) -> String {
        let lower = bindHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "0.0.0.0" || lower == "::" || lower == "[::]" || lower.isEmpty {
            return "http://127.0.0.1:\(port)"
        }
        return "http://\(bindHost):\(port)"
    }

    static func makeLiveServer(
        url: String,
        displayURL: String,
        health: HealthResponse,
        pid: Int?
    ) -> LiveServer {
        let entry = LLMCatalog.resolve(health.model)
        let normalizedEd = health.edition.lowercased().contains("silver")
            ? "silver"
            : (health.edition.lowercased().contains("standard") || health.edition.lowercased() == "desert ant" ? "standard" : health.edition.lowercased())
        return LiveServer(
            url: url,
            displayURL: displayURL,
            modelID: entry?.id ?? health.model,
            displayName: entry?.displayName ?? health.model,
            edition: normalizedEd,
            backend: health.backend,
            contextWindow: health.contextWindow,
            maxContextWindow: health.maxContextWindow,
            contextNote: health.contextNote,
            contextMode: health.contextMode,
            pid: pid
        )
    }
}

extension TimeInterval {
    /// Foundation on Linux and Windows drops the fraction of a web request timeout, and a
    /// timeout of 0 seconds fails at once. Rounds up to whole seconds there.
    var asURLTimeout: TimeInterval {
        #if canImport(FoundationNetworking)
        return max(1, rounded(.up))
        #else
        return self
        #endif
    }
}
