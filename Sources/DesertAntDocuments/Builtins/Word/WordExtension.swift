import Foundation

/// Built-in zero-dependency Word / OpenDocument extension (`.docx`, `.odt`).
///
/// Supports structured outlines, heading-addressed reads (`@contract.docx#Pricing`), surgical OOXML
/// edits preserving run/paragraph styles, native Word Tracked Changes (`<w:ins>` / `<w:del>`),
/// review comments (`word/comments.xml`), creation, validation, and paragraph/table semantic diffs.
public struct WordExtension: DocumentExtension, Sendable {
    public let descriptor = DocumentExtensionDescriptor(
        id: "builtin.word",
        name: "Word Documents",
        version: "1.4.0",
        summary: "Native .docx and .odt reader, surgical editor with Word Tracked Changes and comments, creator, and semantic diff engine.",
        extensions: ["docx", "odt"],
        capabilities: [.read, .outline, .search, .edit, .create, .validate, .diff],
        priority: 100,
        source: .builtIn
    )

    public init() {}

    struct ExtractedBlock {
        let id: String
        let kind: String // "heading", "paragraph", "table"
        let headingLevel: Int?
        let section: String?
        let text: String
        let table: DocumentTable?
    }

    // MARK: - Outline

    public func outline(at url: URL) throws -> DocumentOutline {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        let blocks = ext == "odt" ? try extractODTBlocks(data: data) : try extractDOCXBlocks(data: data)
        var sections: [DocumentSection] = []
        var tableCount = 0
        for b in blocks {
            if b.kind == "heading" {
                sections.append(DocumentSection(
                    id: b.id,
                    title: b.text,
                    kind: "heading",
                    level: b.headingLevel ?? 1,
                    location: b.id
                ))
            } else if b.kind == "table", let tbl = b.table {
                tableCount += 1
                sections.append(DocumentSection(
                    id: b.id,
                    title: tbl.name,
                    kind: "table",
                    level: 2,
                    location: b.id,
                    itemCount: tbl.rows.count,
                    detail: tbl.headers.isEmpty ? nil : tbl.headers.prefix(6).joined(separator: ", ")
                ))
            }
        }
        return DocumentOutline(
            format: ext,
            fileName: url.lastPathComponent,
            summary: "\(blocks.count) blocks (\(sections.filter { $0.kind == "heading" }.count) headings, \(tableCount) tables)",
            metadata: ["blocks": String(blocks.count), "tables": String(tableCount)],
            sections: sections
        )
    }

    // MARK: - Read

    public func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        let allBlocks = ext == "odt" ? try extractODTBlocks(data: data) : try extractDOCXBlocks(
            data: data,
            includeTrackedChanges: request.includeTrackedChanges
        )
        let comments = (ext == "docx" && request.includeComments) ? extractDOCXComments(data: data) : []

        // Filter by requested #Section heading if provided
        let filtered: [ExtractedBlock]
        if let secQuery = request.section?.trimmingCharacters(in: .whitespacesAndNewlines), !secQuery.isEmpty {
            let targetLower = secQuery.lowercased()
            if let startIdx = allBlocks.firstIndex(where: {
                $0.kind == "heading" && $0.text.lowercased().contains(targetLower)
            }) {
                let baseLevel = allBlocks[startIdx].headingLevel ?? 1
                var endIdx = allBlocks.count
                var sawBody = false
                for j in (startIdx + 1)..<allBlocks.count {
                    if allBlocks[j].kind == "heading" {
                        let lvl = allBlocks[j].headingLevel ?? 1
                        if sawBody && lvl <= baseLevel {
                            endIdx = j
                            break
                        }
                        if !sawBody && lvl < baseLevel {
                            endIdx = j
                            break
                        }
                    } else {
                        sawBody = true
                    }
                }
                filtered = Array(allBlocks[startIdx..<endIdx])
            } else if let exactID = allBlocks.firstIndex(where: { $0.id.caseInsensitiveCompare(secQuery) == .orderedSame }) {
                filtered = [allBlocks[exactID]]
            } else {
                filtered = allBlocks.filter { $0.section?.lowercased().contains(targetLower) == true }
            }
        } else {
            filtered = allBlocks
        }

        let start = max(0, (request.offset ?? 1) - 1)
        let limit = request.limit ?? 200
        let end = min(filtered.count, start + limit)
        let slice = start < end ? Array(filtered[start..<end]) : []

        var lines: [String] = []
        var tables: [DocumentTable] = []
        var blocksOut: [DocumentBlock] = []
        var sections: [DocumentSection] = []
        var truncated = end < filtered.count

        for b in slice {
            blocksOut.append(DocumentBlock(id: b.id, kind: b.kind, section: b.section, text: b.text))
            if b.kind == "heading" {
                let hashes = String(repeating: "#", count: max(1, min(6, b.headingLevel ?? 1)))
                lines.append("\(hashes) \(b.text)  [\(b.id)]")
                sections.append(DocumentSection(id: b.id, title: b.text, kind: "heading", level: b.headingLevel ?? 1, location: b.id))
            } else if b.kind == "table", let tbl = b.table {
                tables.append(tbl)
                lines.append("[\(b.id)] Table:")
                if !tbl.headers.isEmpty {
                    lines.append("| " + tbl.headers.joined(separator: " | ") + " |")
                    lines.append("| " + tbl.headers.map { _ in "---" }.joined(separator: " | ") + " |")
                }
                for row in tbl.rows {
                    lines.append("| " + row.map { $0.replacingOccurrences(of: "|", with: "\\|") }.joined(separator: " | ") + " |")
                }
            } else {
                lines.append("[\(b.id)] \(b.text)")
            }
            if lines.joined(separator: "\n").utf8.count >= request.maxBytes {
                truncated = true
                break
            }
        }

        if !comments.isEmpty && !truncated {
            lines.append("\n## Comments")
            for c in comments {
                lines.append("- [Comment \(c.id) by \(c.author)]: \(c.text)")
            }
        }

        return DocumentReadResult(
            format: ext,
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? "blocks \(start + 1)-\(end)",
            totalUnits: filtered.count,
            truncated: truncated,
            sections: sections,
            tables: tables,
            blocks: blocksOut,
            metadata: ["comments": String(comments.count)]
        )
    }

    // MARK: - Search

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        let blocks = ext == "odt" ? try extractODTBlocks(data: data) : try extractDOCXBlocks(data: data, includeTrackedChanges: false)
        var hits: [DocumentSearchHit] = []
        for b in blocks {
            if let matched = DocumentSearchHelper.matches(b.text, query: query) {
                let loc = b.section.map { "\($0) [\(b.id)]" } ?? b.id
                let snippet = b.text.count > 240 ? String(b.text.prefix(240)) + "..." : b.text
                hits.append(DocumentSearchHit(location: loc, section: b.section, snippet: snippet, matchText: matched))
                if hits.count >= query.maxMatches { break }
            }
        }
        return hits
    }

    // MARK: - Surgical Edit & Create

    public func planEdit(
        at url: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        let ext = url.pathExtension.lowercased()
        guard ext == "docx" else {
            throw DocumentError("Surgical editing is supported for .docx (got .\(ext)).")
        }
        let beforeData = try Data(contentsOf: url)
        var archive = try OOXMLArchive(data: beforeData)
        let summaries = try applyDOCXOperations(&archive, operations: operations, options: options)
        let afterData = archive.serialize()
        let semanticDiff = diff(before: beforeData, after: afterData, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "docx", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: afterData,
            summary: summaries.isEmpty ? "Updated document" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        let ext = url.pathExtension.lowercased()
        guard ext == "docx" else {
            throw DocumentError("Creating new documents is supported for .docx (got .\(ext)).")
        }
        var archive = try OOXMLArchive(data: Self.minimalDOCXData(title: spec.title))
        let summaries = try applyDOCXOperations(&archive, operations: spec.operations, options: spec.options)
        let bytes = archive.serialize()
        let semanticDiff = diff(before: Data(), after: bytes, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "docx", summary: "Created \(url.lastPathComponent)", unifiedText: "Created \(url.lastPathComponent)")
        return DocumentEditPlan(
            proposedBytes: bytes,
            summary: summaries.isEmpty ? "Created '\(url.lastPathComponent)'" : "Created '\(url.lastPathComponent)': \(summaries.joined(separator: "; "))",
            diff: semanticDiff
        )
    }

    // MARK: - Validate & Diff

    public func validate(at url: URL) -> [DocumentValidationIssue] {
        let ext = url.pathExtension.lowercased()
        if ext == "odt" {
            do {
                let archive = try OOXMLArchive(url: url)
                guard archive.contains("content.xml") else {
                    return [DocumentValidationIssue(code: "missing_content_xml", message: "ODT is missing content.xml.")]
                }
                _ = try XMLMini.parse(try archive.readUTF8("content.xml"))
                return []
            } catch {
                return [DocumentValidationIssue(code: "corrupt_odt", message: error.localizedDescription)]
            }
        }
        guard ext == "docx" else { return [] }
        do {
            let archive = try OOXMLArchive(url: url)
            guard archive.contains("word/document.xml") else {
                return [DocumentValidationIssue(code: "missing_document_xml", message: "DOCX is missing word/document.xml.")]
            }
            _ = try XMLMini.parse(try archive.readUTF8("word/document.xml"))
            if archive.contains("word/comments.xml") {
                _ = try XMLMini.parse(try archive.readUTF8("word/comments.xml"))
            }
            return []
        } catch {
            return [DocumentValidationIssue(code: "corrupt_docx", message: error.localizedDescription)]
        }
    }

    public func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        guard (relativePath as NSString).pathExtension.lowercased() == "docx" else { return nil }
        let left = before.isEmpty ? [] : ((try? extractDOCXBlocks(data: before)) ?? [])
        guard let right = try? extractDOCXBlocks(data: after) else { return nil }

        var changes: [ParagraphChange] = []
        var lines: [String] = []
        let maxCount = max(left.count, right.count)
        for i in 0..<maxCount {
            let a = i < left.count ? left[i] : nil
            let b = i < right.count ? right[i] : nil
            if a?.text == b?.text { continue }
            let id = b?.id ?? a?.id ?? "P\(i + 1)"
            let sec = b?.section ?? a?.section
            let tracked = (b?.text.contains("{+") == true) || (b?.text.contains("{-") == true)
            changes.append(ParagraphChange(id: id, section: sec, before: a?.text, after: b?.text, tracked: tracked))
            if let at = a?.text { lines.append("- [\(id)] \(at)") }
            if let bt = b?.text { lines.append("+ [\(id)] \(bt)") }
        }
        let summary = changes.isEmpty ? "No paragraph changes" : "\(changes.count) block(s) changed"
        return DocumentSemanticDiff(
            relativePath: relativePath,
            format: "docx",
            summary: summary,
            paragraphChanges: changes,
            unifiedText: lines.prefix(120).joined(separator: "\n")
        )
    }

    // MARK: - DOCX Extraction

    private func extractDOCXBlocks(data: Data, includeTrackedChanges: Bool = true) throws -> [ExtractedBlock] {
        let archive = try OOXMLArchive(data: data)
        let root = try XMLMini.parse(try archive.readUTF8("word/document.xml"))
        guard let body = root.firstChild(localName: "body") else { return [] }
        let styleLevels = loadStyleOutlineLevels(from: archive)

        var blocks: [ExtractedBlock] = []
        var pCount = 0
        var tCount = 0
        var currentSection: String? = nil

        func collectBlocks(from container: XMLNode) {
            for child in container.elementChildren {
                if child.localName == "sdt" {
                    if let content = child.firstChild(localName: "sdtContent") {
                        collectBlocks(from: content)
                    }
                    continue
                }
                if child.localName == "p" {
                    pCount += 1
                    let text = extractParagraphText(child, includeTrackedChanges: includeTrackedChanges)
                    if text.isEmpty { continue }
                    let headingLevel = detectHeadingLevel(child, styleLevels: styleLevels)
                    if headingLevel != nil { currentSection = text }
                    blocks.append(ExtractedBlock(
                        id: "P\(pCount)",
                        kind: headingLevel != nil ? "heading" : "paragraph",
                        headingLevel: headingLevel,
                        section: currentSection,
                        text: text,
                        table: nil
                    ))
                } else if child.localName == "tbl" {
                    tCount += 1
                    var rows: [[String]] = []
                    for tr in child.children(localName: "tr") {
                        var cells: [String] = []
                        for tc in tr.children(localName: "tc") {
                            let cellText = tc.children(localName: "p")
                                .map { extractParagraphText($0, includeTrackedChanges: includeTrackedChanges) }
                                .filter { !$0.isEmpty }
                                .joined(separator: " ")
                            cells.append(cellText)
                        }
                        rows.append(cells)
                    }
                    let headers = rows.first ?? []
                    let bodyRows = rows.count > 1 ? Array(rows.dropFirst()) : []
                    let flatText = rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")
                    blocks.append(ExtractedBlock(
                        id: "T\(tCount)",
                        kind: "table",
                        headingLevel: nil,
                        section: currentSection,
                        text: flatText,
                        table: DocumentTable(name: "Table \(tCount)", headers: headers, rows: bodyRows)
                    ))
                }
            }
        }
        collectBlocks(from: body)
        return blocks
    }

    private func extractParagraphText(_ p: XMLNode, includeTrackedChanges: Bool) -> String {
        var out = ""
        for child in p.elementChildren {
            switch child.localName {
            case "r":
                out.append(extractRunText(child))
            case "hyperlink":
                for r in child.children(localName: "r") { out.append(extractRunText(r)) }
            case "ins":
                let inserted = child.children(localName: "r").map { extractRunText($0) }.joined()
                if !inserted.isEmpty {
                    out.append(includeTrackedChanges ? "{+\(inserted)+}" : inserted)
                }
            case "del":
                if includeTrackedChanges {
                    let deleted = child.descendants(localName: "delText").map { $0.allText() }.joined()
                    if !deleted.isEmpty { out.append("{-\(deleted)-}") }
                }
            default:
                break
            }
        }
        return out
    }

    private func extractRunText(_ r: XMLNode) -> String {
        var out = ""
        for child in r.elementChildren {
            switch child.localName {
            case "t": out.append(child.allText())
            case "tab": out.append("\t")
            case "br", "cr": out.append("\n")
            case "noBreakHyphen": out.append("-")
            default: break
            }
        }
        return out
    }

    /// Collects top-level `<w:p>` or `<w:tbl>` elements traversing `<w:sdt>/<w:sdtContent>`
    /// identically to `extractDOCXBlocks`, so `P#` and `table` indices stay 100% consistent.
    private func collectFlowElements(in container: XMLNode, localName: String) -> [XMLNode] {
        var result: [XMLNode] = []
        for child in container.elementChildren {
            if child.localName == "sdt" {
                if let content = child.firstChild(localName: "sdtContent") {
                    result.append(contentsOf: collectFlowElements(in: content, localName: localName))
                }
            } else if child.localName == localName {
                result.append(child)
            }
        }
        return result
    }

    private func normalizeForFuzzyMatch(_ s: String) -> (normalized: String, indexMap: [Int]) {
        var normChars: [Character] = []
        var map: [Int] = []
        let chars = Array(s)
        var prevWasSpace = false
        for (idx, ch) in chars.enumerated() {
            let mapped: Character
            switch ch {
            case "\u{00A0}", "\u{202F}", "\u{2007}", "\u{2009}", "\t", "\n", "\r":
                mapped = " "
            case "\u{2018}", "\u{2019}", "\u{201A}", "\u{2032}":
                mapped = "'"
            case "\u{201C}", "\u{201D}", "\u{201E}", "\u{2033}":
                mapped = "\""
            case "\u{2013}", "\u{2014}", "\u{2011}", "\u{2212}":
                mapped = "-"
            case "\u{00AD}", "\u{200B}":
                continue
            default:
                mapped = ch
            }
            if mapped == " " {
                if prevWasSpace { continue }
                prevWasSpace = true
            } else {
                prevWasSpace = false
            }
            normChars.append(mapped)
            map.append(idx)
        }
        return (String(normChars), map)
    }

    /// Locates `target` in `source` using exact match first, then whitespace/NBSP/smart-quote/dash
    /// normalized matching, returning exact character-offset bounds `(start, end)` in `source`.
    private func findMatchBounds(in source: String, target: String) -> (start: Int, end: Int)? {
        if let exact = source.range(of: target) {
            let s = source.distance(from: source.startIndex, to: exact.lowerBound)
            let e = source.distance(from: source.startIndex, to: exact.upperBound)
            return (s, e)
        }
        let srcNorm = normalizeForFuzzyMatch(source)
        let tgtNorm = normalizeForFuzzyMatch(target).normalized
        guard !tgtNorm.isEmpty, let normRange = srcNorm.normalized.range(of: tgtNorm) else {
            return nil
        }
        let nStart = srcNorm.normalized.distance(from: srcNorm.normalized.startIndex, to: normRange.lowerBound)
        let nEnd = srcNorm.normalized.distance(from: srcNorm.normalized.startIndex, to: normRange.upperBound)
        guard nStart < srcNorm.indexMap.count, nEnd > nStart, (nEnd - 1) < srcNorm.indexMap.count else {
            return nil
        }
        let origStart = srcNorm.indexMap[nStart]
        let origEnd = srcNorm.indexMap[nEnd - 1] + 1
        return (origStart, origEnd)
    }

    private func loadStyleOutlineLevels(from archive: OOXMLArchive) -> [String: Int] {
        guard archive.contains("word/styles.xml"),
              let xml = try? archive.readUTF8("word/styles.xml"),
              let root = try? XMLMini.parse(xml) else {
            return [:]
        }
        var out: [String: Int] = [:]
        for style in root.children(localName: "style") {
            guard let id = style.attribute("styleId"), !id.isEmpty else { continue }
            if let lvlStr = style.firstChild(localName: "pPr")?.firstChild(localName: "outlineLvl")?.attribute("val"),
               let lvl = Int(lvlStr), lvl >= 0 && lvl <= 5 {
                out[id.lowercased()] = lvl + 1
            }
        }
        return out
    }

    private func detectHeadingLevel(_ p: XMLNode, styleLevels: [String: Int] = [:]) -> Int? {
        guard let pPr = p.firstChild(localName: "pPr") else { return nil }
        if let pStyle = pPr.firstChild(localName: "pStyle"),
           let val = pStyle.attribute("val") {
            let low = val.lowercased()
            if let mapped = styleLevels[low] { return mapped }
            if low == "title" || low == "annexetitre" || low == "titre" { return 1 }
            if low == "titrearticle" || low == "subtitle" { return 2 }
            for prefix in ["heading", "titre", "kop", "überschrift", "uberschrift", "encabezado"] {
                if low.hasPrefix(prefix), let n = Int(low.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)) {
                    return max(1, min(6, n))
                }
            }
            if low.hasPrefix("h"), let n = Int(low.dropFirst(1)) {
                return max(1, min(6, n))
            }
        }
        if let outlineLvl = pPr.firstChild(localName: "outlineLvl"),
           let valStr = outlineLvl.attribute("val"),
           let lvl = Int(valStr), lvl >= 0 && lvl <= 5 {
            return lvl + 1
        }
        return nil
    }

    private struct WordComment {
        let id: String
        let author: String
        let text: String
    }

    private func extractDOCXComments(data: Data) -> [WordComment] {
        guard let archive = try? OOXMLArchive(data: data),
              archive.contains("word/comments.xml"),
              let xml = try? archive.readUTF8("word/comments.xml"),
              let root = try? XMLMini.parse(xml) else {
            return []
        }
        return root.children(localName: "comment").map { c in
            let id = c.attribute("id") ?? "0"
            let author = c.attribute("author") ?? "Unknown"
            let text = c.descendants(localName: "t").map { $0.allText() }.joined()
            return WordComment(id: id, author: author, text: text)
        }
    }

    // MARK: - DOCX Surgical Operations (with Native Tracked Changes & Comments)

    private func applyDOCXOperations(
        _ archive: inout OOXMLArchive,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> [String] {
        let docRoot = try XMLMini.parse(try archive.readUTF8("word/document.xml"))
        guard let body = docRoot.firstChild(localName: "body") else {
            throw DocumentError("DOCX missing w:body.")
        }

        let isoDate = ISO8601DateFormatter().string(from: Date())
        let maxDocID = Self.maxExistingWordID(in: docRoot, archive: archive)
        var nextRevID = max(1, maxDocID + 1)
        var summaries: [String] = []

        for op in operations {
            let track = op.params["trackChanges"]?.boolValue ?? op.params["track_changes"]?.boolValue ?? options.trackChanges
            let author = op.params["author"]?.stringValue ?? options.author

            switch op.op.lowercased() {
            case "replace_text":
                guard let old = op.params["old"]?.stringValue, !old.isEmpty,
                      let replacement = op.params["new"]?.stringValue else {
                    throw DocumentError("Operation 'replace_text' requires 'old' and 'new'.")
                }
                let replaceAll = op.params["all"]?.boolValue ?? false
                var count = 0
                for p in body.descendants(localName: "p") {
                    let replacedHere = replaceInParagraphPreservingRuns(
                        p,
                        old: old,
                        new: replacement,
                        replaceAll: replaceAll,
                        tracked: track,
                        author: author,
                        date: isoDate,
                        revID: &nextRevID
                    )
                    count += replacedHere
                    if !replaceAll && count > 0 { break }
                }
                if count == 0 {
                    // Fallback: target may span 2..6 consecutive sibling paragraphs within the same
                    // container (e.g. multi-line clause placeholders in legal DOCX files).
                    count += replaceAcrossConsecutiveParagraphs(
                        in: body,
                        old: old,
                        new: replacement,
                        replaceAll: replaceAll,
                        tracked: track,
                        author: author,
                        date: isoDate,
                        revID: &nextRevID
                    )
                }
                guard count > 0 else {
                    if let hint = closestParagraphHint(in: body, target: old) {
                        throw DocumentError("Text '\(old)' not found in document. Closest paragraph text: \"\(hint)\"")
                    }
                    throw DocumentError("Text '\(old)' not found in document.")
                }
                summaries.append("Replaced '\(old)' -> '\(replacement)' (\(count)x\(track ? ", tracked" : ""))")

            case "append_paragraph", "add_paragraph":
                guard let text = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation '\(op.op)' requires 'text'.")
                }
                let headingLevel = op.params["headingLevel"]?.intValue ?? op.params["heading_level"]?.intValue
                let p = makeParagraphNode(text: text, headingLevel: headingLevel, tracked: track, author: author, date: isoDate, revID: &nextRevID)
                insertBeforeSectPr(p, in: body)
                summaries.append("Added \(headingLevel != nil ? "heading" : "paragraph")")

            case "insert_after":
                guard let anchor = op.params["after"]?.stringValue,
                      let text = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation 'insert_after' requires 'after' and 'text'.")
                }
                let headingLevel = op.params["headingLevel"]?.intValue ?? op.params["heading_level"]?.intValue
                guard let idx = body.children.firstIndex(where: {
                    if case .element(let el) = $0, el.localName == "p" {
                        let txt = extractParagraphText(el, includeTrackedChanges: false)
                        return txt.contains(anchor) || findMatchBounds(in: txt, target: anchor) != nil
                    }
                    return false
                }) else {
                    throw DocumentError("Anchor paragraph containing '\(anchor)' not found.")
                }
                let p = makeParagraphNode(text: text, headingLevel: headingLevel, tracked: track, author: author, date: isoDate, revID: &nextRevID)
                body.children.insert(.element(p), at: idx + 1)
                summaries.append("Inserted paragraph after '\(anchor)'")

            case "replace_paragraph":
                guard let text = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation 'replace_paragraph' requires 'text'.")
                }
                let paragraphs = collectFlowElements(in: body, localName: "p")
                let targetIdx: Int
                if let idx = op.params["index"]?.intValue, idx >= 1, idx <= paragraphs.count {
                    targetIdx = idx - 1
                } else if let id = op.params["id"]?.stringValue, id.uppercased().hasPrefix("P"),
                          let idx = Int(id.dropFirst()), idx >= 1, idx <= paragraphs.count {
                    targetIdx = idx - 1
                } else {
                    throw DocumentError("Operation 'replace_paragraph' requires valid 1-based 'index' or 'id' (e.g. 'P2').")
                }
                let p = paragraphs[targetIdx]
                let oldText = extractParagraphText(p, includeTrackedChanges: false)
                let firstRunStyle = p.firstChild(localName: "r")?.firstChild(localName: "rPr")
                if track {
                    replaceInParagraphTracked(p, old: oldText, new: text, firstRunStyle: firstRunStyle, author: author, date: isoDate, revID: &nextRevID)
                } else {
                    rewriteParagraphContent(p, text: text, runStyle: firstRunStyle)
                }
                summaries.append("Updated P\(targetIdx + 1)\(track ? " (tracked)" : "")")

            case "set_table_cell":
                guard let tableNum = op.params["table"]?.intValue, tableNum >= 1,
                      let rowNum = op.params["row"]?.intValue, rowNum >= 1,
                      let colNum = op.params["col"]?.intValue, colNum >= 1,
                      let text = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation 'set_table_cell' requires 1-based 'table', 'row', 'col', and 'text'.")
                }
                let tables = collectFlowElements(in: body, localName: "tbl")
                guard tableNum <= tables.count else { throw DocumentError("Table \(tableNum) not found.") }
                let rows = tables[tableNum - 1].children(localName: "tr")
                guard rowNum <= rows.count else { throw DocumentError("Row \(rowNum) not found in table \(tableNum).") }
                let cells = rows[rowNum - 1].children(localName: "tc")
                guard colNum <= cells.count else { throw DocumentError("Column \(colNum) not found in row \(rowNum).") }
                let tc = cells[colNum - 1]
                let tcPr = tc.firstChild(localName: "tcPr")
                let existingPs = tc.children(localName: "p")
                let oldCellText = existingPs.map { extractParagraphText($0, includeTrackedChanges: false) }.filter { !$0.isEmpty }.joined(separator: " ")
                let targetP: XMLNode
                if let firstP = existingPs.first {
                    let style = firstP.firstChild(localName: "r")?.firstChild(localName: "rPr")
                    if track {
                        rewriteParagraphContent(firstP, text: oldCellText, runStyle: style)
                        replaceInParagraphTracked(firstP, old: oldCellText, new: text, firstRunStyle: style, author: author, date: isoDate, revID: &nextRevID)
                    } else {
                        rewriteParagraphContent(firstP, text: text, runStyle: style)
                    }
                    targetP = firstP
                } else {
                    targetP = makeParagraphNode(text: text, headingLevel: nil, tracked: track, author: author, date: isoDate, revID: &nextRevID)
                }
                tc.children = []
                if let tcPr { tc.children.append(.element(tcPr)) }
                tc.children.append(.element(targetP))
                summaries.append("Updated table \(tableNum) R\(rowNum)C\(colNum)\(track ? " (tracked)" : "")")

            case "append_table_row":
                guard let tableNum = op.params["table"]?.intValue, tableNum >= 1,
                      let cellsArr = op.params["cells"]?.arrayValue else {
                    throw DocumentError("Operation 'append_table_row' requires 'table' (1-based) and 'cells' array.")
                }
                let tables = collectFlowElements(in: body, localName: "tbl")
                guard tableNum <= tables.count else { throw DocumentError("Table \(tableNum) not found.") }
                let templateCells = tables[tableNum - 1].children(localName: "tr").last?.children(localName: "tc") ?? []
                let tr = XMLNode(name: "w:tr")
                for (cIdx, val) in cellsArr.enumerated() {
                    var tcChildren: [XMLNode.XMLChild] = []
                    if cIdx < templateCells.count, let templatePr = templateCells[cIdx].firstChild(localName: "tcPr") {
                        if let clonedPr = try? XMLMini.parse(templatePr.serialize(xmlDeclaration: false)) {
                            tcChildren.append(.element(clonedPr))
                        }
                    }
                    tcChildren.append(.element(makeParagraphNode(text: val.stringValue ?? "", headingLevel: nil, tracked: track, author: author, date: isoDate, revID: &nextRevID)))
                    tr.children.append(.element(XMLNode(name: "w:tc", children: tcChildren)))
                }
                tables[tableNum - 1].children.append(.element(tr))
                summaries.append("Appended row to table \(tableNum)")

            case "add_heading":
                guard let text = op.params["text"]?.stringValue, !text.isEmpty else {
                    throw DocumentError("Operation 'add_heading' requires 'text'.")
                }
                let level = max(1, min(6, op.params["level"]?.intValue ?? 1))
                let p = makeParagraphNode(text: text, headingLevel: level, tracked: track, author: author, date: isoDate, revID: &nextRevID)
                insertBeforeSectPr(p, in: body)
                summaries.append("Added heading (H\(level))")

            case "add_table":
                guard let rowsArr = op.params["rows"]?.arrayValue else {
                    throw DocumentError("Operation 'add_table' requires 'rows' (array of string arrays).")
                }
                let maxCols = max(1, rowsArr.map { ($0.arrayValue ?? []).count }.max() ?? 1)
                let colWidth = max(1200, 9360 / maxCols)
                let borderSides = ["top", "left", "bottom", "right", "insideH", "insideV"].map { side in
                    XMLNode.XMLChild.element(XMLNode(name: "w:\(side)", attributes: [("w:val", "single"), ("w:sz", "4"), ("w:space", "0"), ("w:color", "CCCCCC")]))
                }
                let tblPr = XMLNode(name: "w:tblPr", children: [
                    .element(XMLNode(name: "w:tblW", attributes: [("w:w", "0"), ("w:type", "auto")])),
                    .element(XMLNode(name: "w:tblBorders", children: borderSides)),
                ])
                let tblGrid = XMLNode(name: "w:tblGrid", children: (0..<maxCols).map { _ in
                    .element(XMLNode(name: "w:gridCol", attributes: [("w:w", String(colWidth))]))
                })
                let tbl = XMLNode(name: "w:tbl", children: [.element(tblPr), .element(tblGrid)])
                for rowVal in rowsArr {
                    let tr = XMLNode(name: "w:tr")
                    for cellVal in rowVal.arrayValue ?? [] {
                        let tc = XMLNode(name: "w:tc", children: [
                            .element(XMLNode(name: "w:tcPr", children: [
                                .element(XMLNode(name: "w:tcW", attributes: [("w:w", String(colWidth)), ("w:type", "dxa")]))
                            ])),
                            .element(makeParagraphNode(text: cellVal.stringValue ?? "", headingLevel: nil, tracked: false, author: author, date: isoDate, revID: &nextRevID))
                        ])
                        tr.children.append(.element(tc))
                    }
                    tbl.children.append(.element(tr))
                }
                insertBeforeSectPr(tbl, in: body)
                summaries.append("Added table (\(rowsArr.count) rows)")

            case "add_comment":
                guard let target = op.params["target"]?.stringValue,
                      let commentText = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation 'add_comment' requires 'target' and 'text'.")
                }
                let commentID = String(nextRevID); nextRevID += 1
                try appendComment(to: &archive, commentID: commentID, text: commentText, author: author, date: isoDate)
                guard let p = body.descendants(localName: "p").first(where: {
                    let txt = extractParagraphText($0, includeTrackedChanges: false)
                    return txt.contains(target) || findMatchBounds(in: txt, target: target) != nil
                }) else {
                    throw DocumentError("Target text '\(target)' not found for comment.")
                }
                // Always insert strictly AFTER <w:pPr> (even on pretty-printed XML with leading whitespace nodes!)
                let pPrIdx = p.children.firstIndex(where: {
                    if case .element(let el) = $0 { return el.localName == "pPr" }
                    return false
                })
                let insertIdx = pPrIdx.map { $0 + 1 } ?? 0
                p.children.insert(.element(XMLNode(name: "w:commentRangeStart", attributes: [("w:id", commentID)])), at: insertIdx)
                p.children.append(.element(XMLNode(name: "w:commentRangeEnd", attributes: [("w:id", commentID)])))
                p.children.append(.element(XMLNode(name: "w:r", children: [
                    .element(XMLNode(name: "w:commentReference", attributes: [("w:id", commentID)]))
                ])))
                summaries.append("Added comment #\(commentID) on '\(target)'")

            default:
                throw DocumentError("Unsupported Word operation '\(op.op)'. Supported operations: replace_text, insert_after, replace_paragraph, set_table_cell, add_table_row, add_heading, add_table, add_comment.")
            }
        }

        archive.setUTF8("word/document.xml", text: docRoot.serialize(xmlDeclaration: true))
        return summaries
    }

    private func replaceFirstOccurrence(in text: String, target: String, with replacement: String) -> String {
        guard let r = text.range(of: target) else { return text }
        var copy = text
        copy.replaceSubrange(r, with: replacement)
        return copy
    }

    private func rewriteParagraphContent(_ p: XMLNode, text: String, runStyle: XMLNode?) {
        let pPr = p.firstChild(localName: "pPr")
        p.children = []
        if let pPr { p.children.append(.element(pPr)) }
        p.children.append(.element(makeRunNode(text: text, style: runStyle)))
    }

    private func replaceInParagraphTracked(
        _ p: XMLNode,
        old: String,
        new: String,
        firstRunStyle: XMLNode?,
        author: String,
        date: String,
        revID: inout Int
    ) {
        let full = extractParagraphText(p, includeTrackedChanges: false)
        let pPr = p.firstChild(localName: "pPr")
        p.children = []
        if let pPr { p.children.append(.element(pPr)) }

        guard let range = full.range(of: old) else {
            p.children.append(.element(makeRunNode(text: full, style: firstRunStyle)))
            return
        }
        let prefix = String(full[..<range.lowerBound])
        let suffix = String(full[range.upperBound...])
        if !prefix.isEmpty {
            p.children.append(.element(makeRunNode(text: prefix, style: firstRunStyle)))
        }
        if !old.isEmpty {
            let delID = String(revID); revID += 1
            var delRunChildren: [XMLNode.XMLChild] = []
            if let s = firstRunStyle { delRunChildren.append(.element(s)) }
            delRunChildren.append(.element(XMLNode(name: "w:delText", attributes: [("xml:space", "preserve")], children: [.text(old)])))
            let delNode = XMLNode(
                name: "w:del",
                attributes: [("w:id", delID), ("w:author", author), ("w:date", date)],
                children: [.element(XMLNode(name: "w:r", children: delRunChildren))]
            )
            p.children.append(.element(delNode))
        }
        if !new.isEmpty {
            let insID = String(revID); revID += 1
            let insNode = XMLNode(
                name: "w:ins",
                attributes: [("w:id", insID), ("w:author", author), ("w:date", date)],
                children: [.element(makeRunNode(text: new, style: firstRunStyle))]
            )
            p.children.append(.element(insNode))
        }
        if !suffix.isEmpty {
            p.children.append(.element(makeRunNode(text: suffix, style: firstRunStyle)))
        }
    }

    private func makeRunNode(text: String, style: XMLNode?) -> XMLNode {
        var children: [XMLNode.XMLChild] = []
        if let style { children.append(.element(style)) }
        children.append(.element(XMLNode(name: "w:t", attributes: [("xml:space", "preserve")], children: [.text(text)])))
        return XMLNode(name: "w:r", children: children)
    }

    private func makeParagraphNode(
        text: String,
        headingLevel: Int?,
        tracked: Bool,
        author: String,
        date: String,
        revID: inout Int
    ) -> XMLNode {
        var children: [XMLNode.XMLChild] = []
        if let level = headingLevel {
            let style = XMLNode(name: "w:pStyle", attributes: [("w:val", "Heading\(max(1, min(6, level)))")])
            children.append(.element(XMLNode(name: "w:pPr", children: [.element(style)])))
        }
        let run = makeRunNode(text: text, style: nil)
        if tracked {
            let id = String(revID); revID += 1
            children.append(.element(XMLNode(
                name: "w:ins",
                attributes: [("w:id", id), ("w:author", author), ("w:date", date)],
                children: [.element(run)]
            )))
        } else {
            children.append(.element(run))
        }
        return XMLNode(name: "w:p", children: children)
    }

    private func insertBeforeSectPr(_ node: XMLNode, in body: XMLNode) {
        if let sectIdx = body.children.firstIndex(where: {
            if case .element(let el) = $0 { return el.localName == "sectPr" }
            return false
        }) {
            body.children.insert(.element(node), at: sectIdx)
        } else {
            body.children.append(.element(node))
        }
    }

    private static func maxExistingWordID(in docRoot: XMLNode, archive: OOXMLArchive) -> Int {
        var maxID = 0
        func scan(_ node: XMLNode) {
            if let raw = node.attribute("w:id") ?? node.attribute("id"), let n = Int(raw) {
                maxID = max(maxID, n)
            }
            for child in node.elementChildren { scan(child) }
        }
        scan(docRoot)
        if archive.contains("word/comments.xml"),
           let cRoot = try? XMLMini.parse(try archive.readUTF8("word/comments.xml")) {
            scan(cRoot)
        }
        return maxID
    }

    /// Run-preserving text replacement inside a `<w:p>` paragraph. Preserves untouched runs,
    /// inline bold/italic/color formatting, `<w:hyperlink>`, `<w:drawing>`, bookmarks, comments,
    /// prior tracked changes, and handles `replaceAll: true` with `tracked: true`.
    private func replaceInParagraphPreservingRuns(
        _ p: XMLNode,
        old: String,
        new: String,
        replaceAll: Bool,
        tracked: Bool,
        author: String,
        date: String,
        revID: inout Int
    ) -> Int {
        var totalReplaced = 0
        while true {
            struct RunSpan {
                let childIndex: Int
                let runNode: XMLNode
                let text: String
                let range: Range<Int>
            }
            var spans: [RunSpan] = []
            var full = ""
            var cursor = 0
            let allowedRunChildren: Set<String> = [
                "rPr", "t", "lastRenderedPageBreak", "noBreakHyphen", "softHyphen", "tab", "br", "cr"
            ]
            for (idx, child) in p.children.enumerated() {
                guard case .element(let el) = child, el.localName == "r" else { continue }
                let hasOpaqueChild = el.elementChildren.contains { c in
                    !allowedRunChildren.contains(c.localName)
                }
                if hasOpaqueChild { continue }
                let txt = extractRunText(el)
                guard !txt.isEmpty else { continue }
                let len = txt.count
                spans.append(RunSpan(childIndex: idx, runNode: el, text: txt, range: cursor..<(cursor + len)))
                full.append(txt)
                cursor += len
            }
            guard let bounds = findMatchBounds(in: full, target: old) else {
                let paraText = extractParagraphText(p, includeTrackedChanges: false)
                if totalReplaced == 0, let pBounds = findMatchBounds(in: paraText, target: old) {
                    let matchedSlice = String(Array(paraText)[pBounds.start..<pBounds.end])
                    let firstRunStyle = p.firstChild(localName: "r")?.firstChild(localName: "rPr")
                    if tracked {
                        replaceInParagraphTracked(p, old: matchedSlice, new: new, firstRunStyle: firstRunStyle, author: author, date: date, revID: &revID)
                    } else {
                        let updated = replaceAll ? paraText.replacingOccurrences(of: matchedSlice, with: new) : replaceFirstOccurrence(in: paraText, target: matchedSlice, with: new)
                        rewriteParagraphContent(p, text: updated, runStyle: firstRunStyle)
                    }
                    return 1
                }
                break
            }

            let matchStart = bounds.start
            let matchEnd = bounds.end
            let matchedText = String(Array(full)[matchStart..<matchEnd])
            let overlapping = spans.filter { $0.range.lowerBound < matchEnd && $0.range.upperBound > matchStart }
            guard let firstSpan = overlapping.first, let lastSpan = overlapping.last else { break }

            let prefixCount = max(0, matchStart - firstSpan.range.lowerBound)
            let suffixStartInLast = max(0, matchEnd - lastSpan.range.lowerBound)
            let prefixText = String(firstSpan.text.prefix(prefixCount))
            let suffixText = String(lastSpan.text.dropFirst(suffixStartInLast))
            let firstStyle = firstSpan.runNode.firstChild(localName: "rPr")
            let lastStyle = lastSpan.runNode.firstChild(localName: "rPr")

            var replacementChildren: [XMLNode.XMLChild] = []
            if !prefixText.isEmpty {
                replacementChildren.append(.element(makeRunNode(text: prefixText, style: firstStyle)))
            }
            if tracked {
                let delID = String(revID); revID += 1
                var delRunChildren: [XMLNode.XMLChild] = []
                if let s = firstStyle { delRunChildren.append(.element(s)) }
                delRunChildren.append(.element(XMLNode(name: "w:delText", attributes: [("xml:space", "preserve")], children: [.text(matchedText)])))
                replacementChildren.append(.element(XMLNode(
                    name: "w:del",
                    attributes: [("w:id", delID), ("w:author", author), ("w:date", date)],
                    children: [.element(XMLNode(name: "w:r", children: delRunChildren))]
                )))
                if !new.isEmpty {
                    let insID = String(revID); revID += 1
                    replacementChildren.append(.element(XMLNode(
                        name: "w:ins",
                        attributes: [("w:id", insID), ("w:author", author), ("w:date", date)],
                        children: [.element(makeRunNode(text: new, style: firstStyle))]
                    )))
                }
            } else if !new.isEmpty {
                replacementChildren.append(.element(makeRunNode(text: new, style: firstStyle)))
            }
            if !suffixText.isEmpty {
                replacementChildren.append(.element(makeRunNode(text: suffixText, style: lastStyle)))
            }

            let indicesToRemove = Set(overlapping.map(\.childIndex))
            let insertAt = firstSpan.childIndex
            var newChildren: [XMLNode.XMLChild] = []
            for (idx, ch) in p.children.enumerated() {
                if idx == insertAt {
                    newChildren.append(contentsOf: replacementChildren)
                }
                if !indicesToRemove.contains(idx) {
                    newChildren.append(ch)
                }
            }
            p.children = newChildren
            totalReplaced += 1
            if !replaceAll || (!tracked && (new.contains(old) || new.contains(matchedText))) { break }
        }
        return totalReplaced
    }

    private func appendComment(to archive: inout OOXMLArchive, commentID: String, text: String, author: String, date: String) throws {
        let commentsRoot: XMLNode
        if archive.contains("word/comments.xml") {
            commentsRoot = try XMLMini.parse(try archive.readUTF8("word/comments.xml"))
        } else {
            commentsRoot = XMLNode(
                name: "w:comments",
                attributes: [("xmlns:w", "http://schemas.openxmlformats.org/wordprocessingml/2006/main")]
            )
        }
        if archive.contains("word/_rels/document.xml.rels") {
            let rels = try XMLMini.parse(try archive.readUTF8("word/_rels/document.xml.rels"))
            let hasCommentsRel = rels.children(localName: "Relationship").contains {
                ($0.attribute("Type") ?? "").lowercased().contains("/comments")
            }
            if !hasCommentsRel {
                var maxRId = 0
                for rel in rels.children(localName: "Relationship") {
                    if let id = rel.attribute("Id"), id.hasPrefix("rId"), let n = Int(id.dropFirst(3)) {
                        maxRId = max(maxRId, n)
                    }
                }
                rels.children.append(.element(XMLNode(
                    name: "Relationship",
                    attributes: [
                        ("Id", "rId\(maxRId + 1)"),
                        ("Type", "http://schemas.openxmlformats.org/officeDocument/2006/relationships/comments"),
                        ("Target", "comments.xml"),
                    ]
                )))
                archive.setUTF8("word/_rels/document.xml.rels", text: rels.serialize(xmlDeclaration: true))
            }
        }
        if archive.contains("[Content_Types].xml") {
            let ct = try XMLMini.parse(try archive.readUTF8("[Content_Types].xml"))
            if !ct.children(localName: "Override").contains(where: { $0.attribute("PartName") == "/word/comments.xml" }) {
                ct.children.append(.element(XMLNode(
                    name: "Override",
                    attributes: [
                        ("PartName", "/word/comments.xml"),
                        ("ContentType", "application/vnd.openxmlformats-officedocument.wordprocessingml.comments+xml"),
                    ]
                )))
                archive.setUTF8("[Content_Types].xml", text: ct.serialize(xmlDeclaration: true))
            }
        }

        let commentNode = XMLNode(
            name: "w:comment",
            attributes: [("w:id", commentID), ("w:author", author), ("w:date", date)],
            children: [.element(XMLNode(name: "w:p", children: [.element(makeRunNode(text: text, style: nil))]))]
        )
        commentsRoot.children.append(.element(commentNode))
        archive.setUTF8("word/comments.xml", text: commentsRoot.serialize(xmlDeclaration: true))
    }

    /// Collects maximal contiguous runs of sibling `<w:p>` elements within each container
    /// (`body`, `<w:sdtContent>`, `<w:tc>`), never merging across tables, separate table cells,
    /// or nested drawing textboxes.
    private func collectContiguousParagraphGroups(in container: XMLNode) -> [[XMLNode]] {
        var groups: [[XMLNode]] = []
        var currentRun: [XMLNode] = []
        func flushRun() {
            if currentRun.count >= 2 {
                groups.append(currentRun)
            }
            currentRun.removeAll(keepingCapacity: true)
        }
        for child in container.elementChildren {
            switch child.localName {
            case "p":
                currentRun.append(child)
            case "sdt":
                flushRun()
                if let content = child.firstChild(localName: "sdtContent") {
                    groups.append(contentsOf: collectContiguousParagraphGroups(in: content))
                }
            case "tbl":
                flushRun()
                for tr in child.children(localName: "tr") {
                    for tc in tr.children(localName: "tc") {
                        groups.append(contentsOf: collectContiguousParagraphGroups(in: tc))
                    }
                }
            default:
                flushRun()
            }
        }
        flushRun()
        return groups
    }

    private func hasOpaqueStructuralChildren(_ p: XMLNode) -> Bool {
        let protectedNames: Set<String> = [
            "commentRangeStart", "commentRangeEnd", "commentReference",
            "bookmarkStart", "bookmarkEnd", "drawing", "pict", "object",
            "hyperlink", "ins", "del", "fldChar", "instrText",
            "footnoteReference", "endnoteReference",
        ]
        for node in p.elementChildren {
            if protectedNames.contains(node.localName) { return true }
            if node.localName == "r" {
                for rChild in node.elementChildren where protectedNames.contains(rChild.localName) {
                    return true
                }
            }
        }
        return false
    }

    /// Fallback when a `replace_text` target spans 2..6 consecutive sibling `<w:p>` paragraphs
    /// within the same container. Replaces the matched span across those paragraphs, preserving
    /// tracked `<w:del>`/`<w:ins>` markup when `tracked == true` so both Accept and Reject in
    /// Word remain faithful.
    private func replaceAcrossConsecutiveParagraphs(
        in body: XMLNode,
        old: String,
        new: String,
        replaceAll: Bool,
        tracked: Bool,
        author: String,
        date: String,
        revID: inout Int
    ) -> Int {
        let groups = collectContiguousParagraphGroups(in: body)
        var totalReplaced = 0

        for paragraphs in groups {
            let texts = paragraphs.map { extractParagraphText($0, includeTrackedChanges: false) }
            var startIdx = 0
            while startIdx < paragraphs.count - 1 {
                var combined = texts[startIdx]
                var offsets: [(pIdx: Int, start: Int, end: Int)] = [(startIdx, 0, combined.count)]
                let maxEnd = min(paragraphs.count, startIdx + 6)
                var matchedEndIdx: Int? = nil

                for endIdx in (startIdx + 1)..<maxEnd {
                    combined.append(" ")
                    let pStart = combined.count
                    combined.append(texts[endIdx])
                    offsets.append((endIdx, pStart, combined.count))
                    guard let bounds = findMatchBounds(in: combined, target: old) else { continue }
                    // Ensure the match actually starts inside `startIdx` and reaches `endIdx`.
                    guard bounds.start < offsets[0].end, bounds.end > offsets.last!.start else { continue }
                    // Never silently strip comments, bookmarks, drawings, hyperlinks, or prior tracked changes.
                    let spanParagraphs = paragraphs[startIdx...endIdx]
                    guard !spanParagraphs.contains(where: hasOpaqueStructuralChildren) else { continue }

                    let firstPara = paragraphs[startIdx]
                    let firstStyle = firstPara.firstChild(localName: "r")?.firstChild(localName: "rPr")
                    let firstChars = Array(texts[startIdx])
                    let clampedStart = min(bounds.start, firstChars.count)
                    let prefixInFirst = String(firstChars.prefix(clampedStart))
                    let deletedInFirst = String(firstChars.dropFirst(clampedStart))

                    let lastChars = Array(texts[endIdx])
                    let endLocal = min(lastChars.count, max(0, bounds.end - offsets.last!.start))
                    let deletedInLast = String(lastChars.prefix(endLocal))
                    let suffixInLast = String(lastChars.dropFirst(endLocal))

                    if tracked {
                        let firstPPr = firstPara.firstChild(localName: "pPr")
                        firstPara.children = firstPPr.map { [.element($0)] } ?? []
                        if !prefixInFirst.isEmpty {
                            firstPara.children.append(.element(makeRunNode(text: prefixInFirst, style: firstStyle)))
                        }
                        if !deletedInFirst.isEmpty {
                            let delID = String(revID); revID += 1
                            var delChildren: [XMLNode.XMLChild] = []
                            if let s = firstStyle { delChildren.append(.element(s)) }
                            delChildren.append(.element(XMLNode(name: "w:delText", attributes: [("xml:space", "preserve")], children: [.text(deletedInFirst)])))
                            firstPara.children.append(.element(XMLNode(
                                name: "w:del",
                                attributes: [("w:id", delID), ("w:author", author), ("w:date", date)],
                                children: [.element(XMLNode(name: "w:r", children: delChildren))]
                            )))
                        }
                        if !new.isEmpty {
                            let insID = String(revID); revID += 1
                            firstPara.children.append(.element(XMLNode(
                                name: "w:ins",
                                attributes: [("w:id", insID), ("w:author", author), ("w:date", date)],
                                children: [.element(makeRunNode(text: new, style: firstStyle))]
                            )))
                        }
                        for mid in (startIdx + 1)..<endIdx {
                            let p = paragraphs[mid]
                            let midText = texts[mid]
                            let midStyle = p.firstChild(localName: "r")?.firstChild(localName: "rPr")
                            let pPr = p.firstChild(localName: "pPr")
                            p.children = pPr.map { [.element($0)] } ?? []
                            if !midText.isEmpty {
                                let delID = String(revID); revID += 1
                                var delChildren: [XMLNode.XMLChild] = []
                                if let s = midStyle { delChildren.append(.element(s)) }
                                delChildren.append(.element(XMLNode(name: "w:delText", attributes: [("xml:space", "preserve")], children: [.text(midText)])))
                                p.children.append(.element(XMLNode(
                                    name: "w:del",
                                    attributes: [("w:id", delID), ("w:author", author), ("w:date", date)],
                                    children: [.element(XMLNode(name: "w:r", children: delChildren))]
                                )))
                            }
                        }
                        let lastPara = paragraphs[endIdx]
                        let lastStyle = lastPara.firstChild(localName: "r")?.firstChild(localName: "rPr")
                        let lastPPr = lastPara.firstChild(localName: "pPr")
                        lastPara.children = lastPPr.map { [.element($0)] } ?? []
                        if !deletedInLast.isEmpty {
                            let delID = String(revID); revID += 1
                            var delChildren: [XMLNode.XMLChild] = []
                            if let s = lastStyle { delChildren.append(.element(s)) }
                            delChildren.append(.element(XMLNode(name: "w:delText", attributes: [("xml:space", "preserve")], children: [.text(deletedInLast)])))
                            lastPara.children.append(.element(XMLNode(
                                name: "w:del",
                                attributes: [("w:id", delID), ("w:author", author), ("w:date", date)],
                                children: [.element(XMLNode(name: "w:r", children: delChildren))]
                            )))
                        }
                        if !suffixInLast.isEmpty {
                            lastPara.children.append(.element(makeRunNode(text: suffixInLast, style: lastStyle)))
                        }
                    } else {
                        rewriteParagraphContent(firstPara, text: prefixInFirst + new + suffixInLast, runStyle: firstStyle)
                        for mid in (startIdx + 1)...endIdx {
                            let p = paragraphs[mid]
                            let pPr = p.firstChild(localName: "pPr")
                            p.children = pPr.map { [.element($0)] } ?? []
                        }
                    }

                    totalReplaced += 1
                    matchedEndIdx = endIdx
                    break
                }

                if let consumedEnd = matchedEndIdx {
                    if !replaceAll { return totalReplaced }
                    startIdx = consumedEnd + 1
                } else {
                    startIdx += 1
                }
            }
        }
        return totalReplaced
    }

    /// Finds the closest paragraph snippet matching the leading words of `target` to help callers
    /// fix their `old` anchor without abandoning native tracked-change edits.
    private func closestParagraphHint(in body: XMLNode, target: String) -> String? {
        let normTarget = normalizeForFuzzyMatch(target).normalized.lowercased()
        let probes = [24, 14].compactMap { len -> String? in
            let p = String(normTarget.prefix(len)).trimmingCharacters(in: .whitespaces)
            return p.count >= 6 ? p : nil
        }
        guard !probes.isEmpty else { return nil }
        let paragraphs = body.descendants(localName: "p").map { p -> (raw: String, norm: String) in
            let raw = extractParagraphText(p, includeTrackedChanges: false)
            return (raw, normalizeForFuzzyMatch(raw).normalized.lowercased())
        }
        for probe in probes {
            if let match = paragraphs.first(where: { $0.norm.contains(probe) }) {
                return match.raw.count > 220 ? String(match.raw.prefix(220)) + "..." : match.raw
            }
        }
        return nil
    }
}
