import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import LLM

enum BenchmarkServerSupport {
    struct LocalModel: Encodable {
        let id: String
        let displayName: String
        let edition: String
        let isActive: Bool
        let isDiffusion: Bool
    }

    struct RivalServer: Encodable, Sendable {
        let id: String
        let label: String
        let baseURL: String
        let models: [String]
    }

    struct TargetsResponse: Encodable {
        let hardware: String
        let activeModel: String
        let models: [LocalModel]
        let rivals: [RivalServer]
    }

    struct ProxyRequest: Decodable {
        let target_url: String
        let body: ToolJSONValue
    }

    private struct KnownRival {
        let id: String
        let label: String
        let baseURL: String
        let modelsPath: String
    }

    private static let knownRivals: [KnownRival] = [
        KnownRival(id: "ollama", label: "Ollama", baseURL: "http://127.0.0.1:11434", modelsPath: "/api/tags"),
        KnownRival(id: "llama-server", label: "llama.cpp", baseURL: "http://127.0.0.1:8080", modelsPath: "/v1/models"),
        KnownRival(id: "lm-studio", label: "LM Studio", baseURL: "http://127.0.0.1:1234", modelsPath: "/v1/models"),
        KnownRival(id: "mlx-vllm", label: "Local OpenAI :8000", baseURL: "http://127.0.0.1:8000", modelsPath: "/v1/models"),
    ]

    /// Validates that a target URL is strictly HTTP on loopback (127.0.0.1, localhost, or ::1).
    static func validateLoopbackURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "http",
              comps.user == nil, comps.password == nil,
              let host = comps.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" || host == "::1",
              let port = comps.port, port >= 1 && port <= 65535 else {
            return nil
        }
        var clean = URLComponents()
        clean.scheme = "http"
        clean.host = host
        clean.port = port
        return clean.url
    }

    static func discoverTargets(
        activeModelID: String,
        activeDisplayName: String,
        activeEdition: LLMEdition,
        activeIsDiffusion: Bool,
        extraDir: String?,
        customProbeURL: String? = nil,
        skipPort: UInt16? = nil
    ) -> TargetsResponse {
        var models: [LocalModel] = [
            LocalModel(
                id: activeModelID,
                displayName: activeDisplayName,
                edition: activeEdition.shortLabel,
                isActive: true,
                isDiffusion: activeIsDiffusion
            )
        ]
        for item in LLMCatalog.all where item.id != activeModelID {
            if let local = LLMCatalog.findLocal(for: item, extraDir: extraDir) {
                models.append(LocalModel(
                    id: item.id,
                    displayName: item.displayName,
                    edition: local.edition.shortLabel,
                    isActive: false,
                    isDiffusion: item.isDiffusion
                ))
            }
        }

        var probes = knownRivals.filter { rival in
            if let skip = skipPort, let u = URL(string: rival.baseURL), u.port == Int(skip) {
                return false
            }
            return true
        }

        if let rawProbe = customProbeURL, let valid = validateLoopbackURL(rawProbe) {
            let cleanStr = valid.absoluteString
            if !probes.contains(where: { $0.baseURL == cleanStr }) {
                probes.insert(
                    KnownRival(
                        id: "custom-\(valid.port ?? 0)",
                        label: "Local :\(valid.port ?? 0)",
                        baseURL: cleanStr,
                        modelsPath: "/v1/models"
                    ),
                    at: 0
                )
            }
        }

        final class FoundBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(Int, RivalServer)] = []
            func append(_ pair: (Int, RivalServer)) {
                lock.lock(); items.append(pair); lock.unlock()
            }
            func sorted() -> [RivalServer] {
                lock.lock(); defer { lock.unlock() }
                return items.sorted { $0.0 < $1.0 }.map(\.1)
            }
        }
        let group = DispatchGroup()
        let foundBox = FoundBox()

        for (index, probe) in probes.enumerated() {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                guard let base = URL(string: probe.baseURL) else { return }
                let modelIDs = probeModels(baseURL: base, preferredPath: probe.modelsPath, timeout: 0.35)
                if let ids = modelIDs, !ids.isEmpty {
                    let server = RivalServer(id: probe.id, label: probe.label, baseURL: probe.baseURL, models: ids)
                    foundBox.append((index, server))
                }
            }
        }
        _ = group.wait(timeout: .now() + 0.65)
        let sortedRivals = foundBox.sorted()

        return TargetsResponse(
            hardware: LLMMemory.hardwareSummary(),
            activeModel: activeModelID,
            models: models,
            rivals: sortedRivals
        )
    }

    #if os(Linux)
    /// Returns false when `/proc/net/tcp` or `/proc/net/tcp6` shows `port` listening under a different Unix UID.
    static func isLoopbackPortOwnedByCurrentUser(_ port: Int) -> Bool {
        let myUID = UInt32(getuid())
        let portHex = String(format: "%04X", port)
        var sawAny = false
        for procPath in ["/proc/net/tcp", "/proc/net/tcp6"] {
            guard let text = try? String(contentsOfFile: procPath, encoding: .utf8) else { continue }
            for line in text.split(separator: "\n").dropFirst() {
                let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard cols.count >= 8 else { continue }
                let localAddr = cols[1]
                let state = cols[3]
                guard state == "0A", localAddr.hasSuffix(":\(portHex)") else { continue }
                sawAny = true
                if let uid = UInt32(cols[7]), uid == myUID {
                    return true
                }
            }
        }
        // If /proc/net/tcp hid entries (container namespace) or didn't match, fall back to allowing same-namespace probe.
        return !sawAny
    }
    #endif

    static func probeModels(baseURL: URL, preferredPath: String = "/v1/models", timeout: TimeInterval = 0.4) -> [String]? {
        #if os(Linux)
        if let port = baseURL.port, !isLoopbackPortOwnedByCurrentUser(port) {
            return nil
        }
        #endif
        let paths = preferredPath == "/api/tags" ? ["/api/tags", "/v1/models"] : ["/v1/models", "/api/tags"]
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 0.2
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for path in paths {
            guard let url = URL(string: path, relativeTo: baseURL) else { continue }
            let sem = DispatchSemaphore(value: 0)
            let box = DataBox()
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            let task = session.dataTask(with: req) { data, response, _ in
                if let http = response as? HTTPURLResponse,
                   (200..<300).contains(http.statusCode),
                   http.value(forHTTPHeaderField: "X-Desert-Ant-Server") == nil,
                   let data {
                    box.data = data
                }
                sem.signal()
            }
            task.resume()
            if sem.wait(timeout: .now() + timeout + 0.1) == .timedOut {
                task.cancel()
                continue
            }
            guard let data = box.data else { continue }
            if let ids = parseModelIDs(from: data), !ids.isEmpty {
                return ids
            }
        }
        return nil
    }

    static func parseModelIDs(from data: Data) -> [String]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let list = obj["data"] as? [[String: Any]] {
            // Skip another `da serve` instance so Benchmark never mislabels it as llama.cpp or hot-swaps its loaded model.
            let isDesertAntServer = list.contains { item in
                if let owner = (item["owned_by"] as? String)?.lowercased(), owner == "desert-ant-labs" {
                    return true
                }
                return item["edition"] != nil
            }
            if isDesertAntServer { return nil }
            let ids = list.compactMap { $0["id"] as? String }.filter { !$0.isEmpty }
            if !ids.isEmpty { return ids }
        }
        if let list = obj["models"] as? [[String: Any]] {
            let ids = list.compactMap { ($0["name"] as? String) ?? ($0["model"] as? String) }.filter { !$0.isEmpty }
            if !ids.isEmpty { return ids }
        }
        return nil
    }

    /// Streams a loopback OpenAI /v1/chat/completions request directly to the caller's sink.
    static func streamProxyChat(
        baseURL: URL,
        payload: Data,
        onHeaders: @escaping @Sendable (Int, String) -> Bool,
        onChunk: @escaping @Sendable (Data) -> Bool
    ) -> Result<Int, Error> {
        guard let endpoint = URL(string: "/v1/chat/completions", relativeTo: baseURL) else {
            return .failure(RunError("Invalid loopback target URL."))
        }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.httpBody = payload
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        let delegate = StreamBridgeDelegate(onHeaders: onHeaders, onChunk: onChunk)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: req)
        task.resume()
        delegate.wait()

        if let err = delegate.error {
            return .failure(err)
        }
        return .success(delegate.statusCode)
    }

    private final class DataBox: @unchecked Sendable {
        var data: Data?
    }

    private final class StreamBridgeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let onHeaders: @Sendable (Int, String) -> Bool
        private let onChunk: @Sendable (Data) -> Bool
        private let sem = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var finished = false
        private var headersSent = false
        var statusCode: Int = 502
        var error: Error?

        init(
            onHeaders: @escaping @Sendable (Int, String) -> Bool,
            onChunk: @escaping @Sendable (Data) -> Bool
        ) {
            self.onHeaders = onHeaders
            self.onChunk = onChunk
        }

        func wait() {
            sem.wait()
        }

        private func done() {
            lock.lock()
            let shouldSignal = !finished
            finished = true
            lock.unlock()
            if shouldSignal { sem.signal() }
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? "text/event-stream; charset=utf-8"
            statusCode = code
            headersSent = true
            if onHeaders(code, ct) {
                completionHandler(.allow)
            } else {
                completionHandler(.cancel)
                done()
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard !data.isEmpty else { return }
            if !onChunk(data) {
                dataTask.cancel()
                done()
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError err: Error?) {
            if let err, (err as NSError).code != NSURLErrorCancelled {
                error = err
            }
            done()
        }
    }
}
