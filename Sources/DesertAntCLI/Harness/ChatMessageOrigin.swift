import Foundation
import LLM

/// Tells what the user wrote apart from what the harness adds to the chat under the user's name:
/// reminders, checks, and the workspace details before the first message.
final class ChatMessageOrigin: @unchecked Sendable {
    static let shared = ChatMessageOrigin()

    private let lock = NSLock()
    private var written: [String: String] = [:]

    func note(_ text: String) -> LLMMessage {
        lock.withLock { written[text] = "" }
        return .user(text)
    }

    func record(_ content: String, writtenByUser text: String) {
        lock.withLock { written[content] = text }
    }

    func merge(_ origins: [String: String]) {
        guard !origins.isEmpty else { return }
        lock.withLock {
            for (k, v) in origins {
                written[k] = v
            }
        }
    }

    func snapshot() -> [String: String] {
        lock.withLock { written }
    }

    func clear() {
        lock.withLock { written.removeAll() }
    }

    /// What the user wrote in this message, or nil when it's all from the harness.
    func userText(of content: String) -> String? {
        let overrides = lock.withLock { written }
        if let text = overrides[content] { return text.isEmpty ? nil : text }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return content
    }
}
