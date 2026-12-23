import Foundation
import Testing
@testable import DesertAntCLI

@Suite("Saved Sessions & Single-Writer Lock")
struct SavedSessionsTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-saved-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeSampleSession(
        in sessionsDir: String,
        sessionId: String,
        cwd: String,
        workspace: String? = nil,
        name: String? = nil,
        model: String = "inkling-2-mini",
        firstUser: String = "Explain Metal KV caching",
        assistant: String = "KV caching keeps past keys and values on the GPU.",
        acquireLock: Bool = false
    ) -> ChatTranscript.Writer {
        let writer = ChatTranscript.Writer(
            sessionId: sessionId,
            cwd: cwd,
            sessionsDirectory: sessionsDir,
            acquireLock: acquireLock
        )
        writer.writeSessionHeader(
            name: name,
            cwd: cwd,
            workspace: workspace,
            workspaceMode: workspace == nil ? nil : "rw",
            model: model,
            displayName: model,
            edition: "silver",
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 65536,
            systemPrompt: nil
        )
        writer.writeUser(text: firstUser)
        writer.writeAssistant(text: assistant)
        writer.writeTurnEnd(
            stopReason: "done",
            usage: ChatTranscript.Usage(
                promptTokens: 20,
                completionTokens: 15,
                totalTokens: 35,
                contextUsed: 35,
                contextWindow: 65536
            )
        )
        return writer
    }

    @Test("da sessions list builds rows with title, folder, model, turns, and openPid")
    func sessionsListRowsAndOpenPid() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsDir = root.appendingPathComponent("sessions").path
        let statusDir = root.appendingPathComponent("status").path
        try FileManager.default.createDirectory(atPath: statusDir, withIntermediateDirectories: true)

        let projectA = root.appendingPathComponent("projA").path
        let projectB = root.appendingPathComponent("projB").path
        try FileManager.default.createDirectory(atPath: projectA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: projectB, withIntermediateDirectories: true)

        let w1 = writeSampleSession(
            in: sessionsDir,
            sessionId: "sess_alpha",
            cwd: projectA,
            workspace: projectA,
            name: nil,
            model: "qwen4-35b-a3b",
            firstUser: "Check the GPU memory budget",
            acquireLock: true
        )
        defer { w1.releaseLock() }

        _ = writeSampleSession(
            in: sessionsDir,
            sessionId: "sess_beta",
            cwd: projectB,
            workspace: projectB,
            name: "Release notes",
            model: "inkling-2-mini",
            firstUser: "Tighten the bullets",
            acquireLock: false
        )

        let rows = Sessions.buildRows(
            sessionsDirectory: sessionsDir,
            statusDirectory: statusDir
        )
        #expect(rows.count == 2)
        let alpha = try #require(rows.first { $0.id == "sess_alpha" })
        #expect(alpha.title == "Check the GPU memory budget")
        #expect(alpha.folder == projectA)
        #expect(alpha.model == "qwen4-35b-a3b")
        #expect(alpha.turns == 1)
        #expect(alpha.openPid == ProcessInfo.processInfo.processIdentifier)

        let beta = try #require(rows.first { $0.id == "sess_beta" })
        #expect(beta.title == "Release notes")
        #expect(beta.folder == projectB)
        #expect(beta.turns == 1)
        #expect(beta.openPid == nil)

        // Folder filter narrows to the matching project cleanly.
        let filtered = Sessions.buildRows(
            sessionsDirectory: sessionsDir,
            statusDirectory: statusDir,
            folderFilter: projectB
        )
        #expect(filtered.map(\.id) == ["sess_beta"])
    }

    @Test("Single-writer lock blocks concurrent acquisition and releases cleanly on rotate")
    func singleWriterLockBlocksAndReleases() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsDir = root.appendingPathComponent("sessions").path
        let statusDir = root.appendingPathComponent("status").path

        let w1 = writeSampleSession(
            in: sessionsDir,
            sessionId: "locked_chat",
            cwd: root.path,
            acquireLock: true
        )
        defer { w1.releaseLock() }

        // A second acquisition (simulated different PID) sees alreadyOpen with holder's PID.
        let second = ChatSessionLock.acquire(
            sessionId: "locked_chat",
            filePath: w1.filePath,
            statusDirectory: statusDir,
            currentPID: ProcessInfo.processInfo.processIdentifier + 999
        )
        if case .alreadyOpen(let pid) = second {
            #expect(pid == ProcessInfo.processInfo.processIdentifier)
        } else {
            Issue.record("Expected alreadyOpen when another handle holds the session lock")
        }

        // Rotating the writer to a new session releases the old lock immediately.
        let oldPath = w1.filePath
        w1.rotate(newSessionId: "fresh_chat", cwd: root.path)
        let afterRotate = ChatSessionLock.acquire(
            sessionId: "locked_chat",
            filePath: oldPath,
            statusDirectory: statusDir,
            currentPID: ProcessInfo.processInfo.processIdentifier + 999
        )
        if case .acquired(let handle) = afterRotate {
            handle.release()
        } else {
            Issue.record("Expected lock acquisition to succeed after prior writer rotated")
        }
    }

    @Test("Forking copies history into a new transcript and leaves the original untouched")
    func forkSessionLeavesOriginalUntouched() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsDir = root.appendingPathComponent("sessions").path

        let orig = writeSampleSession(
            in: sessionsDir,
            sessionId: "orig_chat",
            cwd: root.path,
            name: "Original thread",
            firstUser: "Draft the launch post",
            assistant: "Here is the draft."
        )
        let originalBytes = try Data(contentsOf: URL(fileURLWithPath: orig.filePath))
        let loaded = try #require(ChatTranscript.loadSession(from: orig.filePath))

        let forkedWriter = ChatTranscript.Writer(
            sessionId: "fork_chat",
            cwd: root.path,
            sessionsDirectory: sessionsDir,
            acquireLock: false
        )
        ChatTranscript.writeForkedHistory(
            from: loaded,
            into: forkedWriter,
            name: loaded.name,
            cwd: root.path,
            workspace: root.path,
            workspaceMode: "rw",
            model: loaded.modelID,
            displayName: loaded.modelID,
            edition: loaded.edition,
            thinkingLevel: "on",
            thinkingVisible: false,
            contextWindow: 65536,
            toolsEnabled: true,
            webEnabled: false,
            systemPrompt: loaded.systemPrompt,
            serverURL: nil
        )

        #expect(forkedWriter.filePath != orig.filePath)
        #expect(try Data(contentsOf: URL(fileURLWithPath: orig.filePath)) == originalBytes)
        let forked = try #require(ChatTranscript.loadSession(from: forkedWriter.filePath))
        #expect(forked.id == "fork_chat")
        #expect(forked.name == "Original thread")
        #expect(forked.turns.count == 1)
        #expect(forked.turns[0].userText == "Draft the launch post")
        #expect(forked.turns[0].assistantText == "Here is the draft.")
    }

    @Test("Saved chat history is never automatically pruned or deleted")
    func historyIsNeverDeleted() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionsDir = root.appendingPathComponent("sessions").path

        // Write 35 legacy sessions (> old 30-session prune limit) and verify none are deleted.
        for i in 0..<35 {
            ChatSessionStore.save(
                SavedChatSession(
                    id: "legacy_\(i)",
                    modelID: "qwen3.5-4b",
                    edition: "silver",
                    systemPrompt: nil,
                    turns: [SavedChatTurn(user: "Prompt \(i)", assistant: "Reply \(i)")],
                    updatedAt: TimeInterval(1_700_000_000 + i)
                ),
                directory: sessionsDir
            )
        }
        let all = ChatSessionStore.listLoaded(directory: sessionsDir, limit: nil)
        #expect(all.count == 35)

        // Calling pruneOldFiles does not remove JSONL transcripts either.
        let w = writeSampleSession(in: sessionsDir, sessionId: "keep_me", cwd: root.path)
        ChatTranscript.pruneOldFiles(in: sessionsDir, keep: 0)
        #expect(FileManager.default.fileExists(atPath: w.filePath))
    }
}
