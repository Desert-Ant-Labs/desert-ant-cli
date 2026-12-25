import Foundation

/// Unified extension protocol implemented identically by built-in Swift format handlers
/// and external JSON-over-stdio plugins.
public protocol DocumentExtension: Sendable {
    var descriptor: DocumentExtensionDescriptor { get }

    func isAvailable() -> DocumentExtensionAvailability

    func outline(at url: URL) throws -> DocumentOutline
    func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult
    func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit]
    func planEdit(at url: URL, operations: [DocumentOperation], options: DocumentEditOptions) throws -> DocumentEditPlan
    func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan
    func validate(at url: URL) -> [DocumentValidationIssue]
    func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff?
    func render(at url: URL, target: DocumentRenderTarget) throws -> [RenderedDocumentPage]
}

public extension DocumentExtension {
    func isAvailable() -> DocumentExtensionAvailability {
        DocumentExtensionAvailability(available: true, backend: "native-swift")
    }

    func outline(at url: URL) throws -> DocumentOutline {
        throw DocumentError("Extension '\(descriptor.id)' does not support outline.")
    }

    func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        throw DocumentError("Extension '\(descriptor.id)' does not support read.")
    }

    func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        // Default search falls back to structured read when the extension supports reading.
        guard descriptor.capabilities.contains(.read) else { return [] }
        let readResult = try read(at: url, request: DocumentReadRequest(maxBytes: 512 * 1024))
        return DocumentSearchHelper.searchText(readResult.text, query: query, defaultSection: nil)
    }

    func planEdit(at url: URL, operations: [DocumentOperation], options: DocumentEditOptions) throws -> DocumentEditPlan {
        throw DocumentError("Extension '\(descriptor.id)' does not support editing.")
    }

    func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        throw DocumentError("Extension '\(descriptor.id)' does not support creating files.")
    }

    func validate(at url: URL) -> [DocumentValidationIssue] {
        []
    }

    func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        nil
    }

    func render(at url: URL, target: DocumentRenderTarget) throws -> [RenderedDocumentPage] {
        throw DocumentError("Extension '\(descriptor.id)' does not support rendering pages.")
    }
}

/// Shared search matcher used across built-in extensions.
public enum DocumentSearchHelper {
    public static let maxRegexLength = 256

    /// Compiles a bounded regex once per search query, rejecting overly long or nested-quantifier ReDoS patterns.
    public static func compileRegex(for query: DocumentSearchQuery) -> NSRegularExpression? {
        guard query.isRegex, query.query.count <= maxRegexLength else { return nil }
        // Guard against obvious catastrophic nested quantifiers like (a+)+, (a*)*, (.+)+
        if query.query.range(of: #"\([^)]*[+*][^)]*\)[+*]"#, options: .regularExpression) != nil {
            return nil
        }
        let opts: NSRegularExpression.Options = query.caseSensitive ? [] : [.caseInsensitive]
        return try? NSRegularExpression(pattern: query.query, options: opts)
    }

    public static func matches(_ text: String, query: DocumentSearchQuery, compiledRegex: NSRegularExpression? = nil) -> String? {
        if query.isRegex {
            guard let regex = compiledRegex ?? compileRegex(for: query) else { return nil }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            guard let match = regex.firstMatch(in: text, options: [], range: range),
                  let swiftRange = Range(match.range, in: text) else {
                return nil
            }
            return String(text[swiftRange])
        } else {
            let opts: String.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
            guard let range = text.range(of: query.query, options: opts) else { return nil }
            return String(text[range])
        }
    }

    public static func searchText(
        _ text: String,
        query: DocumentSearchQuery,
        defaultSection: String?
    ) -> [DocumentSearchHit] {
        let compiled = query.isRegex ? compileRegex(for: query) : nil
        if query.isRegex && compiled == nil { return [] }
        var hits: [DocumentSearchHit] = []
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (idx, rawLine) in lines.enumerated() {
            let line = String(rawLine)
            if let matched = matches(line, query: query, compiledRegex: compiled) {
                let snippet = line.count > 240 ? String(line.prefix(240)) + "..." : line
                hits.append(DocumentSearchHit(
                    location: "L\(idx + 1)",
                    section: defaultSection,
                    snippet: snippet,
                    matchText: matched
                ))
                if hits.count >= query.maxMatches { break }
            }
        }
        return hits
    }
}
