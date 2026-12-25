import Foundation
import LLM

/// The places in a prompt that a later prompt can share, in order.
enum PromptPlace: CaseIterable {
    case system, userMessage, toolResult
}

/// Where a model that can't rewind goes back to when a prompt differs from what it holds.
struct RestorePoints<Snapshot> {
    private(set) var points: [(place: PromptPlace, tokens: [Int], snapshot: Snapshot)] = []

    /// Goes back to the latest point that the prompt starts with, and returns how many tokens it holds. The points
    /// behind it go, because the model overwrites what they need.
    mutating func restore(for prompt: [Int], using restore: (Snapshot) throws -> Void) -> Int? {
        while let point = points.last {
            // Something has to be left to read, so an equal prompt doesn't count.
            if prompt.count > point.tokens.count, prompt.starts(with: point.tokens), (try? restore(point.snapshot)) != nil {
                return point.tokens.count
            }
            points.removeLast()
        }
        return nil
    }

    /// Keeps one point per place, so the memory they take has a limit.
    mutating func save(_ place: PromptPlace, _ tokens: [Int], _ snapshot: Snapshot) {
        let order = PromptPlace.allCases.firstIndex(of: place)!
        points.removeAll { PromptPlace.allCases.firstIndex(of: $0.place)! >= order }
        points.append((place, tokens, snapshot))
    }

    mutating func clear() { points = [] }
}

/// The part of a session that prompt reuse needs.
protocol PrefixSession {
    associatedtype Snapshot
    var supportsRewind: Bool { get }
    var position: Int { get }
    func rewind(to newPosition: Int) throws
    func prefill(tokens: [Int], resetCache: Bool) throws
    func savePrefixSnapshot() -> Snapshot?
    func restorePrefixSnapshot(_ snapshot: Snapshot) throws
}

extension LLMSession: PrefixSession {}

/// How much of a prompt the session holds already.
struct PromptReuse {
    /// Tokens the session holds, from an earlier request or read just now. At 0, the session starts over.
    private(set) var held = 0
    /// The part of `held` that an earlier request left behind.
    private(set) var reused = 0
    /// The time spent reading up to `held`.
    private(set) var seconds: Double = 0

    /// Keeps as much of the session as the prompt allows. A model that can't rewind also reads up to each place here and
    /// saves a point, because later prompts often drop the thoughts that follow a message.
    ///
    /// `limit` is the room for a prompt. `tokensUpTo` returns the tokens of the conversation up to a place.
    static func prepare<Session: PrefixSession>(
        _ session: Session, cached: [Int], prompt: [Int], points: inout RestorePoints<Session.Snapshot>,
        limit: Int, tokensUpTo: (PromptPlace) -> [Int]?
    ) -> PromptReuse {
        var reuse = PromptReuse()
        let same = min(zip(cached, prompt).prefix(while: ==).count, prompt.count - 1)
        if same > 0, same == cached.count || (session.supportsRewind && (try? session.rewind(to: same)) != nil) {
            reuse.held = same
        } else if let position = points.restore(for: prompt, using: session.restorePrefixSnapshot) {
            reuse.held = position
        }
        if reuse.held > 0, session.position + prompt.count - reuse.held >= limit { reuse.held = 0 }
        reuse.reused = reuse.held
        if reuse.held == 0 { points.clear() }
        guard !session.supportsRewind, prompt.count < limit else { return reuse }

        let start = Date().timeIntervalSinceReferenceDate
        do {
            for place in PromptPlace.allCases {
                guard let end = tokensUpTo(place) else { continue }
                let position = min(zip(end, prompt).prefix(while: ==).count, prompt.count - 1)
                guard position > reuse.held, place != .system || position == end.count else { continue }
                try session.prefill(tokens: Array(prompt[reuse.held..<position]), resetCache: reuse.held == 0)
                reuse.held = position
                // Without a snapshot there is no reason to read in parts.
                guard let snapshot = session.savePrefixSnapshot() else { break }
                points.save(place, Array(prompt.prefix(position)), snapshot)
            }
        } catch {
            points.clear()
            return PromptReuse()
        }
        reuse.seconds = max(0, Date().timeIntervalSinceReferenceDate - start)
        return reuse
    }
}
