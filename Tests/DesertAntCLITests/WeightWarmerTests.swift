import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import DesertAntCLI

final class WeightWarmerTests: XCTestCase {

    func testWarmFileReportsProgressHonorsCapAndCancellation() throws {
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

        // Respects maxBytes cap cleanly.
        var cappedLast: (UInt64, UInt64)?
        let cappedOK = WeightWarmer.warmFile(
            at: tmp.path,
            maxBytes: 256 * 1024,
            chunkBytes: 128 * 1024,
            onProgress: { warmed, total in cappedLast = (warmed, total) }
        )
        XCTAssertTrue(cappedOK)
        XCTAssertEqual(cappedLast?.0, 256 * 1024)
        XCTAssertEqual(cappedLast?.1, 256 * 1024)

        // Cancellation exits cleanly with false.
        let cancelled = WeightWarmer.warmFile(
            at: tmp.path,
            chunkBytes: 64 * 1024,
            shouldCancel: { true }
        )
        XCTAssertFalse(cancelled)
    }

    func testSafeBackgroundWarmBytesReservesRAMHeadroom() {
        let gib: UInt64 = 1_073_741_824
        // 22 GB weights on 32 GB RAM -> 32 - 6 = 26 GB cap -> full 22 GB warms cleanly.
        XCTAssertEqual(
            WeightWarmer.safeBackgroundWarmBytes(fileSizeBytes: 22 * gib, physicalMemoryBytes: 32 * gib),
            22 * gib
        )
        // 29 GB weights on 32 GB RAM -> capped to 26 GB so macOS keeps 6 GB headroom.
        XCTAssertEqual(
            WeightWarmer.safeBackgroundWarmBytes(fileSizeBytes: 29 * gib, physicalMemoryBytes: 32 * gib),
            26 * gib
        )
        // Edge cases: zero file size returns 0; unknown RAM (0) returns full file size.
        XCTAssertEqual(
            WeightWarmer.safeBackgroundWarmBytes(fileSizeBytes: 0, physicalMemoryBytes: 32 * gib),
            0
        )
        XCTAssertEqual(
            WeightWarmer.safeBackgroundWarmBytes(fileSizeBytes: 8 * gib, physicalMemoryBytes: 0),
            8 * gib
        )
    }

    func testMemoryHeadroomWarningTriggersWhenLittleRAMRemains() {
        let gib: UInt64 = 1_073_741_824
        let warn = WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 24 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: false
        )
        XCTAssertNotNil(warn)
        XCTAssertTrue(warn?.contains("--keep-warm") == true)

        let keepWarmNote = WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 24 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: true
        )
        XCTAssertNotNil(keepWarmNote)
        XCTAssertTrue(keepWarmNote?.contains("--keep-warm") == true)

        // 4 GB weights on 32 GB RAM -> 28 GB headroom -> no warning
        XCTAssertNil(WeightWarmer.memoryHeadroomWarning(
            fileSizeBytes: 4 * gib,
            physicalMemoryBytes: 32 * gib,
            keepWarm: false
        ))
    }

    func testHealthResponseIsLoadingModelIsStrictlyDeterministic() throws {
        let warmingJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": false,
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

        let readyJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": true
        }
        """.utf8)
        let ready = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: readyJSON)
        XCTAssertFalse(ready.isLoadingModel)

        // When phase is reading_prompt, never falsely report loading even if warming was still populated.
        let readingJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": false,
          "phase": "reading_prompt",
          "warming": {
            "model": "qwen4-35b-a3b",
            "display_name": "Qwen4 35B-A3B",
            "bytes_warmed": 500,
            "bytes_total": 2000,
            "percent": 25,
            "elapsed_ms": 600
          }
        }
        """.utf8)
        let reading = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: readingJSON)
        XCTAssertFalse(reading.isLoadingModel)
        XCTAssertTrue(reading.matches(modelID: "qwen4-35b-a3b", editionSlug: "silver"))
        XCTAssertFalse(reading.matches(modelID: "qwen4-35b-a3b", editionSlug: "standard"))
        XCTAssertFalse(reading.matches(modelID: "gemma-4-e4b", editionSlug: "silver"))

        // Idle server with no active loading/warming never falsely triggers loading_model.
        let idleJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 32768,
          "warmed": false
        }
        """.utf8)
        let idle = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: idleJSON)
        XCTAssertFalse(idle.isLoadingModel)

        let coldFirstTurnJSON = Data("""
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": 1048576,
          "warmed": false,
          "phase": "warming_model",
          "weight_bytes": 24239964160
        }
        """.utf8)
        let cold = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: coldFirstTurnJSON)
        XCTAssertTrue(cold.isLoadingModel)
        XCTAssertEqual(cold.weightBytes, 24_239_964_160)
    }

    func testWorkingLineFormatsLoadingModelPhaseForSwarm() {
        let line = ChatChrome.formatWorkingLine(
            frame: "⠋",
            detail: "loading model",
            elapsedSeconds: 34,
            tokenCount: 0,
            queuedCount: 0,
            maxWidth: 80,
            palette: Palette(enabled: false)
        )
        XCTAssertEqual(line, "── ⠋ Working · loading model · 34s ──")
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

    func testChatStatusFileFormatsHumanReadableToolSummaries() {
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "workspace_edit_file",
                arguments: .object(["path": .string("src/test_stats.py"), "edits": .array([])])
            ),
            "Editing test_stats.py"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "workspace_write_file",
                arguments: .object(["path": .string("notes.md"), "append": .bool(true)])
            ),
            "Appending to notes.md"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "workspace_read_file",
                arguments: .object(["path": .string("README.md")])
            ),
            "Reading README.md"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "workspace_search_files",
                arguments: .object(["query": .string("median"), "symbols": .bool(true)])
            ),
            "Finding symbols for median"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "workspace_git",
                arguments: .object(["action": .string("diff"), "path": .string("stats.py")])
            ),
            "Running git diff on stats.py"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "web_fetch",
                arguments: .object(["url": .string("https://docs.python.org/3/library/statistics.html")])
            ),
            "Fetching docs.python.org"
        )
        XCTAssertEqual(
            ChatStatusFile.formatToolSummary(
                name: "redact",
                arguments: .object(["text": .string("John Doe")])
            ),
            "Running Redact"
        )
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
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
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
        shutdown(serverFD, Int32(SHUT_RDWR))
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
            shutdown(cfd, Int32(SHUT_WR))
            close(cfd)
        }
    }
}
#endif
