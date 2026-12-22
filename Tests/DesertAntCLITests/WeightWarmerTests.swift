import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import DesertAntCLI

final class WeightWarmerTests: XCTestCase {

    func testWarmFileReportsProgressMeasuresResidencyAndHonorsCancellation() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-warmer-test-\(UUID().uuidString).bin")
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 512 KiB test file
        let data = Data(repeating: 0x5A, count: 512 * 1024)
        try data.write(to: tmp)

        var progressReports: [(UInt64, UInt64)] = []
        let ok = WeightWarmer.warmFile(
            at: tmp.path,
            chunkBytes: 128 * 1024,
            onProgress: { warmed, total in
                progressReports.append((warmed, total))
            }
        )
        XCTAssertTrue(ok)
        XCTAssertFalse(progressReports.isEmpty)
        XCTAssertEqual(progressReports.last?.0, UInt64(data.count))
        XCTAssertEqual(progressReports.last?.1, UInt64(data.count))

        #if !os(Windows)
        let residency = try XCTUnwrap(WeightWarmer.measureResidency(path: tmp.path))
        XCTAssertGreaterThanOrEqual(residency, 0.9)
        #endif

        // Cancellation exits cleanly with false.
        let cancelled = WeightWarmer.warmFile(
            at: tmp.path,
            chunkBytes: 64 * 1024,
            shouldCancel: { true }
        )
        XCTAssertFalse(cancelled)
    }

    func testMemoryHeadroomWarningTriggersWhenLittleRAMRemains() {
        let gib: UInt64 = 1_073_741_824
        // 24 GB weights on 32 GB RAM -> 8 GB headroom (< 10 GB) -> warns
        let warn = WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 24 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: false
        )
        XCTAssertNotNil(warn)
        XCTAssertTrue(warn?.contains("--keep-warm") == true)

        // Same setup with --keep-warm enabled -> mentions re-warm
        let keepWarmNote = WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 24 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: true
        )
        XCTAssertNotNil(keepWarmNote)
        XCTAssertTrue(keepWarmNote?.contains("re-warm") == true)

        // 4 GB weights on 32 GB RAM -> 28 GB headroom -> no warning
        XCTAssertNil(WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 4 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: false
        ))
    }

    func testHealthResponseDecodesWarmingPhaseAndIsLoadingModel() throws {
        let warmingJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": false,
          "phase": "loading_model",
          "resident_ratio": 0.42,
          "warming": {
            "model": "qwen4-35b-a3b",
            "display_name": "Qwen4 35B-A3B",
            "bytes_warmed": 1000,
            "bytes_total": 2000,
            "percent": 50,
            "elapsed_ms": 1200
          }
        }
        """.utf8)
        let warming = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: warmingJSON)
        XCTAssertTrue(warming.isLoadingModel)
        XCTAssertEqual(warming.warming?.percent, 50)
        XCTAssertEqual(warming.residentRatio, 0.42)

        let readyJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": true,
          "resident_ratio": 0.99
        }
        """.utf8)
        let ready = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: readyJSON)
        XCTAssertFalse(ready.isLoadingModel)

        // Evicted after hours idle (warmed: false, no active warming yet) still reports isLoadingModel
        let evictedJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": false,
          "resident_ratio": 0.12
        }
        """.utf8)
        let evicted = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: evictedJSON)
        XCTAssertTrue(evicted.isLoadingModel)
    }

    func testWorkingLineFormatsLoadingTheModelPhaseForSwarm() {
        let line = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "loading the model",
            elapsedSeconds: 34,
            tokenCount: 0,
            queuedCount: 0,
            maxWidth: 80,
            palette: Palette(enabled: false)
        )
        XCTAssertEqual(line, "── ⠋ Working · loading the model · 34s ──")
    }

    func testServeConfigParsesKeepWarmEnvAndFile() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-keepwarm-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(#"{"serve":{"keepWarm":true}}"#.utf8).write(to: tmp)

        let fromFile = try ServeConfig.resolve(cli: .empty, configURL: tmp, processEnvironment: [:])
        XCTAssertTrue(fromFile.keepWarm)

        let fromEnv = try ServeConfig.resolve(
            cli: .empty,
            configURL: tmp.appendingPathComponent("missing.json"),
            processEnvironment: ["DESERTANT_KEEP_WARM": "1"]
        )
        XCTAssertTrue(fromEnv.keepWarm)
    }

    #if !os(Windows)
    func testServeChatClientForwardsSSEPhaseComments() async throws {
        let mock = try PhaseMockServer()
        defer { mock.stop() }

        final class PhaseBox: @unchecked Sendable {
            private let lock = NSLock()
            var phases: [String] = []
            func append(_ p: String) { lock.withLock { phases.append(p) } }
        }
        let box = PhaseBox()
        let result = try await ServeChatClient.streamCompletion(
            baseURL: mock.baseURL,
            modelSpec: "qwen4-35b-a3b:silver",
            messages: [ServeChatClient.WireMessage(role: "user", content: .text("hi"), tool_call_id: nil, name: nil, tool_calls: nil)],
            tools: [],
            maxTokens: 32,
            temperature: 0,
            seed: 0,
            noThink: true,
            backendName: "Metal",
            isCancelled: { false },
            onPhase: { box.append($0) },
            onReasoningDelta: { _ in },
            onContentDelta: { _ in }
        )
        XCTAssertEqual(result.content, "Hello!")
        XCTAssertEqual(box.phases, ["loading_model", "reading_prompt"])
    }
    #endif
}

#if !os(Windows)
private final class PhaseMockServer: @unchecked Sendable {
    let port: UInt16
    var baseURL: String { "http://127.0.0.1:\(port)" }
    private let serverFD: Int32
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "phasemock", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 4) == 0 else { close(fd); throw NSError(domain: "phasemock", code: 2) }
        var sin = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        self.port = UInt16(bigEndian: sin.sin_port)
        self.serverFD = fd
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(serverFD, SHUT_RDWR)
        close(serverFD)
    }

    private func acceptLoop() {
        while !lock.withLock({ stopped }) {
            var ca = sockaddr_in()
            var cl = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &ca) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(serverFD, sa, &cl)
                }
            }
            if cfd < 0 { break }
            var buf = [UInt8](repeating: 0, count: 8192)
            _ = read(cfd, &buf, buf.count)
            let body = [
                ": da-phase: loading_model",
                ": da-phase: reading_prompt",
                #"data: {"choices":[{"delta":{"content":"Hello!"}}]}"#,
                #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2,"total_tokens":7}}"#,
                "data: [DONE]",
                "",
            ].joined(separator: "\n\n")
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Desert-Ant-Server: 1\r\nConnection: close\r\n\r\n\(body)"
            _ = resp.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
        }
    }
}
#endif
