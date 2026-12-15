import ArgumentParser
import Foundation

/// The root command defaults to the hidden `home` screen, which takes no arguments, so a
/// mistyped command would otherwise fail with that screen's usage. This names the
/// command the person most likely meant instead.
enum CommandSuggestion {
    /// The message for a first argument that is no command, or nil when it is one.
    static func message(for arguments: [String], commands: [ParsableCommand.Type]) -> String? {
        guard let word = arguments.first, !word.hasPrefix("-") else { return nil }
        var names: [String] = ["help"]
        var visible: [String] = []
        for command in commands {
            let configuration = command.configuration
            guard let name = configuration.commandName else { continue }
            names.append(name)
            names.append(contentsOf: configuration.aliases)
            if configuration.shouldDisplay { visible.append(name) }
        }
        if names.contains(word) { return nil }

        // A language model's name where a command belongs: `da qwen3.5-4b "hi"`.
        if let model = LLMCatalog.resolve(word) {
            return "Error: \(word) is a model, not a command. Run it with `desertant run \(model.id)`.\n"
        }
        let lowered = word.lowercased()
        let best = visible
            .map { ($0, distance(lowered, $0)) }
            .filter { $0.1 <= max(2, $0.0.count / 3) }
            .min { $0.1 < $1.1 }
        if let best {
            return "Error: Unknown command '\(word)'. Did you mean '\(best.0)'?\n"
                + "  See 'desertant --help' for every command.\n"
        }
        return "Error: Unknown command '\(word)'.\n  See 'desertant --help' for every command.\n"
    }

    /// Levenshtein distance, with a swap of two neighbors counted as one edit.
    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var d = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in 0...a.count { d[i][0] = i }
        for j in 0...b.count { d[0][j] = j }
        for i in 1...a.count {
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + cost)
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] {
                    d[i][j] = min(d[i][j], d[i - 2][j - 2] + 1)
                }
            }
        }
        return d[a.count][b.count]
    }
}
