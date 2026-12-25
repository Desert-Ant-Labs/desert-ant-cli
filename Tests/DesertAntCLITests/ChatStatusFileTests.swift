import Foundation
import XCTest
@testable import DesertAntCLI

final class ChatStatusFileTests: XCTestCase {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-status-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func readSnapshot(at path: String) throws -> ChatStatusFile.Snapshot {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try JSONDecoder().decode(ChatStatusFile.Snapshot.self, from: data)
    }

    func testLifecycleWritesAtomicStatusWithMillisecondTimestampsToolPromptQueueAndCleanup() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Leftover dead-PID status file gets automatically reaped on writer init.
        let stalePath = (dir.path as NSString).appendingPathComponent("999999.json")
        try Data("{}".utf8).write(to: URL(fileURLWithPath: stalePath))

        let writer = ChatStatusFile.Writer(
            pid: 42424,
            directory: dir.path,
            minStreamingIntervalMs: 0,
            heartbeatSeconds: 0,
            installSignalCleanup: false
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: stalePath))

        // 1. Metadata + startup loading progress
        writer.updateMetadata(
            sessionId: "ses_abc123",
            transcript: "/tmp/ses_abc123.jsonl",
            dir: .some("/Users/pv/DesertAnt"),
            name: .some("da-marketing"),
            server: "http://127.0.0.1:8080",
            model: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            edition: "Silver",
            contextUsed: 0,
            contextWindow: 32768
        )
        writer.updateStartupProgress(fraction: 0.45, rawLabel: "Loading Qwen4 35B-A3B")

        let loadSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(loadSnap.schema, 1)
        XCTAssertEqual(loadSnap.pid, 42424)
        XCTAssertEqual(loadSnap.sessionId, "ses_abc123")
        XCTAssertEqual(loadSnap.transcript, "/tmp/ses_abc123.jsonl")
        XCTAssertEqual(loadSnap.dir, "/Users/pv/DesertAnt")
        XCTAssertEqual(loadSnap.name, "da-marketing")
        XCTAssertEqual(loadSnap.server, "http://127.0.0.1:8080")
        XCTAssertEqual(loadSnap.state, .loadingModel)
        XCTAssertTrue(loadSnap.working)
        XCTAssertEqual(loadSnap.label, "Loading Qwen4 35B-A3B")
        XCTAssertEqual(loadSnap.detail, "45%")
        XCTAssertEqual(loadSnap.progress ?? -1, 0.45, accuracy: 0.001)
        XCTAssertGreaterThan(loadSnap.updatedAt, 1_000_000_000_000) // epoch ms!

        // 2. Turn start + streaming + queued messages
        writer.beginTurn(state: .readingPrompt, label: "Reading prompt")
        writer.setQueued(["Also check README.md"])
        writer.updateStreaming(state: .responding, label: "Responding", tokens: 128)

        let streamSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(streamSnap.state, .responding)
        XCTAssertEqual(streamSnap.tokens, 128)
        XCTAssertEqual(streamSnap.queued, ["Also check README.md"])
        XCTAssertNotNil(streamSnap.turnStartedAt)
        XCTAssertNotNil(streamSnap.phaseStartedAt)
        XCTAssertNotNil(streamSnap.lastProgressAt)

        // 3. Tool call with callId + structured approval prompt with untruncated diff lines
        writer.beginTool(callId: "call_77", name: "workspace_edit_file", summary: "workspace_edit_file(README.md)")
        let toolSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(toolSnap.state, .runningTool)
        XCTAssertEqual(toolSnap.tool?.callId, "call_77")
        XCTAssertEqual(toolSnap.tool?.name, "workspace_edit_file")

        let previewLines: [ToolPreviewLine] = [
            ToolPreviewLine(kind: .context, lineNumber: 3, text: "line three"),
            ToolPreviewLine(kind: .removed, lineNumber: 4, text: "old very long line that stays completely intact without terminal wrapping"),
            ToolPreviewLine(kind: .added, lineNumber: 4, text: "new very long line that stays completely intact without terminal wrapping"),
            ToolPreviewLine(kind: .meta, lineNumber: nil, text: "..."),
        ]
        let diffLines = ChatStatusFile.makeDiffLines(from: previewLines)
        XCTAssertEqual(diffLines.count, 4)
        XCTAssertEqual(diffLines[0], ChatStatusFile.DiffLine(op: " ", line: 3, text: "line three"))
        XCTAssertEqual(diffLines[1].op, "-")
        XCTAssertEqual(diffLines[2].op, "+")
        XCTAssertEqual(diffLines[3], ChatStatusFile.DiffLine(op: "gap", line: nil, text: nil))

        let options = ChatStatusFile.makePromptOptions(from: ["y yes", "a yes to README.md for this session", "n no"])
        writer.setPrompt(ChatStatusFile.ActivePrompt(
            kind: "approval",
            callId: "call_77",
            question: "? Edit README.md (+1 -1 lines)",
            options: options.map { ChatStatusFile.PromptOption(key: $0.key, label: $0.label.lowercased()) },
            file: "README.md",
            context: nil,
            diff: diffLines
        ))
        let promptSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(promptSnap.state, .awaitingApproval)
        XCTAssertFalse(promptSnap.working)
        XCTAssertEqual(promptSnap.label, "Edit README.md (+1 -1 lines)")
        XCTAssertEqual(promptSnap.prompt?.kind, "approval")
        XCTAssertEqual(promptSnap.prompt?.callId, "call_77")
        XCTAssertEqual(promptSnap.prompt?.question, "Edit README.md (+1 -1 lines)")
        XCTAssertEqual(promptSnap.prompt?.options.map(\.key), ["y", "a", "n"])
        XCTAssertEqual(promptSnap.prompt?.options.map(\.label), ["Yes", "Yes to readme.md for this session", "No"])
        XCTAssertEqual(promptSnap.prompt?.diff?.count, 4)

        // 4. Error + notice, then idle, then exit removal
        writer.setError("Can't reach the shared server at http://127.0.0.1:8080")
        let errSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(errSnap.state, .error)
        XCTAssertFalse(errSnap.working)
        XCTAssertEqual(errSnap.notice, "Can't reach the shared server at http://127.0.0.1:8080")

        writer.setIdle(contextUsed: 4120, contextWindow: 32768)
        let idleSnap = try readSnapshot(at: writer.path)
        XCTAssertEqual(idleSnap.state, .idle)
        XCTAssertFalse(idleSnap.working)
        XCTAssertNil(idleSnap.tool)
        XCTAssertNil(idleSnap.prompt)
        XCTAssertEqual(idleSnap.contextUsed, 4120)

        writer.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: writer.path))
    }

    func testARunningCheckLeavesTheChatIdle() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = ChatStatusFile.Writer(pid: 42425, directory: dir.path, minStreamingIntervalMs: 0, heartbeatSeconds: 0, installSignalCleanup: false)
        writer.updateMetadata(checkEnabled: true)
        writer.setIdle()
        XCTAssertNil(try readSnapshot(at: writer.path).check)

        writer.setCheck(ChatStatusFile.ActiveCheck(turnId: "t_1", files: ["out.json"], phase: "running"))
        let running = try readSnapshot(at: writer.path)
        XCTAssertEqual(running.check, ChatStatusFile.ActiveCheck(turnId: "t_1", files: ["out.json"], phase: "running"))
        XCTAssertEqual(running.checkEnabled, true)
        XCTAssertEqual(running.state, .idle)
        XCTAssertFalse(running.working)

        writer.setCheck(nil)
        XCTAssertNil(try readSnapshot(at: writer.path).check)
    }

    func testCapabilitiesAndDoctorExposeStatusFileAndStatusDirectory() {
        let caps = ChatSlashCommands.capabilities()
        XCTAssertTrue(caps.features.statusFile)
        XCTAssertEqual(caps.statusSchemaVersion, 1)
        XCTAssertTrue(caps.statusDirectory.hasSuffix("/status"))

        let report = Doctor.buildReport()
        XCTAssertTrue(report.statusDir.hasSuffix("/status"))
    }

    func testContextCapMetadataAndHealthDecoding() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-status-ctx-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = ChatStatusFile.Writer(pid: 55112, directory: dir.path, heartbeatSeconds: 0, installSignalCleanup: false)
        let rawLegacyNote = "Context is 139264 tokens, not the model's 1048576-token maximum: the model and its KV caches at 1048576 tokens need 36.8GB, more than this GPU's 26.8GB Metal working set"
        let formattedLegacy = ChatChrome.formatContextNote(rawLegacyNote)
        XCTAssertEqual(
            formattedLegacy,
            "The model and its context cache at 1M tokens need 36.8GB, more than the 26.8GB of available GPU memory."
        )
        let rawNewNote = "Context is 139264 tokens, not the model's 1048576-token maximum: at 1048576 tokens the model and its context cache need 36.8GB, more than the 26.8GB of available GPU memory"
        let formattedNote = ChatChrome.formatContextNote(rawNewNote)
        XCTAssertEqual(
            formattedNote,
            "At 1M tokens the model and its context cache need 36.8GB, more than the 26.8GB of available GPU memory."
        )
        // Formatting is idempotent.
        XCTAssertEqual(ChatChrome.formatContextNote(formattedNote), formattedNote)
        let note = try XCTUnwrap(formattedNote)
        writer.updateMetadata(
            contextWindow: 139_264,
            maxContextWindow: .some(1_048_576),
            contextNote: .some(note)
        )
        let capped = try readSnapshot(at: writer.path)
        XCTAssertEqual(capped.contextWindow, 139_264)
        XCTAssertEqual(capped.maxContextWindow, 1_048_576)
        XCTAssertEqual(capped.contextNote, note)

        // Switching to a model that fits full native context clears contextNote.
        writer.updateMetadata(
            contextWindow: 262_144,
            maxContextWindow: .some(262_144),
            contextNote: .some(nil)
        )
        let uncapped = try readSnapshot(at: writer.path)
        XCTAssertEqual(uncapped.contextWindow, 262_144)
        XCTAssertEqual(uncapped.maxContextWindow, 262_144)
        XCTAssertNil(uncapped.contextNote)

        XCTAssertEqual(ChatChrome.formatContextWindow(139_264, maxContextLength: 1_048_576), "136K/1M ctx")
        XCTAssertEqual(ChatChrome.formatContextWindow(1_048_576, maxContextLength: 1_048_576), "1M ctx")
        XCTAssertEqual(ChatChrome.formatContextWindow(262_144, maxContextLength: nil), "256K ctx")

        let json = """
        {
          "status": "ok",
          "model": "qwen4-35b-a3b",
          "edition": "desertAntSilver",
          "backend": "Metal",
          "context_window": 139264,
          "max_context_window": 1048576,
          "context_note": "\(note)"
        }
        """
        let decoded = try JSONDecoder().decode(ServeDiscovery.HealthResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.contextWindow, 139_264)
        XCTAssertEqual(decoded.maxContextWindow, 1_048_576)
        XCTAssertEqual(decoded.contextNote, note)
    }

    func testSetContextUpdatesLiveContextUsedMidTurnWithoutLeavingWorkingState() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let writer = ChatStatusFile.Writer(
            pid: 4242,
            directory: dir.path,
            minStreamingIntervalMs: 0,
            heartbeatSeconds: 0,
            installSignalCleanup: false
        )
        writer.setPhase(.thinking, label: "Thinking")
        writer.setContext(used: 18_500, window: 1_048_576)
        let midTurn = try readSnapshot(at: writer.path)
        XCTAssertEqual(midTurn.state, ChatStatusFile.State.thinking)
        XCTAssertTrue(midTurn.working)
        XCTAssertEqual(midTurn.contextUsed, 18_500)
        XCTAssertEqual(midTurn.contextWindow, 1_048_576)

        writer.setPhase(.compacting, label: "Compacting")
        writer.setContext(used: 9_200, window: 1_048_576)
        let postCompact = try readSnapshot(at: writer.path)
        XCTAssertEqual(postCompact.state, ChatStatusFile.State.compacting)
        XCTAssertTrue(postCompact.working)
        XCTAssertEqual(postCompact.contextUsed, 9_200)
    }
}
