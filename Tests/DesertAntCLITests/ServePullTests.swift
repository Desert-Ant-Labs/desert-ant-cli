import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class ServePullTests: XCTestCase {
    /// Collects what a pull writes to its connection.
    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var status: String?
        private(set) var body = Data()
        private(set) var streamed = false
        private var lines: [Data] = []
        /// Sends after this many lines fail, as when the client closes the page.
        var dropAfter: Int?

        var connection: ServePull.Connection {
            ServePull.Connection(
                respond: { status, body in
                    self.lock.lock(); self.status = status; self.body = body; self.lock.unlock()
                },
                startStream: {
                    self.lock.lock(); self.streamed = true; self.lock.unlock()
                    return true
                },
                send: { data in
                    self.lock.lock(); defer { self.lock.unlock() }
                    if let limit = self.dropAfter, self.lines.count >= limit { return false }
                    self.lines.append(data)
                    return true
                },
                clientGone: { false }
            )
        }

        func events() -> [[String: Any]] {
            lock.lock(); defer { lock.unlock() }
            return lines.compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }

        func rawLines() -> [Data] {
            lock.lock(); defer { lock.unlock() }
            return lines
        }
    }

    /// A downloader that waits until the test lets it finish.
    private final class Gate: @unchecked Sendable {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)

        var downloader: ServePull.Downloader {
            { _, _, onBytes in
                onBytes(10, 100)
                self.started.signal()
                await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                    DispatchQueue.global().async {
                        self.release.wait()
                        c.resume()
                    }
                }
                onBytes(100, 100)
                self.finished.signal()
            }
        }
    }

    private let pullBody = Data(#"{"model":"gemma-4-e2b"}"#.utf8)

    private func pull(
        _ body: Data? = nil,
        exposed: Bool = false,
        jobs: ServePull.Jobs = ServePull.Jobs(),
        downloader: @escaping ServePull.Downloader,
        sink: Sink
    ) -> ServePull.Outcome {
        ServePull.handle(
            body: body ?? pullBody,
            isExposed: exposed,
            defaultEdition: nil,
            jobs: jobs,
            downloader: downloader,
            connection: sink.connection,
            tick: 0.01
        )
    }

    func testPullIsRefusedWhenTheServerIsExposed() {
        let sink = Sink()
        let called = Gate()
        let outcome = pull(exposed: true, downloader: { _, _, _ in called.started.signal() }, sink: sink)
        XCTAssertEqual(outcome, .refused(status: 403, message: ServePull.exposedMessage))
        XCTAssertEqual(sink.status, "403 Forbidden")
        XCTAssertFalse(sink.streamed)
        let body = try? JSONSerialization.jsonObject(with: sink.body) as? [String: Any]
        XCTAssertEqual(body?["error"] as? String, ServePull.exposedMessage)
        XCTAssertEqual(called.started.wait(timeout: .now() + 0.2), .timedOut, "nothing downloads when exposed")
    }

    func testPullStreamsProgressInOllamaFormat() throws {
        let sink = Sink()
        let outcome = pull(downloader: { _, _, onBytes in
            for done in stride(from: Int64(0), through: 400, by: 100) {
                onBytes(done, 400)
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }, sink: sink)
        XCTAssertEqual(outcome, .finished(model: "gemma-4-e2b"))
        XCTAssertTrue(sink.streamed)
        // One JSON object per line, as Ollama clients read it.
        for line in sink.rawLines() {
            XCTAssertEqual(line.last, UInt8(ascii: "\n"))
            XCTAssertEqual(line.filter { $0 == UInt8(ascii: "\n") }.count, 1)
        }
        let events = sink.events()
        XCTAssertEqual(events.first?["status"] as? String, "pulling manifest")
        XCTAssertEqual(events.last?["status"] as? String, "success")
        let progress = events.filter { $0["total"] != nil }
        XCTAssertGreaterThanOrEqual(progress.count, 2)
        XCTAssertTrue(progress.allSatisfy { ($0["status"] as? String)?.hasPrefix("pulling ") == true })
        XCTAssertTrue(progress.allSatisfy { ($0["total"] as? Int) == 400 })
        let completed = progress.compactMap { $0["completed"] as? Int }
        XCTAssertEqual(completed, completed.sorted())
        XCTAssertEqual(completed.last, 400)
        if let digest = progress.first?["digest"] as? String {
            XCTAssertTrue(digest.hasPrefix("sha256:"))
        }
    }

    func testFailedPullEndsTheStreamWithTheError() {
        let sink = Sink()
        let outcome = pull(downloader: { _, _, onBytes in
            onBytes(5, 100)
            throw RunError("Not enough free disk space for Gemma 4 E2B.")
        }, sink: sink)
        XCTAssertEqual(outcome, .failed(model: "gemma-4-e2b", message: "Not enough free disk space for Gemma 4 E2B."))
        XCTAssertEqual(sink.events().last?["error"] as? String, "Not enough free disk space for Gemma 4 E2B.")
        XCTAssertFalse(sink.events().contains { $0["status"] as? String == "success" })
    }

    func testSecondPullOfTheSameModelIsRefusedWhileOneRuns() {
        let jobs = ServePull.Jobs()
        let gate = Gate()
        let first = Sink()
        let firstDone = expectation(description: "first pull ends")
        let body = pullBody
        DispatchQueue.global().async {
            let outcome = ServePull.handle(
                body: body, isExposed: false, defaultEdition: nil, jobs: jobs,
                downloader: gate.downloader, connection: first.connection, tick: 0.01
            )
            XCTAssertEqual(outcome, .finished(model: "gemma-4-e2b"))
            firstDone.fulfill()
        }
        XCTAssertEqual(gate.started.wait(timeout: .now() + 5), .success)

        let second = Sink()
        let outcome = pull(Data(#"{"name":"gemma4-e2b"}"#.utf8), jobs: jobs, downloader: { _, _, _ in
            XCTFail("a second download must not start")
        }, sink: second)
        guard case .refused(409, _) = outcome else {
            return XCTFail("expected 409, got \(outcome)")
        }
        XCTAssertEqual(second.status, "409 Conflict")

        gate.release.signal()
        wait(for: [firstDone], timeout: 5)
        XCTAssertNil(jobs.job(for: "gemma-4-e2b"), "the slot frees once the pull ends")
    }

    func testClientThatLeavesStopsTheStreamNotTheDownload() {
        let jobs = ServePull.Jobs()
        let gate = Gate()
        let sink = Sink()
        sink.dropAfter = 1
        let outcome = pull(jobs: jobs, downloader: gate.downloader, sink: sink)
        XCTAssertEqual(outcome, .clientLeft(model: "gemma-4-e2b"))
        XCTAssertNotNil(jobs.job(for: "gemma-4-e2b"), "the download keeps its slot until it ends")
        gate.release.signal()
        XCTAssertEqual(gate.finished.wait(timeout: .now() + 5), .success)
        let deadline = Date().addingTimeInterval(5)
        while jobs.job(for: "gemma-4-e2b") != nil && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertNil(jobs.job(for: "gemma-4-e2b"))
    }

    func testUnknownModelAndEmptyBodyAreRefused() {
        let noop: ServePull.Downloader = { _, _, _ in }
        guard case .refused(404, _) = pull(Data(#"{"model":"llama3.2"}"#.utf8), downloader: noop, sink: Sink()) else {
            return XCTFail("an unknown model is a 404")
        }
        guard case .refused(400, _) = pull(Data("{}".utf8), downloader: noop, sink: Sink()) else {
            return XCTFail("a body with no model is a 400")
        }
    }

    func testNonStreamingPullAnswersOnceWithSuccess() {
        let sink = Sink()
        let outcome = pull(Data(#"{"model":"gemma-4-e2b","stream":false}"#.utf8), downloader: { _, _, onBytes in
            onBytes(1, 1)
        }, sink: sink)
        XCTAssertEqual(outcome, .finished(model: "gemma-4-e2b"))
        XCTAssertFalse(sink.streamed)
        XCTAssertEqual(sink.status, "200 OK")
        XCTAssertEqual(String(data: sink.body, encoding: .utf8), #"{"status":"success"}"#)
    }

    func testPullAndCatalogFollowTheHostAndOriginGuard() {
        func verdict(_ method: String, _ path: String, host: String, origin: String?) -> ServeRequestGuard.Verdict {
            var headers = ["host": host]
            if let origin { headers["origin"] = origin }
            return ServeRequestGuard.check(method: method, path: path, headers: headers, extraAllowedHosts: [])
        }
        // Another website can't start a download in the browser, or read what this machine has.
        XCTAssertNotEqual(verdict("POST", "/api/pull", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/api/pull", host: "localhost:8080", origin: "null"), .allow)
        XCTAssertNotEqual(verdict("GET", "/v1/catalog", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/api/pull", host: "evil.example:8080", origin: nil), .allow)
        // The web chat's own page and local tools such as curl can.
        XCTAssertEqual(verdict("POST", "/api/pull", host: "127.0.0.1:8080", origin: "http://127.0.0.1:8080"), .allow)
        XCTAssertEqual(verdict("POST", "/api/pull", host: "localhost:8080", origin: nil), .allow)
    }

    func testCatalogOffersDownloadsOnlyOnLoopback() {
        let caps = LLMDeviceCapabilities.current()
        let local = ServePull.catalog(canDownload: true, edition: nil, capabilities: caps, extraDir: nil, jobs: ServePull.Jobs())
        let exposed = ServePull.catalog(canDownload: false, edition: nil, capabilities: caps, extraDir: nil, jobs: ServePull.Jobs())
        XCTAssertTrue(local.can_download)
        XCTAssertFalse(exposed.can_download)
        let gemma = local.models.first { $0.id == "gemma-4-e2b" }
        XCTAssertNotNil(gemma)
        XCTAssertEqual(local.edition, "silver")
        XCTAssertEqual(gemma?.edition, "Silver")
        XCTAssertTrue(["fits", "tight", "too large"].contains(gemma?.fit ?? ""))
        if gemma?.downloaded == false {
            XCTAssertGreaterThan(gemma?.download_bytes ?? 0, 0)
        }

        let standard = ServePull.catalog(canDownload: true, edition: .standard, capabilities: caps, extraDir: nil, jobs: ServePull.Jobs())
        XCTAssertEqual(standard.edition, "standard")
        let gemmaStd = standard.models.first { $0.id == "gemma-4-e2b" }
        XCTAssertEqual(gemmaStd?.edition, "Standard")
        XCTAssertGreaterThan(gemmaStd?.download_bytes ?? 0, gemma?.download_bytes ?? 0)
    }

    func testPullJobsTrackSilverAndStandardSeparately() {
        let jobs = ServePull.Jobs()
        let silverJob = jobs.begin("qwen3.5-9b", edition: .silver)
        XCTAssertNotNil(silverJob)
        // Starting the same edition twice is rejected, while the other edition can run independently.
        XCTAssertNil(jobs.begin("qwen3.5-9b", edition: .silver))
        let standardJob = jobs.begin("qwen3.5-9b", edition: .standard)
        XCTAssertNotNil(standardJob)
        silverJob?.update(completed: 100, total: 1000)
        standardJob?.update(completed: 500, total: 2000)

        XCTAssertEqual(jobs.job(for: "qwen3.5-9b", edition: .silver)?.snapshot().completed, 100)
        XCTAssertEqual(jobs.job(for: "qwen3.5-9b", edition: .standard)?.snapshot().completed, 500)

        if let s = silverJob { jobs.end(s) }
        XCTAssertNil(jobs.job(for: "qwen3.5-9b", edition: .silver))
        XCTAssertNotNil(jobs.job(for: "qwen3.5-9b", edition: .standard))
        if let st = standardJob { jobs.end(st) }
        XCTAssertNil(jobs.job(for: "qwen3.5-9b"))
    }
}
