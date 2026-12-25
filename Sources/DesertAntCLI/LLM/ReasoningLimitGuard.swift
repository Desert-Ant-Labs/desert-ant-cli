import Foundation

/// Ends a reply that keeps thinking, on the server. Stopping there instead of closing the
/// connection leaves the client with every token the model wrote, so the next request can
/// reuse all of it. The reply ends with a sentence when one comes along soon enough.
struct ReasoningLimit {
    static let finishReason = "reasoning_limit"
    static let slack = 150

    let tokens: Int?
    private var count = 0
    private(set) var hit = false

    init(tokens: Int?) {
        self.tokens = tokens
    }

    /// Called once for each piece of streamed thinking, which is about one token.
    mutating func isReached(after piece: String) -> Bool {
        count += 1
        guard let tokens, count >= tokens, let last = piece.last, !last.isWhitespace else { return false }
        hit = ".!?".contains(last) || count >= tokens + Self.slack
        return hit
    }

    static let shortest = 2_000

    /// How long a thought can get: leave room in the context window to emit the action.
    static func tokens(modelID: String = "", contextWindow: Int, used: Int) -> Int {
        HarnessEngine.reasoningBudgetTokens(modelID: modelID, contextWindow: contextWindow, used: used)
    }
}
