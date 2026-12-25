import Foundation

/// Decides whether a prompt continues the text a server already holds. The parts between special
/// tokens have to be the same text, the same JSON, or the same tool call with its parameters in another order.
enum PromptContinuation {
    static func rest(of wanted: String, after held: String) -> String? {
        if wanted.hasPrefix(held) { return String(wanted.dropFirst(held.count)) }
        let have = parts(held), want = parts(wanted)
        guard !have.isEmpty, have.count <= want.count else { return nil }
        for (index, part) in have.enumerated() where part != want[index] {
            if isSpecial(part) || isSpecial(want[index]) { return nil }
            // A reply that was cut off continues in the middle of a part.
            if index == have.count - 1, want[index].hasPrefix(part) {
                return String(want[index].dropFirst(part.count)) + want[(index + 1)...].joined()
            }
            guard isSame(part, want[index]) else { return nil }
        }
        return want[have.count...].joined()
    }

    private static func isSpecial(_ part: Substring) -> Bool { part.hasPrefix("<|") && part.hasSuffix("|>") }

    private static func isSame(_ a: Substring, _ b: Substring) -> Bool {
        if a.trimmingCharacters(in: .whitespacesAndNewlines) == b.trimmingCharacters(in: .whitespacesAndNewlines) { return true }
        if let x = json(a), let y = json(b) { return x == y }
        guard let x = ParameterTags(a), let y = ParameterTags(b) else { return false }
        return x == y
    }

    private static func json(_ value: some StringProtocol) -> NSObject? {
        // Qwen writes each value on a line of its own.
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.first == "{" || text.first == "[" else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSObject
    }

    /// Tool calls with one tag per parameter, as Muse and Qwen write them.
    private struct ParameterTags: Equatable {
        private var around = ""
        private var values: [String: NSObject] = [:]

        init?(_ part: Substring) {
            let pattern = /<atem:parameter\s+name="([^"]+)"\s*>([\s\S]*?)<\/atem:parameter>|<parameter=([^>\n]+)>([\s\S]*?)<\/parameter>/
            var end = part.startIndex, call = 0
            for match in part.matches(of: pattern) {
                let between = part[end..<match.range.lowerBound]
                call += between.components(separatedBy: "<atem:invoke").count + between.components(separatedBy: "<function=").count - 2
                around += between.filter { !$0.isWhitespace }
                guard let name = match.output.1 ?? match.output.3, let value = match.output.2 ?? match.output.4 else { return nil }
                let key = "\(call) \(name)"
                guard values[key] == nil else { return nil }
                values[key] = json(value) ?? String(value) as NSString
                end = match.range.upperBound
            }
            guard !values.isEmpty else { return nil }
            around += part[end...].filter { !$0.isWhitespace }
        }
    }

    private static func parts(_ text: String) -> [Substring] {
        var out: [Substring] = []
        var start = text.startIndex, from = text.startIndex
        while let open = text.range(of: "<|", range: from..<text.endIndex) {
            guard let close = text.range(of: "|>", range: open.upperBound..<text.endIndex) else { break }
            let name = text[open.upperBound..<close.lowerBound]
            guard !name.isEmpty, name.count <= 40, name.allSatisfy({ $0.isLetter || $0 == "_" }) else {
                from = open.upperBound
                continue
            }
            if start < open.lowerBound { out.append(text[start..<open.lowerBound]) }
            out.append(text[open.lowerBound..<close.upperBound])
            start = close.upperBound
            from = start
        }
        if start < text.endIndex { out.append(text[start...]) }
        return out
    }
}
