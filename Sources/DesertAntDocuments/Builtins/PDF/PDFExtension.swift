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
                let pageText = Self.normalizeExtractedText(doc.page(at: i)?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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
            let text = Self.normalizeExtractedText(page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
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

    // MARK: - Text Normalization & Search

    /// Normalizes common Latin typographic ligatures produced by PDF font encodings so extracted
    /// text and searches match plain ASCII/UTF-8 spellings (e.g. `ﬁ` -> `fi`, `ﬂ` -> `fl`).
    public static func normalizeExtractedText(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value >= 0xFB00 && $0.value <= 0xFB06 }) else {
            return text
        }
        return text
            .replacingOccurrences(of: "\u{FB00}", with: "ff")
            .replacingOccurrences(of: "\u{FB01}", with: "fi")
            .replacingOccurrences(of: "\u{FB02}", with: "fl")
            .replacingOccurrences(of: "\u{FB03}", with: "ffi")
            .replacingOccurrences(of: "\u{FB04}", with: "ffl")
            .replacingOccurrences(of: "\u{FB05}", with: "st")
            .replacingOccurrences(of: "\u{FB06}", with: "st")
    }

    /// Searches normalized page texts across the entire PDF. When total matches exceed
    /// `query.maxMatches`, preserves heading-style matches from later pages (e.g. `ANNEX III` or
    /// `Article 17` starting a line) and appends a page-distribution summary so long PDFs never
    /// hide late sections behind early cross-references.
    public static func searchNormalizedPages(
        _ pages: [String],
        query: DocumentSearchQuery
    ) throws -> [DocumentSearchHit] {
        let compiled = query.isRegex ? DocumentSearchHelper.compileRegex(for: query) : nil
        if query.isRegex && compiled == nil { return [] }
        let qTrimLower = query.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var allHitsInOrder: [DocumentSearchHit] = []
        var headingHits: [DocumentSearchHit] = []
        var bodyHits: [DocumentSearchHit] = []
        var allMatchedPages: [Int] = []
        var seenPages: Set<Int> = []
        var totalMatches = 0
        let maxHits = max(1, query.maxMatches)

        for (idx, rawText) in pages.enumerated() {
            let pageNum = idx + 1
            let text = normalizeExtractedText(rawText)
            for line in text.split(separator: "\n") {
                let s = String(line)
                guard let m = DocumentSearchHelper.matches(s, query: query, compiledRegex: compiled) else { continue }
                totalMatches += 1
                if seenPages.insert(pageNum).inserted {
                    allMatchedPages.append(pageNum)
                }
                let trimmedLine = s.trimmingCharacters(in: .whitespacesAndNewlines)
                let hit = DocumentSearchHit(
                    location: "Page \(pageNum)",
                    section: "Page \(pageNum)",
                    snippet: String(trimmedLine.prefix(240)),
                    matchText: m
                )
                if allHitsInOrder.count < maxHits {
                    allHitsInOrder.append(hit)
                }
                let isHeadingLine = !query.isRegex && !qTrimLower.isEmpty
                    && trimmedLine.lowercased().hasPrefix(qTrimLower)
                    && !trimmedLine.contains("....")
                if isHeadingLine {
                    if !headingHits.contains(where: { $0.location == hit.location }) {
                        // Prefer standalone/short section headings; keep latest 8 if early TOC lines match.
                        headingHits.append(hit)
                        if headingHits.count > 8 {
                            headingHits.removeFirst()
                        }
                    }
                } else if bodyHits.count < maxHits {
                    bodyHits.append(hit)
                }
            }
        }

        // Preserve natural reading order whenever all matches fit within `maxHits`.
        guard totalMatches > maxHits else {
            return allHitsInOrder
        }

        var combined: [DocumentSearchHit] = []
        // On overflow, surface heading-style matches first (e.g. "ANNEX III" on Page 127)
        // followed by a page-distribution summary so callers slicing to (limit - 1) never hide late sections.
        let headingCap = min(headingHits.count, max(1, maxHits - 2))
        combined.append(contentsOf: headingHits.prefix(headingCap))

        if maxHits >= 3 {
            let firstPage = allMatchedPages.first ?? 0
            let lastPage = allMatchedPages.last ?? 0
            let tailPages = allMatchedPages.suffix(8).map(String.init).joined(separator: ", ")
            let summarySnippet = "\(totalMatches) total match(es) across \(allMatchedPages.count) page(s) (pages \(firstPage)-\(lastPage); latest matching pages: \(tailPages))"
            combined.append(DocumentSearchHit(
                location: "Pages \(firstPage)-\(lastPage)",
                section: "Search summary",
                snippet: summarySnippet,
                matchText: query.query
            ))
        }

        let remainingSlots = max(0, maxHits - combined.count)
        combined.append(contentsOf: bodyHits.prefix(remainingSlots))
        return combined
    }

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard let doc = PDFDocument(url: url) else {
            throw DocumentError("Could not open PDF '\(url.lastPathComponent)'.")
        }
        let pages = (0..<doc.pageCount).map { Self.normalizeExtractedText(doc.page(at: $0)?.string ?? "") }
        let hits = try Self.searchNormalizedPages(pages, query: query)
        guard !query.isRegex, !hits.isEmpty else { return hits }
        let opts: NSString.CompareOptions = query.caseSensitive ? [] : [.caseInsensitive]
        var pageRectCache: [Int: [(text: String, rect: DocumentRect)]] = [:]
        var usedPerPage: [Int: Set<Int>] = [:]
        return hits.map { hit in
            guard hit.location.hasPrefix("Page "),
                  let pageNum = Int(hit.location.dropFirst(5)),
                  pageNum >= 1, pageNum <= doc.pageCount,
                  let page = doc.page(at: pageNum - 1) else {
                return hit
            }
            if pageRectCache[pageNum] == nil {
                var entries: [(text: String, rect: DocumentRect)] = []
                let pageText = page.string ?? ""
                var searchRange = NSRange(location: 0, length: (pageText as NSString).length)
                while searchRange.length > 0 {
                    let found = (pageText as NSString).range(of: query.query, options: opts, range: searchRange)
                    guard found.location != NSNotFound else { break }
                    if let sel = page.selection(for: found) {
                        let lineText = Self.normalizeExtractedText(sel.selectionsByLine().first?.string ?? sel.string ?? "")
                        let bounds = sel.bounds(for: page)
                        entries.append((
                            text: lineText.trimmingCharacters(in: .whitespacesAndNewlines),
                            rect: DocumentRect(
                                x: Double(bounds.origin.x), y: Double(bounds.origin.y),
                                width: Double(bounds.width), height: Double(bounds.height)
                            )
                        ))
                    }
                    let nextLoc = found.location + max(1, found.length)
                    if nextLoc >= (pageText as NSString).length { break }
                    searchRange = NSRange(location: nextLoc, length: (pageText as NSString).length - nextLoc)
                }
                pageRectCache[pageNum] = entries
            }
            guard let entries = pageRectCache[pageNum], !entries.isEmpty else { return hit }
            let used = usedPerPage[pageNum] ?? []
            let matchedIdx = entries.indices.first { i in
                !used.contains(i) && !entries[i].text.isEmpty && hit.snippet.localizedCaseInsensitiveContains(entries[i].text)
            } ?? entries.indices.first { !used.contains($0) } ?? 0
            usedPerPage[pageNum, default: []].insert(matchedIdx)
            return DocumentSearchHit(
                location: hit.location,
                section: hit.section,
                snippet: hit.snippet,
                matchText: hit.matchText,
                boundingBox: entries[matchedIdx].rect
            )
        }
        #else
        let pages = try extractPagesCrossPlatform(at: url)
        return try Self.searchNormalizedPages(pages, query: query)
        #endif
    }

    // MARK: - Shared Path & Form Helpers

    /// Resolves a PDF input path safely across POSIX and Windows (drive letter / UNC),
    /// enforcing `allowedRoot` containment and regular-file checks.
    private static func resolveSafeInputPath(
        _ rawPath: String,
        baseDir: URL,
        allowedRoot: URL?
    ) throws -> URL {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DocumentError("PDF input path cannot be empty.")
        }
        let isAbsolute: Bool = {
            if trimmed.hasPrefix("/") || trimmed.hasPrefix("\\\\") { return true }
            let chars = Array(trimmed)
            if chars.count >= 3, chars[0].isLetter, chars[1] == ":", (chars[2] == "\\" || chars[2] == "/") {
                return true
            }
            return false
        }()
        let candidate = isAbsolute
            ? URL(fileURLWithPath: trimmed).resolvingSymlinksInPath()
            : baseDir.appendingPathComponent(trimmed).resolvingSymlinksInPath()
        if let rootURL = allowedRoot {
            let rootPath = rootURL.resolvingSymlinksInPath().path
            let cleanRoot = rootPath.hasSuffix("/") ? String(rootPath.dropLast()) : rootPath
            guard candidate.path == cleanRoot || candidate.path.hasPrefix(cleanRoot + "/") else {
                throw DocumentError("PDF input path '\(rawPath)' is outside the allowed workspace.")
            }
        }
        let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey])
        guard FileManager.default.fileExists(atPath: candidate.path), vals?.isRegularFile != false else {
            throw DocumentError("Could not open PDF '\(rawPath)'.")
        }
        return candidate
    }

    private static func formatFillFormSummary(
        filled: Int,
        matchedKeys: Set<String>,
        requestedKeys: [String],
        availableFieldNames: [String],
        unfilledSummary: String?
    ) throws -> String {
        let unmatchedKeys = requestedKeys.filter { !matchedKeys.contains($0) }.sorted()
        if filled == 0 && !requestedKeys.isEmpty {
            let avail = availableFieldNames.isEmpty
                ? "none (PDF has no AcroForm fields)"
                : availableFieldNames.prefix(25).joined(separator: ", ")
                    + (availableFieldNames.count > 25 ? " (+\(availableFieldNames.count - 25) more)" : "")
            let missingLabel = unmatchedKeys.isEmpty ? requestedKeys.sorted().joined(separator: ", ") : unmatchedKeys.joined(separator: ", ")
            throw DocumentError("No form fields matched requested key(s): \(missingLabel). Available AcroForm fields in this PDF: \(avail)")
        }
        let unfilledNote = (unfilledSummary?.isEmpty == false) ? ". \(unfilledSummary!)" : ""
        let unmatchedNote = unmatchedKeys.isEmpty ? "" : ". Unmatched key(s): \(unmatchedKeys.joined(separator: ", "))"
        return "Filled \(filled) form field(s)\(unfilledNote)\(unmatchedNote)"
    }

    // MARK: - Edit & Create

    public func planEdit(
        at url: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        let beforeData = try Data(contentsOf: url)
        return try planEdit(
            beforeData: beforeData,
            displayName: url.lastPathComponent,
            baseDirectory: url.deletingLastPathComponent(),
            operations: operations,
            options: options
        )
    }

    private func planEdit(
        beforeData: Data,
        displayName: String,
        baseDirectory: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        #if canImport(PDFKit) && (canImport(AppKit) || canImport(UIKit))
        guard var doc = PDFDocument(data: beforeData) else {
            throw DocumentError("Could not open PDF '\(displayName)'.")
        }
        let effectiveBaseDir = options.allowedRoot ?? baseDirectory
        var summaries: [String] = []

        for op in operations {
            switch op.op.lowercased() {
            case "fill_form":
                guard let fields = op.params["fields"]?.objectValue else {
                    throw DocumentError("Operation 'fill_form' requires 'fields' object.")
                }
                // Build exact and unique trimmed case-insensitive lookup maps (parity with PurePDFEditor).
                var availableFieldNames: [String] = []
                var seenAvailable: Set<String> = []
                var byExact: [String: String] = [:]
                var byLower: [String: [String]] = [:]
                for i in 0..<doc.pageCount {
                    guard let page = doc.page(at: i) else { continue }
                    for ann in page.annotations where ann.type == "Widget" {
                        guard let name = ann.fieldName, !name.isEmpty else { continue }
                        if seenAvailable.insert(name).inserted {
                            availableFieldNames.append(name)
                            byExact[name] = name
                            byLower[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: []].append(name)
                        }
                    }
                }
                var resolvedValuesByFieldName: [String: (reqKey: String, value: DocumentJSONValue)] = [:]
                for (reqKey, rawVal) in fields {
                    if let exact = byExact[reqKey] {
                        resolvedValuesByFieldName[exact] = (reqKey, rawVal)
                    } else {
                        let low = reqKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if let cands = byLower[low], cands.count == 1 {
                            resolvedValuesByFieldName[cands[0]] = (reqKey, rawVal)
                        }
                    }
                }
                var filled = 0
                var matchedKeys: Set<String> = []
                for i in 0..<doc.pageCount {
                    guard let page = doc.page(at: i) else { continue }
                    for ann in page.annotations where ann.type == "Widget" {
                        guard let name = ann.fieldName, !name.isEmpty,
                              let (reqKey, rawVal) = resolvedValuesByFieldName[name] else { continue }
                        if ann.widgetFieldType == .button {
                            let isOn = rawVal.boolValue
                                ?? ["true", "1", "yes", "on"].contains((rawVal.stringValue ?? "").lowercased())
                            ann.buttonWidgetState = isOn ? .onState : .offState
                            filled += 1
                            matchedKeys.insert(reqKey)
                        } else if let val = rawVal.stringValue ?? rawVal.intValue.map({ "\($0)" }) ?? rawVal.doubleValue.map({ "\($0)" }) {
                            ann.widgetStringValue = val
                            filled += 1
                            matchedKeys.insert(reqKey)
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
                let unfilledSummary: String? = totalUnfilled == 0 ? nil : {
                    let pageSummary = unfilledByPage.prefix(4).joined(separator: "; ")
                    let pageOverflow = unfilledByPage.count > 4 ? "; +\(unfilledByPage.count - 4) more page(s)" : ""
                    return "Remaining unfilled text fields (\(totalUnfilled)): \(pageSummary)\(pageOverflow)"
                }()
                let summary = try Self.formatFillFormSummary(
                    filled: filled,
                    matchedKeys: matchedKeys,
                    requestedKeys: Array(fields.keys),
                    availableFieldNames: availableFieldNames,
                    unfilledSummary: unfilledSummary
                )
                summaries.append(summary)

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
                let sourceDoc: PDFDocument
                if let rawSrc = op.params["source"]?.stringValue ?? op.params["path"]?.stringValue,
                   !rawSrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let srcURL = try Self.resolveSafeInputPath(rawSrc, baseDir: effectiveBaseDir, allowedRoot: options.allowedRoot)
                    guard let loaded = PDFDocument(url: srcURL) else {
                        throw DocumentError("Could not open source PDF '\(rawSrc)'.")
                    }
                    sourceDoc = loaded
                } else {
                    sourceDoc = doc
                }
                let outDoc = PDFDocument()
                for p in pages where p >= 1 && p <= sourceDoc.pageCount {
                    if let page = sourceDoc.page(at: p - 1)?.copy() as? PDFPage {
                        outDoc.insert(page, at: outDoc.pageCount)
                    }
                }
                doc = outDoc
                summaries.append("Extracted page(s) \(pages)")

            case "merge":
                guard let paths = op.params["paths"]?.arrayValue?.compactMap(\.stringValue), !paths.isEmpty else {
                    throw DocumentError("Operation 'merge' requires 'paths' array of PDF file paths.")
                }
                var added = 0
                for rawPath in paths {
                    let candidateURL = try Self.resolveSafeInputPath(rawPath, baseDir: effectiveBaseDir, allowedRoot: options.allowedRoot)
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
                // Prefer surgical content-stream redaction (preserves selectable non-redacted text and vector fidelity,
                // matching Linux/Windows), verified fail-closed against PDFKit text search, annotations, and raw bytes.
                // Fall back to opaque page rasterization whenever any term still survives or cannot be stripped cleanly.
                var usedSurgicalRedaction = false
                if let currentData = doc.dataRepresentation(),
                   let (pureBytes, pureHits) = try? PurePDFEditor.redactText(data: currentData, terms: terms),
                   pureHits > 0,
                   let pureDoc = PDFDocument(data: pureBytes),
                   pureDoc.pageCount == doc.pageCount {
                    let lowerTerms = terms.map { $0.lowercased() }
                    let hasPDFKitLeak = terms.contains { !pureDoc.findString($0, withOptions: [.caseInsensitive]).isEmpty }
                    let rawLatin1 = (String(bytes: pureBytes, encoding: .isoLatin1) ?? "").lowercased()
                    let hasRawByteLeak = lowerTerms.contains { rawLatin1.contains($0) }
                    var hasAnnotationLeak = false
                    outerAnnot: for pIdx in 0..<pureDoc.pageCount {
                        guard let page = pureDoc.page(at: pIdx) else { continue }
                        for annot in page.annotations {
                            let blob = "\(annot.contents ?? "") \(annot.widgetStringValue ?? "")".lowercased()
                            if lowerTerms.contains(where: { blob.contains($0) }) {
                                hasAnnotationLeak = true
                                break outerAnnot
                            }
                        }
                    }
                    if !hasPDFKitLeak && !hasRawByteLeak && !hasAnnotationLeak {
                        doc = pureDoc
                        let affectedPages = max(boxesByPage.count, 1)
                        summaries.append("Redacted \(pureHits) occurrence(s) across \(affectedPages) page(s)")
                        usedSurgicalRedaction = true
                    }
                }
                if !usedSurgicalRedaction {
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
                }

            default:
                throw DocumentError("Unsupported PDF operation '\(op.op)'. Supported operations: fill_form, rotate_pages, delete_pages, extract_pages, merge, redact_text.")
            }
        }

        guard let afterData = doc.dataRepresentation() else {
            throw DocumentError("Failed to serialize updated PDF.")
        }
        let semanticDiff = diff(before: beforeData, after: afterData, relativePath: displayName)
            ?? DocumentSemanticDiff(relativePath: displayName, format: "pdf", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: afterData,
            summary: summaries.isEmpty ? "Updated PDF" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
        #else
        return try planEditCrossPlatform(
            displayName: displayName,
            baseDirectory: baseDirectory,
            beforeData: beforeData,
            operations: operations,
            options: options
        )
        #endif
    }

    /// Pure-Swift cross-platform PDF editing path (used on Linux/Windows and directly unit-testable on macOS).
    public func planEditCrossPlatform(
        at url: URL,
        beforeData: Data,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        try planEditCrossPlatform(
            displayName: url.lastPathComponent,
            baseDirectory: url.deletingLastPathComponent(),
            beforeData: beforeData,
            operations: operations,
            options: options
        )
    }

    private func planEditCrossPlatform(
        displayName: String,
        baseDirectory: URL,
        beforeData: Data,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        var workingData = beforeData
        var summaries: [String] = []
        let effectiveBaseDir = options.allowedRoot ?? baseDirectory

        for op in operations {
            switch op.op.lowercased() {
            case "fill_form":
                guard let fields = op.params["fields"]?.objectValue else {
                    throw DocumentError("Operation 'fill_form' requires 'fields' object.")
                }
                let fillRes = try PurePDFEditor.fillFormDetailed(data: workingData, fields: fields)
                let unfilledSummary: String? = fillRes.remainingUnfilledTextFields.isEmpty ? nil : {
                    let rem = fillRes.remainingUnfilledTextFields
                    let shownRem = rem.prefix(12).joined(separator: ", ")
                    let remOverflow = rem.count > 12 ? " (+\(rem.count - 12) more)" : ""
                    return "Remaining unfilled text fields (\(rem.count)): \(shownRem)\(remOverflow)"
                }()
                let summary = try Self.formatFillFormSummary(
                    filled: fillRes.filledCount,
                    matchedKeys: fillRes.matchedKeys,
                    requestedKeys: Array(fields.keys),
                    availableFieldNames: fillRes.availableFieldNames,
                    unfilledSummary: unfilledSummary
                )
                workingData = fillRes.data
                summaries.append(summary)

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
                let sourceData: Data
                if let rawSrc = op.params["source"]?.stringValue ?? op.params["path"]?.stringValue,
                   !rawSrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let srcURL = try Self.resolveSafeInputPath(rawSrc, baseDir: effectiveBaseDir, allowedRoot: options.allowedRoot)
                    sourceData = try Data(contentsOf: srcURL)
                } else {
                    sourceData = workingData
                }
                workingData = try PurePDFEditor.extractPages(data: sourceData, pages: pages)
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
                var mergeInputs: [String] = []
                for rawPath in paths {
                    let candidateURL = try Self.resolveSafeInputPath(rawPath, baseDir: effectiveBaseDir, allowedRoot: options.allowedRoot)
                    mergeInputs.append(candidateURL.path)
                }
                let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("da-merge-\(UUID().uuidString)", isDirectory: true)
                #if os(Windows)
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
                #else
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                #endif
                defer { try? FileManager.default.removeItem(at: tmpDir) }
                let tmpIn = tmpDir.appendingPathComponent("in.pdf")
                let tmpOut = tmpDir.appendingPathComponent("out.pdf")
                try workingData.write(to: tmpIn, options: .atomic)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: qpdf)
                proc.arguments = ["--empty", "--pages", tmpIn.path] + mergeInputs + ["--", tmpOut.path]
                proc.currentDirectoryURL = tmpDir
                let baseEnv = ProcessInfo.processInfo.environment
                proc.environment = Dictionary(uniqueKeysWithValues: ["PATH", "PATHEXT", "TMPDIR", "TEMP", "TMP", "SYSTEMROOT"].compactMap { k in
                    baseEnv.first(where: { $0.key.uppercased() == k }).map { ($0.key, $0.value) }
                })
                proc.standardOutput = FileHandle.nullDevice
                proc.standardError = FileHandle.nullDevice
                try proc.run()
                let deadline = ProcessInfo.processInfo.systemUptime + 30.0
                while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if proc.isRunning {
                    proc.terminate()
                    proc.waitUntilExit()
                    throw DocumentError("qpdf merge timed out after 30s.")
                }
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 || proc.terminationStatus == 3,
                      let merged = try? Data(contentsOf: tmpOut), !merged.isEmpty else {
                    throw DocumentError("qpdf merge failed (exit \(proc.terminationStatus)).")
                }
                workingData = merged
                summaries.append("Merged \(mergeInputs.count) PDF file(s)")

            default:
                throw DocumentError("Unsupported PDF operation '\(op.op)'. Supported operations: fill_form, rotate_pages, delete_pages, extract_pages, merge, redact_text.")
            }
        }

        let semanticDiff = diff(before: beforeData, after: workingData, relativePath: displayName)
            ?? DocumentSemanticDiff(relativePath: displayName, format: "pdf", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: workingData,
            summary: summaries.isEmpty ? "Updated PDF" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        // Support creating a new PDF directly from existing PDF(s) via `merge` or `extract_pages(source: ...)`
        // and chaining subsequent edits completely in memory (no temp seed file).
        let editOps: Set<String> = ["merge", "extract_pages", "rotate_pages", "delete_pages", "redact_text", "fill_form"]
        if let first = spec.operations.first, editOps.contains(first.op.lowercased()) {
            let firstOp = first.op.lowercased()
            let baseDir = spec.options.allowedRoot ?? url.deletingLastPathComponent()

            let seedData: Data
            let remainingOps: [DocumentOperation]
            if firstOp == "merge" {
                guard let paths = first.params["paths"]?.arrayValue?.compactMap(\.stringValue), !paths.isEmpty else {
                    throw DocumentError("Operation 'merge' requires a non-empty 'paths' array of PDF file paths.")
                }
                let firstURL = try Self.resolveSafeInputPath(paths[0], baseDir: baseDir, allowedRoot: spec.options.allowedRoot)
                seedData = try Data(contentsOf: firstURL)
                if paths.count > 1 {
                    var restParams = first.params
                    restParams["paths"] = .array(paths.dropFirst().map { .string($0) })
                    remainingOps = [DocumentOperation(op: "merge", params: restParams)] + Array(spec.operations.dropFirst())
                } else {
                    remainingOps = Array(spec.operations.dropFirst())
                }
            } else if firstOp == "extract_pages" {
                guard let rawSrc = first.params["source"]?.stringValue ?? first.params["path"]?.stringValue,
                      !rawSrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw DocumentError("Operation 'extract_pages' with create: true requires a 'source' PDF path (e.g. {\"op\":\"extract_pages\",\"source\":\"input.pdf\",\"pages\":[1,2]}), or edit the source PDF directly.")
                }
                let srcURL = try Self.resolveSafeInputPath(rawSrc, baseDir: baseDir, allowedRoot: spec.options.allowedRoot)
                seedData = try Data(contentsOf: srcURL)
                var cleanFirstParams = first.params
                cleanFirstParams.removeValue(forKey: "source")
                cleanFirstParams.removeValue(forKey: "path")
                remainingOps = [DocumentOperation(op: first.op, params: cleanFirstParams)] + Array(spec.operations.dropFirst())
            } else {
                throw DocumentError("Cannot run '\(first.op)' while creating a new PDF. First merge or extract from an existing PDF, or set create: false on an existing PDF.")
            }

            if remainingOps.isEmpty {
                let summary = "Created PDF '\(url.lastPathComponent)' from source PDF"
                return DocumentEditPlan(
                    proposedBytes: seedData,
                    summary: summary,
                    diff: DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pdf", summary: summary, unifiedText: summary)
                )
            }
            let edited = try planEdit(
                beforeData: seedData,
                displayName: url.lastPathComponent,
                baseDirectory: url.deletingLastPathComponent(),
                operations: remainingOps,
                options: spec.options
            )
            let summary = "Created PDF '\(url.lastPathComponent)' (\(edited.summary))"
            return DocumentEditPlan(
                proposedBytes: edited.proposedBytes,
                summary: summary,
                diff: DocumentSemanticDiff(
                    relativePath: url.lastPathComponent,
                    format: "pdf",
                    summary: summary,
                    pageChanges: edited.diff.pageChanges,
                    unifiedText: edited.diff.unifiedText.isEmpty ? summary : edited.diff.unifiedText
                )
            )
        }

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
            return (0..<doc.pageCount).map { Self.normalizeExtractedText(doc.page(at: $0)?.string ?? "") }
        }
        #endif
        return PurePDFParser.extractPages(from: data).map(Self.normalizeExtractedText)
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
                    var pages = full.components(separatedBy: "\u{0C}").map(Self.normalizeExtractedText)
                    if pages.last?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
                        pages.removeLast()
                    }
                    if !pages.isEmpty { return pages }
                }
            }
        }
        #endif
        let data = try Data(contentsOf: url)
        return PurePDFParser.extractPages(from: data).map(Self.normalizeExtractedText)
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
