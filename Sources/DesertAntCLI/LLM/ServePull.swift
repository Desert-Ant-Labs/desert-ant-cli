import Foundation
import LLM

/// `POST /api/pull` and the web chat's model list. A pull downloads a curated language model with the code `da pull`
/// runs and streams its progress in Ollama's pull format, one JSON object per line, so Ollama clients can pull too.
/// Pulls run only while the server listens on loopback.
enum ServePull {
    struct Request: Decodable {
        let model: String?
        /// Older Ollama clients send the model as `name`.
        let name: String?
        let stream: Bool?
    }

    struct Event: Encodable, Equatable {
        let status: String
        var digest: String? = nil
        var total: Int64? = nil
        var completed: Int64? = nil
    }

    struct ErrorLine: Encodable {
        let error: String
    }

    /// Downloads one model and reports bytes as they arrive. The server's runs `LLMRuntime.ensureDownloaded`.
    typealias Downloader = @Sendable (
        _ entry: CuratedLLM,
        _ edition: LLMEditionPreference?,
        _ onBytes: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws -> Void

    /// What a pull needs from its connection, so tests can drive one without a socket.
    struct Connection {
        /// Sends a whole response with a status line such as "403 Forbidden".
        let respond: (_ status: String, _ body: Data) -> Void
        /// Sends the headers of a streamed response. False once the client is gone.
        let startStream: () -> Bool
        /// Sends one line of the stream. False once the client is gone.
        let send: (Data) -> Bool
        let clientGone: () -> Bool
    }

    enum Outcome: Equatable {
        case refused(status: Int, message: String)
        case finished(model: String)
        case failed(model: String, message: String)
        case clientLeft(model: String)
    }

    static let exposedMessage =
        "Downloads are off while this server is reachable from other machines. " +
        "Run `\(Invocation.name) pull <model>` on the machine running `\(Invocation.name) serve`."

    /// The pulls running in this server, one per model.
    final class Jobs: @unchecked Sendable {
        final class Job: @unchecked Sendable {
            let modelID: String
            private let lock = NSLock()
            private let done = DispatchSemaphore(value: 0)
            private var completed: Int64 = 0
            private var total: Int64 = 0
            private var finished = false
            private var error: String?

            init(modelID: String) { self.modelID = modelID }

            func update(completed: Int64, total: Int64) {
                lock.lock()
                self.completed = completed
                self.total = total
                lock.unlock()
            }

            func finish(error: String?) {
                lock.lock()
                finished = true
                self.error = error
                lock.unlock()
                done.signal()
            }

            func snapshot() -> (completed: Int64, total: Int64, finished: Bool, error: String?) {
                lock.lock()
                defer { lock.unlock() }
                return (completed, total, finished, error)
            }

            /// Waits up to `seconds` for the pull to end. True once it has.
            func waitForFinish(seconds: Double) -> Bool {
                if snapshot().finished { return true }
                if done.wait(timeout: .now() + seconds) == .success {
                    done.signal()
                    return true
                }
                return snapshot().finished
            }
        }

        private let lock = NSLock()
        private var running: [String: Job] = [:]

        /// Starts a pull of `modelID`, or returns nil while one is already running.
        func begin(_ modelID: String) -> Job? {
            lock.lock()
            defer { lock.unlock() }
            guard running[modelID] == nil else { return nil }
            let job = Job(modelID: modelID)
            running[modelID] = job
            return job
        }

        func end(_ job: Job) {
            lock.lock()
            if running[job.modelID] === job { running[job.modelID] = nil }
            lock.unlock()
        }

        func job(for modelID: String) -> Job? {
            lock.lock()
            defer { lock.unlock() }
            return running[modelID]
        }
    }

    // MARK: - POST /api/pull

    /// Runs one pull request. A client that disconnects stops the stream, not the download: core's store finishes
    /// the file in the background, then the model shows as downloaded. A server that stops mid-download leaves
    /// nothing the cache counts as downloaded, and the next pull fetches the file again.
    static func handle(
        body: Data,
        isExposed: Bool,
        defaultEdition: LLMEditionPreference?,
        jobs: Jobs,
        downloader: @escaping Downloader,
        connection: Connection,
        tick: Double = 0.25
    ) -> Outcome {
        guard !isExposed else {
            return refuse(403, "403 Forbidden", exposedMessage, connection)
        }
        guard let req = try? JSONDecoder().decode(Request.self, from: body),
              let raw = (req.model ?? req.name)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return refuse(400, "400 Bad Request", #"Name the model to pull, such as {"model":"gemma-4-e2b"}."#, connection)
        }
        let (query, suffixEdition) = LLMCatalog.parseModelSpec(raw)
        guard let entry = LLMCatalog.resolve(query) else {
            return refuse(
                404, "404 Not Found",
                "No language model named \(raw). Run `\(Invocation.name) models` to list them.",
                connection
            )
        }
        let edition = suffixEdition ?? defaultEdition
        guard let job = jobs.begin(entry.id) else {
            return refuse(409, "409 Conflict", "\(entry.displayName) is already downloading.", connection)
        }

        Task.detached {
            var failure: String?
            do {
                try await downloader(entry, edition) { completed, total in
                    job.update(completed: completed, total: total)
                }
            } catch {
                failure = message(for: error)
            }
            // Free the model's slot first, so a client that sees the end can pull again at once.
            jobs.end(job)
            job.finish(error: failure)
        }

        if req.stream == false {
            while !job.waitForFinish(seconds: tick) {
                if connection.clientGone() { return .clientLeft(model: entry.id) }
            }
            if let error = job.snapshot().error {
                connection.respond("500 Internal Server Error", OpenAIFormat.encodeJSON(ErrorLine(error: error)))
                return .failed(model: entry.id, message: error)
            }
            connection.respond("200 OK", OpenAIFormat.encodeJSON(Event(status: "success")))
            return .finished(model: entry.id)
        }

        guard connection.startStream(), send(Event(status: "pulling manifest"), connection) else {
            return .clientLeft(model: entry.id)
        }
        let digest = entry.downloadableDescriptor(for: edition)?.pinnedSHA256.map { "sha256:\($0)" }
        let layer = digest.map { "pulling \($0.dropFirst("sha256:".count).prefix(12))" } ?? "pulling \(entry.id)"
        var lastSent: (Int64, Int64)? = nil
        while true {
            let ended = job.waitForFinish(seconds: tick)
            let now = job.snapshot()
            if now.total > 0, lastSent.map({ $0 != (now.completed, now.total) }) ?? true {
                lastSent = (now.completed, now.total)
                let line = Event(status: layer, digest: digest, total: now.total, completed: now.completed)
                if !send(line, connection) { return .clientLeft(model: entry.id) }
            }
            if ended { break }
            if connection.clientGone() { return .clientLeft(model: entry.id) }
        }
        if let error = job.snapshot().error {
            _ = connection.send(line(ErrorLine(error: error)))
            return .failed(model: entry.id, message: error)
        }
        for status in ["verifying sha256 digest", "writing manifest", "success"] {
            if !send(Event(status: status), connection) { return .clientLeft(model: entry.id) }
        }
        return .finished(model: entry.id)
    }

    private static func refuse(_ code: Int, _ status: String, _ message: String, _ connection: Connection) -> Outcome {
        connection.respond(status, OpenAIFormat.encodeJSON(ErrorLine(error: message)))
        return .refused(status: code, message: message)
    }

    private static func send(_ event: Event, _ connection: Connection) -> Bool {
        connection.send(line(event))
    }

    private static func line<T: Encodable>(_ value: T) -> Data {
        OpenAIFormat.encodeJSON(value) + Data("\n".utf8)
    }

    static func message(for error: Error) -> String {
        if let runError = error as? RunError { return runError.description }
        return LLMRuntime.formatError(error).description
    }

    // MARK: - GET /v1/catalog

    struct CatalogEntry: Encodable, Equatable {
        struct Downloading: Encodable, Equatable {
            let completed: Int64
            let total: Int64
        }
        let id: String
        let display_name: String
        let edition: String
        let downloaded: Bool
        let download_bytes: UInt64?
        /// "fits", "tight", or "too large", from `LLMCatalog.fit`, the check `da models` runs.
        let fit: String
        let reason: String?
        let downloading: Downloading?
    }

    struct Catalog: Encodable, Equatable {
        let can_download: Bool
        let models: [CatalogEntry]
    }

    /// Every curated language model the web chat can switch to or download: the ones on disk in the server's
    /// edition, and the ones published for download in it. A model too large for this machine comes with core's
    /// reason, and the picker shows it disabled.
    static func catalog(
        canDownload: Bool,
        edition: LLMEditionPreference?,
        capabilities: LLMDeviceCapabilities,
        extraDir: String?,
        jobs: Jobs,
        models: [CuratedLLM] = LLMCatalog.all
    ) -> Catalog {
        let entries: [CatalogEntry] = models.compactMap { entry in
            let wanted = edition ?? entry.defaultEdition
            let local = LLMCatalog.findLocalEditions(for: entry, extraDir: extraDir).resolved(for: wanted)
            let downloadable = entry.downloadableDescriptor(for: wanted)
            guard local != nil || downloadable != nil else { return nil }
            let fit = LLMCatalog.fit(for: entry, edition: wanted, capabilities: capabilities)
            let bytes = downloadable?.approximateBytes ?? 0
            let progress = jobs.job(for: entry.id)?.snapshot()
            return CatalogEntry(
                id: entry.id,
                display_name: entry.displayName,
                edition: wanted.edition.shortLabel,
                downloaded: local != nil,
                download_bytes: bytes > 0 ? bytes : nil,
                fit: fit.label.rawValue,
                reason: fit.reason,
                downloading: progress.map { .init(completed: $0.completed, total: $0.total) }
            )
        }
        return Catalog(can_download: canDownload, models: entries)
    }
}
