import Foundation
import LLM

struct SavedChatTurn: Codable, Equatable, Sendable {
    let user: String
    let assistant: String
}

struct SavedChatSession: Codable, Equatable, Sendable {
    let id: String
    var modelID: String
    var edition: String
    var systemPrompt: String?
    var turns: [SavedChatTurn]
    var updatedAt: TimeInterval

    var title: String {
        guard let first = turns.first?.user.trimmingCharacters(in: .whitespacesAndNewlines), !first.isEmpty else {
            return "(empty session)"
        }
        let single = first.replacingOccurrences(of: "\n", with: " ")
        return single.count > 64 ? String(single.prefix(63)) + "…" : single
    }
}

enum ChatSessionStore {
    static func defaultDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        (DownloadState.cliCacheBaseDirectory(env: env) as NSString)
            .appendingPathComponent("sessions")
    }

    /// Legacy JSON save helper kept for existing callers and tests.
    static func save(_ session: SavedChatSession, directory: String = defaultDirectory()) {
        guard !session.turns.isEmpty else { return }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let path = (directory as NSString).appendingPathComponent("\(session.id).json")
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(session) {
            try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    /// Lists saved sessions across both live `.jsonl` transcripts and legacy `<id>.json` files,
    /// sorted newest first. Empty JSONL sessions (header only, no user turns yet) are excluded
    /// unless `includeEmpty` is true. Pass `limit: nil` to return every saved session.
    static func listLoaded(
        directory: String = defaultDirectory(),
        limit: Int? = 15,
        includeEmpty: Bool = false,
        folderFilter: String? = nil
    ) -> [ChatTranscript.LoadedSession] {
        var byID: [String: ChatTranscript.LoadedSession] = [:]
        let canonicalFilter: String? = folderFilter.map { canonicalFolderKey($0) }

        func matchesFolder(_ session: ChatTranscript.LoadedSession) -> Bool {
            guard let target = canonicalFilter else { return true }
            if let ws = session.workspace, canonicalFolderKey(ws) == target { return true }
            if let cwd = session.cwd, canonicalFolderKey(cwd) == target { return true }
            return false
        }

        // 1. Live JSONL transcripts (preferred when both JSONL and legacy JSON exist for an id)
        for path in ChatTranscript.discoverTranscriptFiles(in: directory) {
            if let loaded = ChatTranscript.loadSession(from: path) {
                if !includeEmpty && loaded.turns.isEmpty && loaded.compactionSummary == nil { continue }
                guard matchesFolder(loaded) else { continue }
                if let existing = byID[loaded.id] {
                    if loaded.updatedAt > existing.updatedAt {
                        byID[loaded.id] = loaded
                    }
                } else {
                    byID[loaded.id] = loaded
                }
            }
        }

        // 2. Legacy flat `<id>.json` sessions
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(atPath: directory) {
            let dec = JSONDecoder()
            for file in files where file.hasSuffix(".json") {
                let path = (directory as NSString).appendingPathComponent(file)
                guard let data = fm.contents(atPath: path),
                      let legacy = try? dec.decode(SavedChatSession.self, from: data),
                      !legacy.turns.isEmpty else { continue }
                guard byID[legacy.id] == nil else { continue }
                let converted = convertLegacy(legacy, filePath: path)
                guard matchesFolder(converted) else { continue }
                byID[legacy.id] = converted
            }
        }

        let sorted = byID.values.sorted { $0.updatedAt > $1.updatedAt }
        if let limit {
            return Array(sorted.prefix(max(0, limit)))
        }
        return sorted
    }

    /// Finds a specific session by exact id, unique id prefix, or exact session name across all saved chats.
    static func find(
        idOrName query: String,
        directory: String = defaultDirectory()
    ) -> ChatTranscript.LoadedSession? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let all = listLoaded(directory: directory, limit: nil, includeEmpty: true)
        if let exact = all.first(where: { $0.id == needle }) {
            return exact
        }
        let lower = needle.lowercased()
        let prefixMatches = all.filter { $0.id.lowercased().hasPrefix(lower) }
        if prefixMatches.count == 1 {
            return prefixMatches[0]
        }
        if let byName = all.first(where: { $0.name?.lowercased() == lower }) {
            return byName
        }
        return nil
    }

    /// Returns the latest session (JSONL or legacy JSON), optionally preferring a given model.
    static func latestLoaded(
        forModel modelID: String? = nil,
        directory: String = defaultDirectory()
    ) -> ChatTranscript.LoadedSession? {
        let all = listLoaded(directory: directory, limit: 50)
        if let modelID {
            return all.first { $0.modelID == modelID } ?? all.first
        }
        return all.first
    }

    /// Backward-compatible projection for callers expecting `SavedChatSession`.
    static func list(directory: String = defaultDirectory(), limit: Int = 15) -> [SavedChatSession] {
        listLoaded(directory: directory, limit: limit).map { loaded in
            SavedChatSession(
                id: loaded.id,
                modelID: loaded.modelID,
                edition: loaded.edition,
                systemPrompt: loaded.systemPrompt,
                turns: loaded.turns.map { SavedChatTurn(user: $0.userText, assistant: $0.assistantText) },
                updatedAt: loaded.updatedAt
            )
        }
    }

    static func latest(forModel modelID: String? = nil, directory: String = defaultDirectory()) -> SavedChatSession? {
        guard let loaded = latestLoaded(forModel: modelID, directory: directory) else { return nil }
        return SavedChatSession(
            id: loaded.id,
            modelID: loaded.modelID,
            edition: loaded.edition,
            systemPrompt: loaded.systemPrompt,
            turns: loaded.turns.map { SavedChatTurn(user: $0.userText, assistant: $0.assistantText) },
            updatedAt: loaded.updatedAt
        )
    }

    private static func convertLegacy(_ legacy: SavedChatSession, filePath: String) -> ChatTranscript.LoadedSession {
        ChatTranscript.LoadedSession(
            id: legacy.id,
            filePath: filePath,
            isLegacyJSON: true,
            name: nil,
            cwd: nil,
            workspace: nil,
            workspaceMode: nil,
            modelID: legacy.modelID,
            displayName: nil,
            edition: legacy.edition,
            thinkingLevel: nil,
            thinkingVisible: nil,
            contextWindow: nil,
            systemPrompt: legacy.systemPrompt,
            turns: legacy.turns.map {
                ChatTranscript.ReconstructedTurn(
                    userText: $0.user,
                    assistantText: $0.assistant,
                    transcriptMessages: [.user($0.user), .assistant($0.assistant)]
                )
            },
            createdAt: legacy.updatedAt,
            updatedAt: legacy.updatedAt
        )
    }

    private static func canonicalFolderKey(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        #if os(macOS) || os(Windows)
        return resolved.lowercased()
        #else
        return resolved
        #endif
    }
}
