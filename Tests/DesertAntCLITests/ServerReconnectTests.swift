import Foundation
import XCTest
@testable import DesertAntCLI

final class ServerReconnectTests: XCTestCase {
    private func makeHealth(contextWindow: Int = 1_048_576) throws -> ServeDiscovery.HealthResponse {
        let json = """
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "Desert Ant Silver",
          "backend": "Metal",
          "context_window": \(contextWindow),
          "max_context_window": 1048576,
          "context_mode": "auto",
          "warmed": true
        }
        """
        return try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: Data(json.utf8))
    }

    func testWaitingForServerStatusFileState() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-wait-srv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let serverURL = "http://127.0.0.1:8080"
        let writer = ChatStatusFile.Writer(pid: 42424, directory: dir.path)
        defer { writer.remove() }

        writer.updateMetadata(server: serverURL)
        writer.beginTurn(state: .waitingForServer, label: "Waiting for server", detail: serverURL)

        let path = ChatStatusFile.filePath(pid: 42424, directory: dir.path)
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let snap = try JSONDecoder().decode(ChatStatusFile.Snapshot.self, from: data)
        XCTAssertEqual(snap.state, .waitingForServer)
        XCTAssertEqual(snap.state.rawValue, "waiting_for_server")
        XCTAssertTrue(snap.working)
        XCTAssertTrue(ChatStatusFile.State.waitingForServer.advancesProgressOnHeartbeat)
        XCTAssertEqual(snap.label, "Waiting for server")
        XCTAssertEqual(snap.detail, serverURL)
        XCTAssertEqual(snap.server, serverURL)
    }

    func testWaitForServerRecoversAfterTransientFailures() async throws {
        let expected = try makeHealth()
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
        }
        let counter = Counter()
        let recovered = await ServeDiscovery.waitForServer(
            baseURL: "http://127.0.0.1:8080",
            maxWaitSeconds: 2.0,
            pollIntervalMs: 15,
            probe: { _ in
                counter.next() >= 3 ? expected : nil
            }
        )
        XCTAssertEqual(recovered, expected)
        XCTAssertEqual(counter.value, 3)
    }

    func testWaitForServerRespectsCancellationAndTimeout() async {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            var cancelled = false
            var probes = 0
            func bump() -> Int { lock.withLock { probes += 1; return probes } }
            func cancel() { lock.withLock { cancelled = true } }
            func isCancelled() -> Bool { lock.withLock { cancelled } }
        }
        let flag = Flag()
        let cancelledRes = await ServeDiscovery.waitForServer(
            baseURL: "http://127.0.0.1:8080",
            maxWaitSeconds: 5.0,
            pollIntervalMs: 15,
            isCancelled: { flag.isCancelled() },
            probe: { _ in
                if flag.bump() >= 2 { flag.cancel() }
                return nil
            }
        )
        XCTAssertNil(cancelledRes)
        XCTAssertEqual(flag.probes, 2)

        let timedOut = await ServeDiscovery.waitForServer(
            baseURL: "http://127.0.0.1:8080",
            maxWaitSeconds: 0.05,
            pollIntervalMs: 15,
            probe: { _ in nil }
        )
        XCTAssertNil(timedOut)
    }

    func testConnectionLostErrorFormatting() {
        let err = ServeChatClient.ConnectionLostError(hadPartialOutput: false, reason: "Could not connect to the server.")
        XCTAssertFalse(err.hadPartialOutput)
        XCTAssertTrue(err.description.hasPrefix("Lost connection to Desert Ant server:"))
    }
}
