import Foundation

/// A typed spreadsheet cell change for semantic `/diff` and native app tables.
public struct CellChange: Codable, Equatable, Sendable {
    public let sheet: String
    public let cell: String
    public let before: String?
    public let after: String?
    public let formulaBefore: String?
    public let formulaAfter: String?

    public init(
        sheet: String,
        cell: String,
        before: String?,
        after: String?,
        formulaBefore: String? = nil,
        formulaAfter: String? = nil
    ) {
        self.sheet = sheet
        self.cell = cell
        self.before = before
        self.after = after
        self.formulaBefore = formulaBefore
        self.formulaAfter = formulaAfter
    }
}

/// A typed paragraph/table change in a Word/text document.
public struct ParagraphChange: Codable, Equatable, Sendable {
    public let id: String
    public let section: String?
    public let before: String?
    public let after: String?
    public let tracked: Bool

    public init(id: String, section: String? = nil, before: String?, after: String?, tracked: Bool = false) {
        self.id = id
        self.section = section
        self.before = before
        self.after = after
        self.tracked = tracked
    }
}

/// A typed slide change in a presentation.
public struct SlideChange: Codable, Equatable, Sendable {
    public let slideNumber: Int
    public let kind: String
    public let before: String?
    public let after: String?

    public init(slideNumber: Int, kind: String, before: String?, after: String?) {
        self.slideNumber = slideNumber
        self.kind = kind
        self.before = before
        self.after = after
    }
}

/// A typed page change in a PDF document.
public struct PageChange: Codable, Equatable, Sendable {
    public let pageNumber: Int
    public let summary: String

    public init(pageNumber: Int, summary: String) {
        self.pageNumber = pageNumber
        self.summary = summary
    }
}

/// Semantic diff between two revisions of a rich document.
public struct DocumentSemanticDiff: Codable, Equatable, Sendable {
    public let relativePath: String
    public let format: String
    public let summary: String
    public let cellChanges: [CellChange]
    public let paragraphChanges: [ParagraphChange]
    public let slideChanges: [SlideChange]
    public let pageChanges: [PageChange]
    public let unifiedText: String

    public init(
        relativePath: String,
        format: String,
        summary: String,
        cellChanges: [CellChange] = [],
        paragraphChanges: [ParagraphChange] = [],
        slideChanges: [SlideChange] = [],
        pageChanges: [PageChange] = [],
        unifiedText: String
    ) {
        self.relativePath = relativePath
        self.format = format
        self.summary = summary
        self.cellChanges = cellChanges
        self.paragraphChanges = paragraphChanges
        self.slideChanges = slideChanges
        self.pageChanges = pageChanges
        self.unifiedText = unifiedText
    }

    public var isEmpty: Bool {
        cellChanges.isEmpty && paragraphChanges.isEmpty && slideChanges.isEmpty && pageChanges.isEmpty && unifiedText.isEmpty
    }
}

/// A proposed document modification produced before touching disk (enables diff preview, approval, and atomic `/undo`).
public struct DocumentEditPlan: Sendable {
    public let proposedBytes: Data
    public let summary: String
    public let diff: DocumentSemanticDiff
    public let warnings: [String]

    public init(proposedBytes: Data, summary: String, diff: DocumentSemanticDiff, warnings: [String] = []) {
        self.proposedBytes = proposedBytes
        self.summary = summary
        self.diff = diff
        self.warnings = warnings
    }
}

/// Post-write validation issue (formula errors, broken XML, missing references, empty PDF).
public struct DocumentValidationIssue: Codable, Equatable, Sendable {
    public enum Severity: String, Codable, Sendable {
        case error
        case warning
    }

    public let severity: Severity
    public let code: String
    public let location: String?
    public let message: String

    public init(severity: Severity = .error, code: String, location: String? = nil, message: String) {
        self.severity = severity
        self.code = code
        self.location = location
        self.message = message
    }
}

/// Parameters for rendering document pages or slides to PNG images.
public struct DocumentRenderTarget: Codable, Equatable, Sendable {
    /// 1-based page or slide numbers; empty means first page/slide.
    public let pages: [Int]
    public let dpi: Int

    public init(pages: [Int] = [1], dpi: Int = 144) {
        self.pages = pages.isEmpty ? [1] : pages
        self.dpi = max(72, min(300, dpi))
    }
}

/// A rendered page/slide image for vision models or native UI previews.
public struct RenderedDocumentPage: Equatable, Sendable {
    public let pageNumber: Int
    public let width: Int
    public let height: Int
    public let pngData: Data
    public let textCharacterCount: Int

    public init(pageNumber: Int, width: Int, height: Int, pngData: Data, textCharacterCount: Int = 0) {
        self.pageNumber = pageNumber
        self.width = width
        self.height = height
        self.pngData = pngData
        self.textCharacterCount = textCharacterCount
    }
}

/// Standard error thrown by document extensions and the registry.
public struct DocumentError: Error, LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}
