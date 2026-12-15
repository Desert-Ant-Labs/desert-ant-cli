import Foundation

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
    static func defaultDirectory() -> String {
        ((userHomeDirectory() as NSString)
            .appendingPathComponent(".cache/desert-ant") as NSString)
            .appendingPathComponent("sessions")
    }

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
        prune(directory: directory, keep: 30)
    }

    static func list(directory: String = defaultDirectory(), limit: Int = 15) -> [SavedChatSession] {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        let dec = JSONDecoder()
        var sessions: [SavedChatSession] = []
        for file in files where file.hasSuffix(".json") {
            let path = (directory as NSString).appendingPathComponent(file)
            if let data = fm.contents(atPath: path),
               let session = try? dec.decode(SavedChatSession.self, from: data),
               !session.turns.isEmpty {
                sessions.append(session)
            }
        }
        sessions.sort { $0.updatedAt > $1.updatedAt }
        return Array(sessions.prefix(limit))
    }

    static func latest(forModel modelID: String? = nil, directory: String = defaultDirectory()) -> SavedChatSession? {
        let all = list(directory: directory, limit: 30)
        if let modelID {
            return all.first { $0.modelID == modelID } ?? all.first
        }
        return all.first
    }

    private static func prune(directory: String, keep: Int) {
        let fm = FileManager.default
        let all = list(directory: directory, limit: 200)
        guard all.count > keep else { return }
        for old in all.dropFirst(keep) {
            let path = (directory as NSString).appendingPathComponent("\(old.id).json")
            try? fm.removeItem(atPath: path)
        }
    }
}
