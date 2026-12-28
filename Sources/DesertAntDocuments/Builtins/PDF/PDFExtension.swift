import Foundation
#if canImport(PDFKit) && canImport(AppKit)
import AppKit
import CoreGraphics
import PDFKit
#elseif canImport(PDFKit) && canImport(UIKit)
import CoreGraphics
import PDFKit
import UIKit
#endif

/// Built-in zero-dependency PDF extension (`.pdf`).
///
/// - On macOS: powered natively by `PDFKit` + `CoreGraphics` for TOC/bookmarks, layout-preserving text,
///   bounding-box search, AcroForm filling, merge/extract/rotate/delete/redact, vector PDF creation,
///   and high-DPI PNG page rendering for multimodal vision models and native app previews.
/// - On Linux and Windows: built-in pure-Swift PDF parser & writer (zero external deps for standard PDFs),
///   automatically upgrading via `pdftotext` / `pdfinfo` / `qpdf` or user plugins when installed.
public struct PDFExtension: DocumentExtension, Sendable {
    public let descriptor: DocumentExtensionDescriptor

    public init() {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        let caps: DocumentCapabilities = [.read, .outline, .search, .edit, .create, .validate, .diff, .render]
        #else
        var caps: DocumentCapabilities = [.read, .outline, .search, .edit, .create, .validate, .diff]
        if Self.findTool("pdftoppm") != nil {
            caps.insert(.render)
        }
        #endif
        self.descriptor = DocumentExtensionDescriptor(
            id: "builtin.pdf",
            name: "PDF Documents",
            version: "1.4.0",
            summary: "Native PDF reader, outline/TOC, search, form-fill, merge/split/rotate/redact, creator, and page renderer.",
            extensions: ["pdf"],
            capabilities: caps,
            priority: 100,
            source: .builtIn
        )
    }

    public func isAvailable() -> DocumentExtensionAvailability {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        return DocumentExtensionAvailability(available: true, backend: "apple-pdfkit", note: "Native Apple PDFKit + CoreGraphics.")
        #else
        let hasPdftotext = Self.findTool("pdftotext") != nil
        let hasPdftoppm = Self.findTool("pdftoppm") != nil
        var parts = ["pure-swift-pdf"]
        if hasPdftotext { parts.append("pdftotext") }
        if hasPdftoppm { parts.append("pdftoppm") }
        return DocumentExtensionAvailability(
            available: true,
            backend: parts.joined(separator: "+"),
            note: "Pure-Swift PDF engine (ToUnicode CMap + ObjStm)\(hasPdftotext || hasPdftoppm ? " with Poppler tools." : ".")"
        )
        #endif
    }

    // MARK: - Outline

    public func outline(at url: URL) throws -> DocumentOutline {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(url: url) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        var meta: [String: String] = ["pages": String(doc.pageCount)]
        if let attrs = doc.documentAttributes {
            if let t = attrs[PDFDocumentAttribute.titleAttribute] as? String, !t.isEmpty { meta["title"] = t }
            if let a = attrs[PDFDocumentAttribute.authorAttribute] as? String, !a.isEmpty { meta["author"] = a }
        }
        var sections: [DocumentSection] = []
        if let root = doc.outlineRoot {
            collectPDFKitOutline(root, doc: doc, level: 1, into: &sections)
        }
        var scannedPages = 0
        if sections.isEmpty {
            for i in 0..<doc.pageCount {
                let pageText = doc.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let firstLine = pageText.split(separator: "\n").first.map(String.init) ?? ""
                let isScanned = pageText.count < 20
                if isScanned { scannedPages += 1 }
                sections.append(DocumentSection(
                    id: "Page \(i + 1)",
                    title: firstLine.isEmpty ? "Page \(i + 1)" : String(firstLine.prefix(80)),
                    kind: "page",
                    level: 1,
                    location: "Page \(i + 1)",
                    itemCount: pageText.count,
                    detail: isScanned ? "low text (possibly scanned; render for vision)" : "\(pageText.count) chars"
                ))
            }
        }
        if scannedPages > 0 { meta["lowTextPages"] = String(scannedPages) }
        return DocumentOutline(
            format: "pdf",
            fileName: url.lastPathComponent,
            summary: "\(doc.pageCount) page(s)\(scannedPages > 0 ? " (\(scannedPages) low-text/scanned)" : "")",
            metadata: meta,
            sections: sections
        )
        #else
        let pages = try extractPagesCrossPlatform(at: url)
        var scannedPages = 0
        let sections = pages.enumerated().map { idx, rawText -> DocumentSection in
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            let isScanned = text.count < 20
            if isScanned { scannedPages += 1 }
            let first = text.split(separator: "\n").first.map(String.init) ?? "Page \(idx + 1)"
            return DocumentSection(
                id: "Page \(idx + 1)",
                title: String(first.prefix(80)),
                kind: "page",
                level: 1,
                location: "Page \(idx + 1)",
                itemCount: text.count,
                detail: isScanned ? "low text (possibly scanned; render for vision)" : "\(text.count) chars"
            )
        }
        var meta: [String: String] = ["pages": String(pages.count)]
        if scannedPages > 0 { meta["lowTextPages"] = String(scannedPages) }
        return DocumentOutline(
            format: "pdf",
            fileName: url.lastPathComponent,
            summary: "\(pages.count) page(s)\(scannedPages > 0 ? " (\(scannedPages) low-text/scanned)" : "")",
            metadata: meta,
            sections: sections
        )
        #endif
    }

    // MARK: - Read

    public func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(url: url) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        let total = doc.pageCount
        let pageIndices = resolvePageSelection(section: request.section, offset: request.offset, limit: request.limit, totalPages: total, pdfDoc: doc)

        var lines: [String] = []
        var blocks: [DocumentBlock] = []
        var sections: [DocumentSection] = []
        var truncated = pageIndices.count < total && request.section == nil

        // List AcroForm fields if any exist on selected pages
        var formFields: [String] = []
        for idx in pageIndices {
            guard let page = doc.page(at: idx) else { continue }
            let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let pageLabel = "Page \(idx + 1)"
            sections.append(DocumentSection(id: pageLabel, title: pageLabel, kind: "page", level: 1, location: pageLabel, itemCount: text.count))
            lines.append("## \(pageLabel) of \(total)")
            if text.isEmpty {
                lines.append("(no embedded text on this page; use render for visual inspection)")
            } else {
                lines.append(text)
            }
            blocks.append(DocumentBlock(id: pageLabel, kind: "page", section: pageLabel, text: text))
            for ann in page.annotations where ann.type == "Widget" {
                if let name = ann.fieldName, !name.isEmpty {
                    let val = ann.widgetStringValue ?? ""
                    formFields.append("\(name)=\(val)")
                }
            }
            if lines.joined(separator: "\n").utf8.count >= request.maxBytes {
                truncated = true
                break
            }
        }
        if !formFields.isEmpty && !truncated {
            lines.append("\n## Form Fields")
            for f in formFields { lines.append("- \(f)") }
        }
        let rangeText = pageIndices.isEmpty ? "empty" : "pages \(pageIndices.first! + 1)-\(pageIndices.last! + 1)"
        return DocumentReadResult(
            format: "pdf",
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? rangeText,
            totalUnits: total,
            truncated: truncated,
            sections: sections,
            blocks: blocks,
            metadata: ["pages": String(total), "formFields": String(formFields.count)]
        )
        #else
        let pages = try extractPagesCrossPlatform(at: url)
        let rawData = (try? Data(contentsOf: url)) ?? Data()
        let formFields = PurePDFEditor.extractFormFields(from: rawData)
        let indices = resolvePageRange(section: request.section, offset: request.offset, limit: request.limit, totalPages: pages.count)
        var lines: [String] = []
        var blocks: [DocumentBlock] = []
        var truncated = indices.count < pages.count && request.section == nil
        for idx in indices {
            let label = "Page \(idx + 1)"
            let body = pages[idx]
            lines.append("## \(label) of \(pages.count)")
            lines.append(body.isEmpty ? "(no embedded text)" : body)
            blocks.append(DocumentBlock(id: label, kind: "page", section: label, text: body))
            if lines.joined(separator: "\n").utf8.count >= request.maxBytes {
                truncated = true
                break
            }
        }
        if !formFields.isEmpty && !truncated {
            lines.append("\n## Form Fields")
            for f in formFields {
                lines.append("- \(f.name)=\(f.value)")
            }
        }
        let rangeText = indices.isEmpty ? "empty" : "pages \(indices.first! + 1)-\(indices.last! + 1)"
        return DocumentReadResult(
            format: "pdf",
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? rangeText,
            totalUnits: pages.count,
            truncated: truncated,
            blocks: blocks,
            metadata: ["pages": String(pages.count), "formFields": String(formFields.count)]
        )
        #endif
    }

    // MARK: - Search

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(url: url) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        var hits: [DocumentSearchHit] = []
        if !query.isRegex {
            let opts: NSString.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
            var seenKeys: Set<String> = []
            for sel in doc.findString(query.query, withOptions: opts) {
                guard let page = sel.pages.first else { continue }
                let rawIdx = doc.index(for: page)
                guard rawIdx != NSNotFound, rawIdx >= 0, rawIdx < doc.pageCount else { continue }
                let pageNum = rawIdx + 1
                let bounds = sel.bounds(for: page)
                let rect = DocumentRect(x: Double(bounds.origin.x), y: Double(bounds.origin.y), width: Double(bounds.width), height: Double(bounds.height))
                let fullPage = page.string ?? ""
                let matchText = sel.string ?? query.query
                let snippet = extractSnippet(in: fullPage, around: matchText)
                let dedupKey = "\(pageNum)|\(Int(rect.x))|\(Int(rect.y))|\(snippet)"
                guard seenKeys.insert(dedupKey).inserted else { continue }
                hits.append(DocumentSearchHit(
                    location: "Page \(pageNum)",
                    section: "Page \(pageNum)",
                    snippet: snippet,
                    matchText: matchText,
                    boundingBox: rect
                ))
                if hits.count >= query.maxMatches { break }
            }
            return hits
        }
        let compiled = DocumentSearchHelper.compileRegex(for: query)
        guard let compiled else { return [] }
        for i in 0..<doc.pageCount {
            let text = doc.page(at: i)?.string ?? ""
            for line in text.split(separator: "\n") {
                let s = String(line)
                if let m = DocumentSearchHelper.matches(s, query: query, compiledRegex: compiled) {
                    hits.append(DocumentSearchHit(location: "Page \(i + 1)", section: "Page \(i + 1)", snippet: String(s.prefix(240)), matchText: m))
                    if hits.count >= query.maxMatches { return hits }
                }
            }
        }
        return hits
        #else
        let pages = try extractPagesCrossPlatform(at: url)
        let compiled = query.isRegex ? DocumentSearchHelper.compileRegex(for: query) : nil
        if query.isRegex && compiled == nil { return [] }
        var hits: [DocumentSearchHit] = []
        for (idx, text) in pages.enumerated() {
            for line in text.split(separator: "\n") {
                let s = String(line)
                if let m = DocumentSearchHelper.matches(s, query: query, compiledRegex: compiled) {
                    hits.append(DocumentSearchHit(location: "Page \(idx + 1)", section: "Page \(idx + 1)", snippet: String(s.prefix(240)), matchText: m))
                    if hits.count >= query.maxMatches { return hits }
                }
            }
        }
        return hits
        #endif
    }

    // MARK: - Edit & Create

    public func planEdit(
        at url: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        let beforeData = try Data(contentsOf: url)
        guard var doc = PDFDocument(data: beforeData) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        var summaries: [String] = []

        for op in operations {
            switch op.op.lowercased() {
            case "fill_form":
                guard let fields = op.params["fields"]?.objectValue else {
                    throw DocumentError("Operation 'fill_form' requires 'fields' object.")
                }
                var filled = 0
                for i in 0..<doc.pageCount {
                    guard let page = doc.page(at: i) else { continue }
                    for ann in page.annotations where ann.type == "Widget" {
                        guard let name = ann.fieldName, let rawVal = fields[name] else { continue }
                        if ann.widgetFieldType == .button {
                            let isOn = rawVal.boolValue
                                ?? ["true", "1", "yes", "on"].contains((rawVal.stringValue ?? "").lowercased())
                            ann.buttonWidgetState = isOn ? .onState : .offState
                            filled += 1
                        } else if let val = rawVal.stringValue {
                            ann.widgetStringValue = val
                            filled += 1
                        }
                    }
                }
                var unfilledByPage: [String] = []
                var totalUnfilled = 0
                for i in 0..<doc.pageCount {
                    guard let page = doc.page(at: i) else { continue }
                    var seenOnPage: Set<String> = []
                    var missingOnPage: [String] = []
                    for ann in page.annotations where ann.type == "Widget" {
                        guard ann.widgetFieldType == .text, let name = ann.fieldName, !name.isEmpty else { continue }
                        let cur = (ann.widgetStringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        if cur.isEmpty, seenOnPage.insert(name).inserted {
                            missingOnPage.append(name)
                        }
                    }
                    if !missingOnPage.isEmpty {
                        totalUnfilled += missingOnPage.count
                        let shown = missingOnPage.prefix(6).joined(separator: ", ")
                        let overflow = missingOnPage.count > 6 ? " (+\(missingOnPage.count - 6) more)" : ""
                        unfilledByPage.append("Page \(i + 1): \(shown)\(overflow)")
                    }
                }
                let pageSummary = unfilledByPage.prefix(4).joined(separator: "; ")
                let pageOverflow = unfilledByPage.count > 4 ? "; +\(unfilledByPage.count - 4) more page(s)" : ""
                let unfilledNote = totalUnfilled == 0
                    ? ""
                    : ". Remaining unfilled text fields (\(totalUnfilled)): \(pageSummary)\(pageOverflow)"
                summaries.append("Filled \(filled) form field(s)\(unfilledNote)")

            case "rotate_pages":
                let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue) ?? Array(1...max(1, doc.pageCount))
                let degrees = op.params["degrees"]?.intValue ?? 90
                guard degrees % 90 == 0 else {
                    throw DocumentError("PDF page rotation must be a multiple of 90 degrees (got \(degrees)).")
                }
                for p in pages where p >= 1 && p <= doc.pageCount {
                    if let page = doc.page(at: p - 1) {
                        page.rotation = (((page.rotation + degrees) % 360) + 360) % 360
                    }
                }
                summaries.append("Rotated page(s) \(pages) by \(degrees) deg")

            case "delete_pages":
                guard let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue), !pages.isEmpty else {
                    throw DocumentError("Operation 'delete_pages' requires 1-based 'pages' array.")
                }
                for p in Set(pages).sorted(by: >) where p >= 1 && p <= doc.pageCount {
                    doc.removePage(at: p - 1)
                }
                summaries.append("Deleted page(s) \(pages.sorted())")

            case "extract_pages":
                guard let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue), !pages.isEmpty else {
                    throw DocumentError("Operation 'extract_pages' requires 1-based 'pages' array.")
                }
                let outDoc = PDFDocument()
                for p in pages where p >= 1 && p <= doc.pageCount {
                    if let page = doc.page(at: p - 1)?.copy() as? PDFPage {
                        outDoc.insert(page, at: outDoc.pageCount)
                    }
                }
                doc = outDoc
                summaries.append("Extracted page(s) \(pages)")

            case "merge":
                guard let paths = op.params["paths"]?.arrayValue?.compactMap(\.stringValue), !paths.isEmpty else {
                    throw DocumentError("Operation 'merge' requires 'paths' array of PDF file paths.")
                }
                let baseDir = options.allowedRoot ?? url.deletingLastPathComponent()
                let canonicalAllowed = options.allowedRoot?.resolvingSymlinksInPath().path
                var added = 0
                for rawPath in paths {
                    let candidateURL: URL
                    if rawPath.hasPrefix("/") {
                        candidateURL = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
                    } else {
                        candidateURL = baseDir.appendingPathComponent(rawPath).resolvingSymlinksInPath()
                    }
                    if let rootPath = canonicalAllowed {
                        let cleanRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
                        guard candidateURL.path == cleanRoot || candidateURL.path.hasPrefix(cleanRoot + "/") else {
                            throw DocumentError("PDF merge path '\(rawPath)' is outside the allowed workspace.")
                        }
                    }
                    guard let other = PDFDocument(url: candidateURL) else {
                        throw DocumentError("Could not open PDF to merge: \(rawPath)")
                    }
                    for i in 0..<other.pageCount {
                        if let page = other.page(at: i)?.copy() as? PDFPage {
                            doc.insert(page, at: doc.pageCount)
                            added += 1
                        }
                    }
                }
                summaries.append("Merged \(added) page(s) from \(paths.count) file(s)")

            case "redact_text":
                guard let terms = op.params["terms"]?.arrayValue?.compactMap(\.stringValue).filter({ !$0.isEmpty }), !terms.isEmpty else {
                    throw DocumentError("Operation 'redact_text' requires non-empty 'terms' array.")
                }
                var boxesByPage: [Int: [CGRect]] = [:]
                for term in terms {
                    for sel in doc.findString(term, withOptions: [.caseInsensitive]) {
                        let lineSelections = sel.selectionsByLine()
                        let targets = lineSelections.isEmpty ? [sel] : lineSelections
                        for lineSel in targets {
                            for page in lineSel.pages {
                                let idx = doc.index(for: page)
                                guard idx != NSNotFound, idx >= 0, idx < doc.pageCount else { continue }
                                let rect = lineSel.bounds(for: page)
                                if !rect.isEmpty {
                                    boxesByPage[idx, default: []].append(rect.insetBy(dx: -2, dy: -2))
                                }
                            }
                        }
                    }
                }
                // Rasterize affected pages with opaque black boxes (fail-closed: never emit unredacted original).
                let rebuilt = PDFDocument()
                if let attrs = doc.documentAttributes {
                    rebuilt.documentAttributes = attrs
                }
                for i in 0..<doc.pageCount {
                    guard let page = doc.page(at: i) else { continue }
                    if let boxes = boxesByPage[i], !boxes.isEmpty {
                        guard let redacted = Self.rasterizePageWithRedactions(page, rects: boxes) else {
                            throw DocumentError("Failed to rasterize page \(i + 1) during redaction; aborting to prevent unredacted leak.")
                        }
                        rebuilt.insert(redacted, at: rebuilt.pageCount)
                    } else if let copied = page.copy() as? PDFPage {
                        rebuilt.insert(copied, at: rebuilt.pageCount)
                    }
                }
                doc = rebuilt
                let hitCount = boxesByPage.values.reduce(0) { $0 + $1.count }
                summaries.append("Redacted \(hitCount) occurrence(s) across \(boxesByPage.count) page(s)")

            default:
                throw DocumentError("Unsupported PDF operation '\(op.op)'.")
            }
        }

        guard let afterData = doc.dataRepresentation() else {
            throw DocumentError("Failed to serialize updated PDF.")
        }
        let semanticDiff = diff(before: beforeData, after: afterData, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pdf", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: afterData,
            summary: summaries.isEmpty ? "Updated PDF" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
        #else
        let beforeData = try Data(contentsOf: url)
        return try planEditCrossPlatform(at: url, beforeData: beforeData, operations: operations, options: options)
        #endif
    }

    /// Pure-Swift cross-platform PDF editing path (used on Linux/Windows and directly unit-testable on macOS).
    public func planEditCrossPlatform(
        at url: URL,
        beforeData: Data,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        var workingData = beforeData
        var summaries: [String] = []

        for op in operations {
            switch op.op.lowercased() {
            case "fill_form":
                guard let fields = op.params["fields"]?.objectValue else {
                    throw DocumentError("Operation 'fill_form' requires 'fields' object.")
                }
                let (nextData, filled) = try PurePDFEditor.fillForm(data: workingData, fields: fields)
                workingData = nextData
                let afterStore = PurePDFEditor.unpackObjects(from: workingData)
                let extractedFields = PurePDFEditor.extractFormFields(from: afterStore)
                let fieldObjNums = Set(extractedFields.map(\.objNum))
                var seenNames: Set<String> = []
                let remaining = extractedFields
                    .filter { f in
                        f.fieldType == "Tx"
                            && f.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            && !f.kidObjNums.contains(where: { fieldObjNums.contains($0) })
                    }
                    .map(\.name)
                    .filter { seenNames.insert($0).inserted }
                let shownRem = remaining.prefix(12).joined(separator: ", ")
                let remOverflow = remaining.count > 12 ? " (+\(remaining.count - 12) more)" : ""
                let remNote = remaining.isEmpty
                    ? ""
                    : ". Remaining unfilled text fields (\(remaining.count)): \(shownRem)\(remOverflow)"
                summaries.append("Filled \(filled) form field(s)\(remNote)")

            case "rotate_pages":
                let store = PurePDFEditor.unpackObjects(from: workingData)
                let totalPages = PurePDFEditor.orderedPageObjNums(in: store)?.pages.count ?? PurePDFParser.estimatePageCount(from: workingData)
                let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue) ?? Array(1...max(1, totalPages))
                let degrees = op.params["degrees"]?.intValue ?? 90
                workingData = try PurePDFEditor.rotatePages(data: workingData, pages: pages, degrees: degrees)
                summaries.append("Rotated page(s) \(pages) by \(degrees) deg")

            case "delete_pages":
                guard let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue), !pages.isEmpty else {
                    throw DocumentError("Operation 'delete_pages' requires 1-based 'pages' array.")
                }
                workingData = try PurePDFEditor.deletePages(data: workingData, pages: pages)
                summaries.append("Deleted page(s) \(pages.sorted())")

            case "extract_pages":
                guard let pages = op.params["pages"]?.arrayValue?.compactMap(\.intValue), !pages.isEmpty else {
                    throw DocumentError("Operation 'extract_pages' requires 1-based 'pages' array.")
                }
                workingData = try PurePDFEditor.extractPages(data: workingData, pages: pages)
                summaries.append("Extracted page(s) \(pages)")

            case "redact_text":
                guard let terms = op.params["terms"]?.arrayValue?.compactMap(\.stringValue).filter({ !$0.isEmpty }), !terms.isEmpty else {
                    throw DocumentError("Operation 'redact_text' requires non-empty 'terms' array.")
                }
                let (nextData, hits) = try PurePDFEditor.redactText(data: workingData, terms: terms)
                // Fail-closed verification: ensure no redacted term survives in extracted text.
                let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("da-redact-verify-\(UUID().uuidString).pdf")
                defer { try? FileManager.default.removeItem(at: tmpURL) }
                try nextData.write(to: tmpURL, options: .atomic)
                let extractedText = ((try? extractPagesCrossPlatform(at: tmpURL)) ?? PurePDFParser.extractPages(from: nextData))
                    .joined(separator: "\n")
                    .lowercased()
                for term in terms where extractedText.contains(term.lowercased()) {
                    throw DocumentError("Redaction verification failed: term '\(term)' still present in output text.")
                }
                workingData = nextData
                summaries.append("Redacted \(hits) text operator(s) for \(terms.count) term(s)")

            case "merge":
                guard let paths = op.params["paths"]?.arrayValue?.compactMap(\.stringValue), !paths.isEmpty else {
                    throw DocumentError("Operation 'merge' requires 'paths' array of PDF file paths.")
                }
                guard let qpdf = Self.findTool("qpdf") else {
                    throw DocumentError("PDF 'merge' on this platform requires 'qpdf' to be installed.")
                }
                let baseDir = options.allowedRoot ?? url.deletingLastPathComponent()
                let canonicalAllowed = options.allowedRoot?.resolvingSymlinksInPath().path
                var mergeInputs: [String] = []
                for rawPath in paths {
                    let candidateURL = rawPath.hasPrefix("/")
                        ? URL(fileURLWithPath: rawPath).resolvingSymlinksInPath()
                        : baseDir.appendingPathComponent(rawPath).resolvingSymlinksInPath()
                    if let rootPath = canonicalAllowed {
                        let cleanRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
                        guard candidateURL.path == cleanRoot || candidateURL.path.hasPrefix(cleanRoot + "/") else {
                            throw DocumentError("PDF merge path '\(rawPath)' is outside the allowed workspace.")
                        }
                    }
                    guard FileManager.default.fileExists(atPath: candidateURL.path) else {
                        throw DocumentError("Could not open PDF to merge: \(rawPath)")
                    }
                    mergeInputs.append(candidateURL.path)
                }
                let tmpIn = FileManager.default.temporaryDirectory.appendingPathComponent("da-merge-in-\(UUID().uuidString).pdf")
                let tmpOut = FileManager.default.temporaryDirectory.appendingPathComponent("da-merge-out-\(UUID().uuidString).pdf")
                defer {
                    try? FileManager.default.removeItem(at: tmpIn)
                    try? FileManager.default.removeItem(at: tmpOut)
                }
                try workingData.write(to: tmpIn, options: .atomic)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: qpdf)
                proc.arguments = ["--empty", "--pages", tmpIn.path] + mergeInputs + ["--", tmpOut.path]
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 || proc.terminationStatus == 3,
                      let merged = try? Data(contentsOf: tmpOut), !merged.isEmpty else {
                    throw DocumentError("qpdf merge failed (exit \(proc.terminationStatus)).")
                }
                workingData = merged
                summaries.append("Merged \(mergeInputs.count) PDF file(s)")

            default:
                throw DocumentError("Unsupported PDF operation '\(op.op)'.")
            }
        }

        let semanticDiff = diff(before: beforeData, after: workingData, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pdf", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: workingData,
            summary: summaries.isEmpty ? "Updated PDF" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        var lines: [String] = []
        if let title = spec.title, !title.isEmpty {
            lines.append(title)
            lines.append("")
        }
        for op in spec.operations {
            switch op.op.lowercased() {
            case "add_paragraph", "append_paragraph", "add_text":
                if let text = op.params["text"]?.stringValue {
                    lines.append(text)
                    lines.append("")
                }
            case "add_heading":
                if let text = op.params["text"]?.stringValue {
                    lines.append(text.uppercased())
                    lines.append("")
                }
            default:
                if let text = op.params["text"]?.stringValue {
                    lines.append(text)
                } else if let lineArr = op.params["lines"]?.arrayValue {
                    for item in lineArr {
                        if let s = item.stringValue { lines.append(s) }
                    }
                    lines.append("")
                }
            }
        }
        if lines.isEmpty { lines.append(spec.title ?? "Document") }
        let bytes = Self.buildMinimalPDF(lines: lines, title: spec.title ?? url.deletingPathExtension().lastPathComponent)
        let summary = "Created PDF '\(url.lastPathComponent)'"
        return DocumentEditPlan(
            proposedBytes: bytes,
            summary: summary,
            diff: DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pdf", summary: summary, unifiedText: summary)
        )
    }

    // MARK: - Render, Validate, Diff

    public func render(at url: URL, target: DocumentRenderTarget) throws -> [RenderedDocumentPage] {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(url: url) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        var out: [RenderedDocumentPage] = []
        let requestedScale = CGFloat(target.dpi) / 72.0
        var seenPages: Set<Int> = []
        for pNum in target.pages where pNum >= 1 && pNum <= doc.pageCount && seenPages.insert(pNum).inserted {
            if out.count >= 50 { break }
            guard let page = doc.page(at: pNum - 1) else { continue }
            let mediaBox = page.bounds(for: .mediaBox)
            let displayBounds = mediaBox.applying(page.transform(for: .mediaBox))
            let dispW = max(1, abs(displayBounds.width))
            let dispH = max(1, abs(displayBounds.height))
            // Cap rendered dimensions at 4096px max side to prevent OOM from crafted /MediaBox
            let maxDim: CGFloat = 4096
            let capScale = min(requestedScale, min(maxDim / dispW, maxDim / dispH))
            let w = max(1, Int((dispW * capScale).rounded()))
            let h = max(1, Int((dispH * capScale).rounded()))
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(
                    data: nil,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                continue
            }
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.scaleBy(x: capScale, y: capScale)
            page.draw(with: .mediaBox, to: ctx)
            guard let cgImage = ctx.makeImage(),
                  let png = Self.encodePNG(cgImage) else { continue }
            let charCount = page.string?.trimmingCharacters(in: .whitespacesAndNewlines).count ?? 0
            out.append(RenderedDocumentPage(pageNumber: pNum, width: w, height: h, pngData: png, textCharacterCount: charCount))
        }
        return out
        #else
        return try renderWithPdftoppm(at: url, target: target)
        #endif
    }

    public func validate(at url: URL) -> [DocumentValidationIssue] {
        guard let data = try? Data(contentsOf: url) else {
            return [DocumentValidationIssue(code: "read_error", message: "Could not read PDF file.")]
        }
        guard data.starts(with: Data("%PDF-".utf8)) else {
            return [DocumentValidationIssue(code: "invalid_pdf_header", message: "File does not start with %PDF- header.")]
        }
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(data: data), doc.pageCount > 0 else {
            return [DocumentValidationIssue(code: "corrupt_pdf", message: "PDF could not be parsed or has 0 pages.")]
        }
        #endif
        return []
    }

    public func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        guard (relativePath as NSString).pathExtension.lowercased() == "pdf" else { return nil }
        let leftPages = extractPagesFromData(before)
        let rightPages = extractPagesFromData(after)
        var changes: [PageChange] = []
        var lines: [String] = []
        for i in 0..<max(leftPages.count, rightPages.count) {
            let a = i < leftPages.count ? leftPages[i] : ""
            let b = i < rightPages.count ? rightPages[i] : ""
            if a == b { continue }
            let summary: String
            if i >= leftPages.count { summary = "added (\(b.count) chars)" }
            else if i >= rightPages.count { summary = "deleted" }
            else { summary = "text changed (\(a.count) -> \(b.count) chars)" }
            changes.append(PageChange(pageNumber: i + 1, summary: summary))
            lines.append("Page \(i + 1): \(summary)")
        }
        return DocumentSemanticDiff(
            relativePath: relativePath,
            format: "pdf",
            summary: changes.isEmpty ? "No page changes" : "\(changes.count) page(s) changed (\(leftPages.count) -> \(rightPages.count) pages)",
            pageChanges: changes,
            unifiedText: lines.prefix(80).joined(separator: "\n")
        )
    }

    // MARK: - Helpers

    #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
    private static func encodePNG(_ cgImage: CGImage) -> Data? {
        #if canImport(AppKit)
        return NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
        #elseif canImport(UIKit)
        return UIImage(cgImage: cgImage).pngData()
        #endif
    }

    private func collectPDFKitOutline(_ item: PDFOutline, doc: PDFDocument, level: Int, into out: inout [DocumentSection]) {
        for i in 0..<item.numberOfChildren {
            guard let child = item.child(at: i) else { continue }
            if let label = child.label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
                let pageNum: Int = {
                    guard let p = child.destination?.page else { return 1 }
                    let idx = doc.index(for: p)
                    guard idx != NSNotFound, idx >= 0, idx < doc.pageCount else { return 1 }
                    return idx + 1
                }()
                out.append(DocumentSection(
                    id: "Page \(pageNum)",
                    title: label,
                    kind: "bookmark",
                    level: level,
                    location: "Page \(pageNum)"
                ))
            }
            if child.numberOfChildren > 0 && level < 4 {
                collectPDFKitOutline(child, doc: doc, level: level + 1, into: &out)
            }
        }
    }

    private func resolvePageSelection(section: String?, offset: Int?, limit: Int?, totalPages: Int, pdfDoc: PDFDocument) -> [Int] {
        guard totalPages > 0 else { return [] }
        if let sec = section?.trimmingCharacters(in: .whitespacesAndNewlines), !sec.isEmpty {
            // Try bookmark lookup first
            if let root = pdfDoc.outlineRoot {
                var bookmarks: [DocumentSection] = []
                collectPDFKitOutline(root, doc: pdfDoc, level: 1, into: &bookmarks)
                if let idx = bookmarks.firstIndex(where: { $0.title.lowercased().contains(sec.lowercased()) }),
                   let startPage = Int(bookmarks[idx].location.replacingOccurrences(of: "Page ", with: "")) {
                    let endPage: Int
                    if idx + 1 < bookmarks.count,
                       let nextStart = Int(bookmarks[idx + 1].location.replacingOccurrences(of: "Page ", with: "")),
                       nextStart > startPage {
                        endPage = nextStart - 1
                    } else {
                        endPage = min(totalPages, startPage + 4)
                    }
                    let lo = max(1, startPage) - 1
                    let hi = min(totalPages, endPage)
                    if lo < hi { return Array(lo..<hi) }
                }
            }
        }
        return resolvePageRange(section: section, offset: offset, limit: limit, totalPages: totalPages)
    }

    private static func rasterizePageWithRedactions(_ page: PDFPage, rects: [CGRect]) -> PDFPage? {
        let mediaBox = page.bounds(for: .mediaBox)
        let pageTransform = page.transform(for: .mediaBox)
        let displayBounds = mediaBox.applying(pageTransform)
        let dispW = max(1, abs(displayBounds.width))
        let dispH = max(1, abs(displayBounds.height))
        let maxDim: CGFloat = 4096
        let scale = min(2.0, min(maxDim / dispW, maxDim / dispH))
        let w = max(1, Int((dispW * scale).rounded()))
        let h = max(1, Int((dispH * scale).rounded()))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.scaleBy(x: scale, y: scale)
        // Draw page (PDFKit internally applies page.transform(for: .mediaBox)).
        ctx.saveGState()
        page.draw(with: .mediaBox, to: ctx)
        ctx.restoreGState()
        // Apply the exact same pageTransform so redaction rects land on rotated / non-zero MediaBox pages!
        ctx.saveGState()
        ctx.concatenate(pageTransform)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for r in rects { ctx.fill(r) }
        ctx.restoreGState()
        guard let cgImg = ctx.makeImage() else { return nil }
        #if canImport(AppKit)
        let image = NSImage(cgImage: cgImg, size: CGSize(width: dispW, height: dispH))
        return PDFPage(image: image)
        #elseif canImport(UIKit)
        let image = UIImage(cgImage: cgImg)
        return PDFPage(image: image)
        #endif
    }
    #endif

    private func resolvePageRange(section: String?, offset: Int?, limit: Int?, totalPages: Int) -> [Int] {
        guard totalPages > 0 else { return [] }
        if let sec = section?.trimmingCharacters(in: .whitespacesAndNewlines), !sec.isEmpty {
            let cleaned = sec.lowercased()
                .replacingOccurrences(of: "pages", with: "")
                .replacingOccurrences(of: "page", with: "")
                .replacingOccurrences(of: "p.", with: "")
                .trimmingCharacters(in: .whitespaces)
            let parts = cleaned.split(separator: "-")
            if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) {
                let lo = max(1, min(a, b)), hi = min(totalPages, max(a, b))
                return lo <= hi ? Array((lo - 1)..<hi) : []
            }
            if let single = Int(cleaned), single >= 1 && single <= totalPages {
                return [single - 1]
            }
        }
        let start = max(1, offset ?? 1)
        let lim = max(1, limit ?? 10)
        let hi = min(totalPages, start + lim - 1)
        return start <= hi ? Array((start - 1)..<hi) : []
    }

    private func extractSnippet(in text: String, around needle: String) -> String {
        guard let r = text.range(of: needle, options: .caseInsensitive) else {
            return String(text.prefix(200))
        }
        let start = text.index(r.lowerBound, offsetBy: -60, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(r.upperBound, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
    }

    private func extractPagesFromData(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        if let doc = PDFDocument(data: data) {
            return (0..<doc.pageCount).map { doc.page(at: $0)?.string ?? "" }
        }
        #endif
        return PurePDFParser.extractPages(from: data)
    }

    private func extractPagesCrossPlatform(at url: URL) throws -> [String] {
        #if os(macOS) || os(Linux) || os(Windows)
        if let pdftotext = Self.findTool("pdftotext") {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pdftotext)
            proc.arguments = ["-layout", "--", url.path, "-"]
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            let baseEnv = ProcessInfo.processInfo.environment
            let safeKeys: Set<String> = ["PATH", "HOME", "TMPDIR", "TEMP", "TMP", "LANG", "LC_ALL", "SYSTEMROOT", "WINDIR"]
            proc.environment = Dictionary(uniqueKeysWithValues: baseEnv.filter { safeKeys.contains($0.key.uppercased()) })
            if (try? proc.run()) != nil {
                var collected = Data()
                let cap = 32 * 1024 * 1024
                let deadline = Date().addingTimeInterval(20)
                let handle = outPipe.fileHandleForReading
                while Date() < deadline {
                    guard let chunk = try? handle.read(upToCount: 8192), !chunk.isEmpty else { break }
                    if collected.count + chunk.count > cap {
                        proc.terminate()
                        break
                    }
                    collected.append(chunk)
                }
                if proc.isRunning { proc.terminate() }
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    let full = String(decoding: collected, as: UTF8.self)
                    var pages = full.components(separatedBy: "\u{0C}")
                    if pages.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                        pages.removeLast()
                    }
                    if !pages.isEmpty { return pages }
                }
            }
        }
        #endif
        let data = try Data(contentsOf: url)
        return PurePDFParser.extractPages(from: data)
    }

    private static func findTool(_ name: String) -> String? {
        #if os(Windows)
        let sep: Character = ";"
        let suffix = ".exe"
        #else
        let sep: Character = ":"
        let suffix = ""
        #endif
        let raw = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
        for dir in raw.split(separator: sep) {
            let p = URL(fileURLWithPath: String(dir)).appendingPathComponent(name + suffix).path
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    private func renderWithPdftoppm(at url: URL, target: DocumentRenderTarget) throws -> [RenderedDocumentPage] {
        #if os(macOS) || os(Linux) || os(Windows)
        guard let pdftoppm = Self.findTool("pdftoppm") else {
            throw DocumentError("PDF page rendering on this platform requires pdftoppm (Poppler) or an external PDF render plugin.")
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-pdf-ppm-\(UUID().uuidString)", isDirectory: true)
        #if os(Windows)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        #else
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        #endif
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let extractedTexts = (try? extractPagesCrossPlatform(at: url)) ?? []
        let baseEnv = ProcessInfo.processInfo.environment
        let safeKeys: Set<String> = ["PATH", "HOME", "TMPDIR", "TEMP", "TMP", "LANG", "LC_ALL", "SYSTEMROOT", "WINDIR"]
        let safeEnv = Dictionary(uniqueKeysWithValues: baseEnv.filter { safeKeys.contains($0.key.uppercased()) })

        var out: [RenderedDocumentPage] = []
        var seen: Set<Int> = []
        for pNum in target.pages where pNum >= 1 && seen.insert(pNum).inserted {
            if out.count >= 50 { break }
            let prefix = tempDir.appendingPathComponent("p-\(pNum)").path
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: pdftoppm)
            proc.arguments = ["-png", "-r", String(target.dpi), "-f", String(pNum), "-l", String(pNum), "-singlefile", "--", url.path, prefix]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            proc.environment = safeEnv
            try proc.run()
            let deadline = Date().addingTimeInterval(30)
            while proc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if proc.isRunning { proc.terminate() }
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { continue }
            let pngURL = URL(fileURLWithPath: prefix + ".png")
            guard let pngData = try? Data(contentsOf: pngURL), pngData.count >= 24 else { continue }
            let (w, h) = Self.parsePNGDimensions(pngData)
            let charCount = (pNum - 1 < extractedTexts.count)
                ? extractedTexts[pNum - 1].trimmingCharacters(in: .whitespacesAndNewlines).count
                : 0
            out.append(RenderedDocumentPage(pageNumber: pNum, width: w, height: h, pngData: pngData, textCharacterCount: charCount))
        }
        return out
        #else
        throw DocumentError("PDF page rendering requires Apple PDFKit or an external PDF render plugin.")
        #endif
    }

    private static func parsePNGDimensions(_ data: Data) -> (Int, Int) {
        // PNG IHDR width (bytes 16..20) and height (bytes 20..24), big-endian UInt32
        guard data.count >= 24 else { return (0, 0) }
        let b = [UInt8](data.prefix(24))
        guard b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E && b[3] == 0x47 else { return (0, 0) }
        let w = (Int(b[16]) << 24) | (Int(b[17]) << 16) | (Int(b[18]) << 8) | Int(b[19])
        let h = (Int(b[20]) << 24) | (Int(b[21]) << 16) | (Int(b[22]) << 8) | Int(b[23])
        return (w, h)
    }

    // MARK: - Pure-Swift Minimal Vector PDF Writer (Cross-Platform)

    public static func buildMinimalPDF(lines: [String], title: String) -> Data {
        MinimalPDFWriter.build(lines: lines, title: title)
    }
}
