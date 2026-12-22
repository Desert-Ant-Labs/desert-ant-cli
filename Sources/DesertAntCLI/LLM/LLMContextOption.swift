import ArgumentParser
import Foundation

/// User-facing context window preference for CLI flags (`--context`), config files,
/// `/context`, and `POST /v1/context`.
enum LLMContextOption: Sendable, Equatable, Hashable, ExpressibleByArgument {
    /// Let the runtime pick the recommended context window for this model and machine.
    case auto
    /// Request the model's maximum supported context window.
    case max
    /// Request an explicit context window in tokens (at least 64).
    case exact(Int)

    static let minTokens = 64
    static let maxTokens = 67_108_864 // 64M hard sanity cap
    static let helpText = "Context window (e.g. 32k, 128k, 1m, max, or auto)."

    init?(argument: String) {
        guard let parsed = Self.parse(argument) else { return nil }
        self = parsed
    }

    static func parse(_ raw: String) -> LLMContextOption? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "_", with: "")
        guard !cleaned.isEmpty else { return nil }

        switch cleaned {
        case "auto", "default":
            return .auto
        case "max", "full":
            return .max
        default:
            break
        }

        if cleaned.hasSuffix("m") {
            let numPart = String(cleaned.dropLast())
            guard !numPart.isEmpty,
                  let value = Double(numPart),
                  value.isFinite,
                  value > 0 else { return nil }
            let scaled = (value * 1_048_576.0).rounded()
            guard scaled >= Double(minTokens), scaled <= Double(maxTokens) else { return nil }
            return .exact(Int(scaled))
        }

        if cleaned.hasSuffix("k") {
            let numPart = String(cleaned.dropLast())
            guard !numPart.isEmpty,
                  let value = Double(numPart),
                  value.isFinite,
                  value > 0 else { return nil }
            let scaled = (value * 1024.0).rounded()
            guard scaled >= Double(minTokens), scaled <= Double(maxTokens) else { return nil }
            return .exact(Int(scaled))
        }

        guard let tokens = Int(cleaned),
              tokens >= minTokens,
              tokens <= maxTokens else {
            return nil
        }
        return .exact(tokens)
    }

    /// Resolves this option into the optional integer context length expected by `LLM.load`.
    /// Returns `nil` for `.auto` (or `.max` when the model's max positions are not known yet).
    func resolve(maxPositions: Int?) -> Int? {
        switch self {
        case .auto:
            return nil
        case .max:
            guard let maxPositions, maxPositions > 0 else { return nil }
            return maxPositions
        case .exact(let n):
            return n
        }
    }

    /// Compact wire value used in JSON APIs (`"auto"`, `"max"`, or integer token count string).
    var wireString: String {
        switch self {
        case .auto: "auto"
        case .max: "max"
        case .exact(let n): String(n)
        }
    }

    /// Human-readable label (`"auto"`, `"max"`, `"32K"`, `"1M"`, etc.).
    var displayLabel: String {
        switch self {
        case .auto: "auto"
        case .max: "max"
        case .exact(let n): Self.formatTokens(n)
        }
    }

    /// Formats a token count concisely (`"32K"`, `"128K"`, `"1M"`, `"512"`).
    static func formatTokens(_ count: Int) -> String {
        guard count > 0 else { return "0" }
        if count >= 1_048_576 && count % 1_048_576 == 0 {
            return "\(count / 1_048_576)M"
        }
        if count >= 1_048_576 && count % 131_072 == 0 {
            let m = Double(count) / 1_048_576.0
            return String(format: "%.1fM", m)
        }
        if count >= 1024 {
            return "\(Int((Double(count) / 1024.0).rounded()))K"
        }
        return "\(count)"
    }
}
