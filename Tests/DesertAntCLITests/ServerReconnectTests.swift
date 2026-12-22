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

    func testAntStatusCopyAndInPlaceLabelRotation() throws {
        for phase in [AntStatusCopy.Phase.readingPrompt, .readingResults, .thinking] {
            let list = AntStatusCopy.phrases(for: phase)
            XCTAssertGreaterThanOrEqual(list.count, 6)
            XCTAssertEqual(Set(list).count, list.count)
            for phrase in list {
                XCTAssertFalse(phrase.isEmpty)
                XCTAssertLessThanOrEqual(phrase.count, 12, "Keep ant status label compact: \(phrase)")
                XCTAssertFalse(phrase.contains(" "), "Expected compact single-word label: \(phrase)")
                XCTAssertFalse(phrase.contains("\u{2014}"))
                XCTAssertFalse(phrase.contains("\u{2013}"))
            }
            let first = AntStatusCopy.initialPhrase(for: phase, seed: 0)
            let second = AntStatusCopy.nextPhrase(for: phase, after: first.index)
            XCTAssertNotEqual(first.phrase, second.phrase)
        }

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-ant-rot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = ChatStatusFile.Writer(pid: 42425, directory: dir.path)
        defer { writer.remove() }
        writer.beginTurn(state: .readingPrompt, label: "Scouting")
        let initialPhaseStart = writer.currentSnapshot().phaseStartedAt
        writer.updateLabel("Foraging", expectedState: .readingPrompt)
        XCTAssertEqual(writer.currentSnapshot().label, "Foraging")
        XCTAssertEqual(writer.currentSnapshot().phaseStartedAt, initialPhaseStart)

        // Stale rotation after state moved on must be ignored.
        writer.setPhase(.responding, label: "Responding")
        writer.updateLabel("Tunnelling", expectedState: .readingPrompt)
        XCTAssertEqual(writer.currentSnapshot().label, "Responding")
    }

    func testAttachedMediaFileAllowedReadOnlyWithoutExposingSiblingsOrSecrets() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("da-attach-scope-\(UUID().uuidString)", isDirectory: true)
        let wsDir = base.appendingPathComponent("workspace", isDirectory: true)
        let extDir = base.appendingPathComponent("swarm-cache", isDirectory: true)
        let uploadsDir = base.appendingPathComponent("uploads", isDirectory: true)
        try fm.createDirectory(at: wsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: extDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }

        let attachedImg = extDir.appendingPathComponent("image-1.png")
        let siblingImg = extDir.appendingPathComponent("image-2.png")
        let secretFile = extDir.appendingPathComponent(".env")
        let nonImageTarget = extDir.appendingPathComponent("passwd")
        let fakeSymlink = extDir.appendingPathComponent("fake.png")
        try Data("png1".utf8).write(to: attachedImg)
        try Data("png2".utf8).write(to: siblingImg)
        try Data("SECRET=1".utf8).write(to: secretFile)
        try Data("root:x:0:0".utf8).write(to: nonImageTarget)
        try fm.createSymbolicLink(at: fakeSymlink, withDestinationURL: nonImageTarget)

        let ws = try WorkspaceScope(directory: wsDir.path, writable: true)
        let allowedKey = try XCTUnwrap(
            WorkspaceScope.canonicalAllowedFilePath(attachedImg.path, requireExtensions: ChatImageAttachments.supportedExtensions)
        )
        XCTAssertNil(WorkspaceScope.canonicalAllowedFilePath(secretFile.path))
        XCTAssertNil(WorkspaceScope.canonicalAllowedFilePath(extDir.path))
        XCTAssertNil(
            WorkspaceScope.canonicalAllowedFilePath(fakeSymlink.path, requireExtensions: ChatImageAttachments.supportedExtensions)
        )

        let allowed: Set<String> = [allowedKey]
        let eyeAttached = ParsedToolCall(id: "c1", name: "desertant_eye", arguments: .object(["path": .string(attachedImg.path)]))
        XCTAssertNil(SpecialistToolRegistry.scopeViolation(call: eyeAttached, workspace: ws, uploadsDir: uploadsDir, allowedFiles: allowed))

        let eyeSibling = ParsedToolCall(id: "c2", name: "desertant_eye", arguments: .object(["path": .string(siblingImg.path)]))
        XCTAssertNotNil(SpecialistToolRegistry.scopeViolation(call: eyeSibling, workspace: ws, uploadsDir: uploadsDir, allowedFiles: allowed))

        // Writes remain strictly confined to workspace even for attached file paths.
        let writeOutside = ParsedToolCall(
            id: "c3",
            name: "desertant_clear",
            arguments: .object(["path": .string(attachedImg.path), "output": .string(attachedImg.path)])
        )
        XCTAssertNotNil(SpecialistToolRegistry.scopeViolation(call: writeOutside, workspace: ws, uploadsDir: uploadsDir, allowedFiles: allowed))
    }
}
