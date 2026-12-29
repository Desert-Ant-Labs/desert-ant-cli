import Foundation

/// Built-in zero-dependency Presentations extension (`.pptx`).
///
/// Supports slide-by-slide outlines (`Slide 1`, `Slide 2`), body/table/speaker-note extraction,
/// search, surgical run-preserving text/notes/reorder/delete/add edits preserving slide masters & themes,
/// creation, validation, and semantic `SlideChange` diffs.
public struct SlidesExtension: DocumentExtension, Sendable {
    public let descriptor = DocumentExtensionDescriptor(
        id: "builtin.slides",
        name: "Presentations",
        version: "1.4.0",
        summary: "Native .pptx slide, table, and speaker-notes reader, surgical editor, creator, and slide diff engine.",
        extensions: ["pptx"],
        capabilities: [.read, .outline, .search, .edit, .create, .validate, .diff],
        priority: 100,
        source: .builtIn
    )

    public init() {}

    struct SlideInfo {
        let number: Int
        let entryPath: String
        let notesPath: String?
        let title: String
        let bodyLines: [String]
        let tables: [DocumentTable]
        let notes: String

        var combinedText: String {
            var parts: [String] = []
            if !title.isEmpty { parts.append("# \(title)") }
            parts.append(contentsOf: bodyLines)
            for t in tables {
                if !t.headers.isEmpty {
                    parts.append("| " + t.headers.joined(separator: " | ") + " |")
                    parts.append("| " + t.headers.map { _ in "---" }.joined(separator: " | ") + " |")
                }
                for row in t.rows { parts.append("| " + row.joined(separator: " | ") + " |") }
            }
            if !notes.isEmpty { parts.append("Notes: \(notes)") }
            return parts.joined(separator: "\n")
        }
    }

    // MARK: - Outline

    public func outline(at url: URL) throws -> DocumentOutline {
        let slides = try loadSlides(data: try Data(contentsOf: url))
        let sections = slides.map { s in
            var detailParts: [String] = ["\(s.bodyLines.count) line(s)"]
            if !s.tables.isEmpty { detailParts.append("\(s.tables.count) table(s)") }
            if !s.notes.isEmpty { detailParts.append("has notes") }
            return DocumentSection(
                id: "Slide \(s.number)",
                title: s.title.isEmpty ? "Slide \(s.number)" : s.title,
                kind: "slide",
                level: 1,
                location: "Slide \(s.number)",
                itemCount: s.bodyLines.count,
                detail: detailParts.joined(separator: " | ")
            )
        }
        return DocumentOutline(
            format: "pptx",
            fileName: url.lastPathComponent,
            summary: "\(slides.count) slide(s)",
            metadata: ["slides": String(slides.count)],
            sections: sections
        )
    }

    // MARK: - Read

    public func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        let slides = try loadSlides(data: try Data(contentsOf: url))
        let selected = filterSlides(slides, section: request.section, offset: request.offset, limit: request.limit)

        var lines: [String] = []
        var tablesOut: [DocumentTable] = []
        var blocksOut: [DocumentBlock] = []
        var sectionsOut: [DocumentSection] = []
        var truncated = selected.count < slides.count && request.section == nil

        for s in selected {
            let title = s.title.isEmpty ? "Slide \(s.number)" : s.title
            sectionsOut.append(DocumentSection(id: "Slide \(s.number)", title: title, kind: "slide", level: 1, location: "Slide \(s.number)"))
            lines.append("## Slide \(s.number): \(title)")
            for line in s.bodyLines { lines.append("- \(line)") }
            for tbl in s.tables {
                tablesOut.append(tbl)
                if !tbl.headers.isEmpty {
                    lines.append("| " + tbl.headers.joined(separator: " | ") + " |")
                    lines.append("| " + tbl.headers.map { _ in "---" }.joined(separator: " | ") + " |")
                }
                for row in tbl.rows { lines.append("| " + row.joined(separator: " | ") + " |") }
            }
            if !s.notes.isEmpty {
                lines.append("Speaker notes: \(s.notes)")
            }
            blocksOut.append(DocumentBlock(id: "Slide \(s.number)", kind: "slide", section: title, text: s.combinedText))
            if lines.joined(separator: "\n").utf8.count >= request.maxBytes {
                truncated = true
                break
            }
        }

        let rangeDesc = selected.isEmpty ? "empty" : "slides \(selected.first!.number)-\(selected.last!.number)"
        return DocumentReadResult(
            format: "pptx",
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? rangeDesc,
            totalUnits: slides.count,
            truncated: truncated,
            sections: sectionsOut,
            tables: tablesOut,
            blocks: blocksOut,
            metadata: ["slides": String(slides.count)]
        )
    }

    // MARK: - Search

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        let slides = try loadSlides(data: try Data(contentsOf: url))
        let compiled = query.isRegex ? DocumentSearchHelper.compileRegex(for: query) : nil
        if query.isRegex && compiled == nil { return [] }
        var hits: [DocumentSearchHit] = []
        for s in slides {
            let title = s.title.isEmpty ? "Slide \(s.number)" : s.title
            var lines = [s.title] + s.bodyLines
            for tbl in s.tables {
                if !tbl.headers.isEmpty { lines.append(tbl.headers.joined(separator: " | ")) }
                for row in tbl.rows { lines.append(row.joined(separator: " | ")) }
            }
            if !s.notes.isEmpty { lines.append("Notes: \(s.notes)") }
            for line in lines where !line.isEmpty {
                if let matched = DocumentSearchHelper.matches(line, query: query, compiledRegex: compiled) {
                    hits.append(DocumentSearchHit(
                        location: "Slide \(s.number)",
                        section: title,
                        snippet: line.count > 240 ? String(line.prefix(240)) + "..." : line,
                        matchText: matched
                    ))
                    if hits.count >= query.maxMatches { return hits }
                }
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
        let beforeData = try Data(contentsOf: url)
        var archive = try OOXMLArchive(data: beforeData)
        let summaries = try applyPPTXOperations(&archive, operations: operations)
        let afterData = archive.serialize()
        let semanticDiff = diff(before: beforeData, after: afterData, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pptx", summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: afterData,
            summary: summaries.isEmpty ? "Updated presentation" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        var archive = try OOXMLArchive(data: Self.minimalPPTXData(title: spec.title ?? "Presentation"))
        let summaries = try applyPPTXOperations(&archive, operations: spec.operations)
        let bytes = archive.serialize()
        let semanticDiff = diff(before: Data(), after: bytes, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "pptx", summary: "Created \(url.lastPathComponent)", unifiedText: "Created \(url.lastPathComponent)")
        return DocumentEditPlan(
            proposedBytes: bytes,
            summary: summaries.isEmpty ? "Created '\(url.lastPathComponent)'" : "Created '\(url.lastPathComponent)': \(summaries.joined(separator: "; "))",
            diff: semanticDiff
        )
    }

    // MARK: - Validate & Diff

    public func validate(at url: URL) -> [DocumentValidationIssue] {
        do {
            let archive = try OOXMLArchive(url: url)
            guard archive.contains("ppt/presentation.xml") else {
                return [DocumentValidationIssue(code: "missing_presentation_xml", message: "PPTX is missing ppt/presentation.xml.")]
            }
            _ = try XMLMini.parse(try archive.readUTF8("ppt/presentation.xml"))
            for path in slideEntryPaths(in: archive) {
                _ = try XMLMini.parse(try archive.readUTF8(path))
            }
            return []
        } catch {
            return [DocumentValidationIssue(code: "corrupt_pptx", message: error.localizedDescription)]
        }
    }

    public func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        guard (relativePath as NSString).pathExtension.lowercased() == "pptx" else { return nil }
        let left = before.isEmpty ? [] : ((try? loadSlides(data: before)) ?? [])
        guard let right = try? loadSlides(data: after) else { return nil }

        var changes: [SlideChange] = []
        var lines: [String] = []
        for i in 0..<max(left.count, right.count) {
            let a = i < left.count ? left[i] : nil
            let b = i < right.count ? right[i] : nil
            if a?.combinedText == b?.combinedText { continue }
            let kind: String
            if a == nil { kind = "added" }
            else if b == nil { kind = "deleted" }
            else { kind = "modified" }
            changes.append(SlideChange(slideNumber: i + 1, kind: kind, before: a?.combinedText, after: b?.combinedText))
            lines.append("Slide \(i + 1) (\(kind)):")
            if let at = a?.combinedText { lines.append("- " + at.replacingOccurrences(of: "\n", with: " / ")) }
            if let bt = b?.combinedText { lines.append("+ " + bt.replacingOccurrences(of: "\n", with: " / ")) }
        }
        return DocumentSemanticDiff(
            relativePath: relativePath,
            format: "pptx",
            summary: changes.isEmpty ? "No slide changes" : "\(changes.count) slide(s) changed",
            slideChanges: changes,
            unifiedText: lines.prefix(120).joined(separator: "\n")
        )
    }

    // MARK: - PPTX Internals

    private func slideEntryPaths(in archive: OOXMLArchive) -> [String] {
        var relTargets: [String: String] = [:]
        if archive.contains("ppt/_rels/presentation.xml.rels"),
           let relRoot = try? XMLMini.parse(try archive.readUTF8("ppt/_rels/presentation.xml.rels")) {
            for rel in relRoot.children(localName: "Relationship") {
                if let id = rel.attribute("Id"), let target = rel.attribute("Target") {
                    relTargets[id] = target
                }
            }
        }
        if archive.contains("ppt/presentation.xml"),
           let presRoot = try? XMLMini.parse(try archive.readUTF8("ppt/presentation.xml")),
           let sldIdLst = presRoot.firstChild(localName: "sldIdLst") {
            let ordered = sldIdLst.children(localName: "sldId").compactMap { node -> String? in
                guard let rId = node.attribute("r:id") ?? node.attribute("id"), let target = relTargets[rId] else { return nil }
                if target.hasPrefix("/ppt/") { return String(target.dropFirst()) }
                if target.hasPrefix("/") { return String(target.dropFirst()) }
                if target.hasPrefix("ppt/") { return target }
                return "ppt/\(target)"
            }
            return ordered
        }
        return archive.entryNames
            .filter { $0.hasPrefix("ppt/slides/slide") && $0.hasSuffix(".xml") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private func notesPath(forSlideEntry slidePath: String, in archive: OOXMLArchive) -> String? {
        let base = (slidePath as NSString).lastPathComponent
        let relsPath = "ppt/slides/_rels/\(base).rels"
        guard archive.contains(relsPath),
              let relRoot = try? XMLMini.parse(try archive.readUTF8(relsPath)) else {
            return nil
        }
        for rel in relRoot.children(localName: "Relationship") {
            if let type = rel.attribute("Type"), type.contains("notesSlide"), let target = rel.attribute("Target") {
                var cleaned = target
                if cleaned.hasPrefix("/") { cleaned.removeFirst() }
                cleaned = cleaned.replacingOccurrences(of: "../", with: "")
                let full = cleaned.hasPrefix("ppt/") ? cleaned : "ppt/\(cleaned)"
                if archive.contains(full) { return full }
            }
        }
        return nil
    }

    private func nextRelationshipID(in relRoot: XMLNode) -> String {
        var maxNum = 0
        for rel in relRoot.children(localName: "Relationship") {
            if let id = rel.attribute("Id"), id.hasPrefix("rId"), let n = Int(id.dropFirst(3)) {
                maxNum = max(maxNum, n)
            }
        }
        return "rId\(maxNum + 1)"
    }

    private func nextNumericSuffix(prefix: String, suffix: String, in names: [String]) -> Int {
        var maxNum = 0
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(suffix) {
            let mid = name.dropFirst(prefix.count).dropLast(suffix.count)
            if let n = Int(mid) { maxNum = max(maxNum, n) }
        }
        return maxNum + 1
    }

    private func extractSlideParagraphText(_ p: XMLNode) -> String {
        var out = ""
        for child in p.elementChildren {
            switch child.localName {
            case "r", "fld":
                out.append(child.children(localName: "t").map { $0.allText() }.joined())
            case "br":
                out.append("\n")
            default:
                break
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func loadSlides(data: Data) throws -> [SlideInfo] {
        let archive = try OOXMLArchive(data: data)
        let paths = slideEntryPaths(in: archive)
        var out: [SlideInfo] = []
        for (idx, path) in paths.enumerated() {
            guard archive.contains(path) else { continue }
            let root = try XMLMini.parse(try archive.readUTF8(path))
            var title = ""
            var bodyLines: [String] = []
            for sp in root.descendants(localName: "sp") {
                let phType = sp.descendants(localName: "ph").first?.attribute("type") ?? ""
                let paragraphs = sp.descendants(localName: "p")
                    .map { extractSlideParagraphText($0) }
                    .filter { !$0.isEmpty }
                if (phType == "title" || phType == "ctrTitle") && title.isEmpty, let first = paragraphs.first {
                    title = first
                    bodyLines.append(contentsOf: paragraphs.dropFirst())
                } else {
                    bodyLines.append(contentsOf: paragraphs)
                }
            }
            if title.isEmpty, let first = bodyLines.first {
                title = first
                bodyLines.removeFirst()
            }

            var tables: [DocumentTable] = []
            for tbl in root.descendants(localName: "tbl") {
                var rows: [[String]] = []
                for tr in tbl.children(localName: "tr") {
                    let cells = tr.children(localName: "tc").map { tc in
                        tc.descendants(localName: "p")
                            .map { extractSlideParagraphText($0) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                    }
                    rows.append(cells)
                }
                let headers = rows.first ?? []
                let body = rows.count > 1 ? Array(rows.dropFirst()) : []
                tables.append(DocumentTable(name: "Slide \(idx + 1) Table \(tables.count + 1)", headers: headers, rows: body))
            }

            let nPath = notesPath(forSlideEntry: path, in: archive)
            var notesText = ""
            if let nPath, let nRoot = try? XMLMini.parse(try archive.readUTF8(nPath)) {
                notesText = nRoot.descendants(localName: "p")
                    .map { extractSlideParagraphText($0) }
                    .filter { !$0.isEmpty }
                    .joined(separator: "\n")
            }

            out.append(SlideInfo(
                number: idx + 1,
                entryPath: path,
                notesPath: nPath,
                title: title,
                bodyLines: bodyLines,
                tables: tables,
                notes: notesText
            ))
        }
        return out
    }

    private func filterSlides(_ slides: [SlideInfo], section: String?, offset: Int?, limit: Int?) -> [SlideInfo] {
        if let sec = section?.trimmingCharacters(in: .whitespacesAndNewlines), !sec.isEmpty {
            let cleaned = sec.lowercased().replacingOccurrences(of: "slide", with: "").trimmingCharacters(in: .whitespaces)
            let parts = cleaned.split(separator: "-")
            if parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]) {
                return slides.filter { $0.number >= min(a, b) && $0.number <= max(a, b) }
            }
            if let single = Int(cleaned) {
                return slides.filter { $0.number == single }
            }
            return slides.filter { $0.title.lowercased().contains(sec.lowercased()) }
        }
        let start = max(1, offset ?? 1)
        let lim = limit ?? slides.count
        return slides.filter { $0.number >= start && $0.number < start + lim }
    }

    /// Replaces `old` with `replacement` inside an `<a:p>` paragraph while preserving `<a:rPr>` formatting
    /// on untouched runs and across split runs.
    private func replaceInSlideParagraphPreservingRuns(_ p: XMLNode, old: String, replacement: String) -> Bool {
        var changedAny = false
        while true {
            struct Span {
                let childIndex: Int
                let runNode: XMLNode
                let text: String
                let range: Range<Int>
            }
            var spans: [Span] = []
            var full = ""
            var cursor = 0
            for (idx, child) in p.children.enumerated() {
                guard case .element(let el) = child, el.localName == "r" else { continue }
                let txt = el.children(localName: "t").map { $0.allText() }.joined()
                guard !txt.isEmpty else { continue }
                let len = txt.count
                spans.append(Span(childIndex: idx, runNode: el, text: txt, range: cursor..<(cursor + len)))
                full.append(txt)
                cursor += len
            }
            guard let matchRange = full.range(of: old) else { break }
            let matchStart = full.distance(from: full.startIndex, to: matchRange.lowerBound)
            let matchEnd = full.distance(from: full.startIndex, to: matchRange.upperBound)
            let overlapping = spans.filter { $0.range.lowerBound < matchEnd && $0.range.upperBound > matchStart }
            guard let first = overlapping.first, let last = overlapping.last else { break }

            let prefix = String(first.text.prefix(max(0, matchStart - first.range.lowerBound)))
            let suffix = String(last.text.dropFirst(max(0, matchEnd - last.range.lowerBound)))
            let firstStyle = first.runNode.firstChild(localName: "rPr")
            let lastStyle = last.runNode.firstChild(localName: "rPr")

            func makeSlideRun(_ text: String, style: XMLNode?) -> XMLNode {
                var children: [XMLNode.XMLChild] = []
                if let style { children.append(.element(style)) }
                children.append(.element(XMLNode(name: "a:t", children: [.text(text)])))
                return XMLNode(name: "a:r", children: children)
            }

            var inserted: [XMLNode.XMLChild] = []
            if !prefix.isEmpty { inserted.append(.element(makeSlideRun(prefix, style: firstStyle))) }
            if !replacement.isEmpty { inserted.append(.element(makeSlideRun(replacement, style: firstStyle))) }
            if !suffix.isEmpty { inserted.append(.element(makeSlideRun(suffix, style: lastStyle))) }

            let toRemove = Set(overlapping.map(\.childIndex))
            let insertAt = first.childIndex
            var rebuilt: [XMLNode.XMLChild] = []
            for (idx, ch) in p.children.enumerated() {
                if idx == insertAt { rebuilt.append(contentsOf: inserted) }
                if !toRemove.contains(idx) { rebuilt.append(ch) }
            }
            p.children = rebuilt
            changedAny = true
            if replacement.contains(old) { break }
        }
        return changedAny
    }

    private func applyPPTXOperations(_ archive: inout OOXMLArchive, operations: [DocumentOperation]) throws -> [String] {
        var summaries: [String] = []
        for op in operations {
            switch op.op.lowercased() {
            case "replace_text":
                guard let old = op.params["old"]?.stringValue, !old.isEmpty,
                      let replacement = op.params["new"]?.stringValue else {
                    throw DocumentError("Operation 'replace_text' requires 'old' and 'new'.")
                }
                let slideNum = op.params["slide"]?.intValue
                let paths = slideEntryPaths(in: archive)
                let targets = slideNum.map { n -> [String] in
                    (n >= 1 && n <= paths.count) ? [paths[n - 1]] : []
                } ?? paths
                var hits = 0
                func applyReplace(oldNeedle: String, newText: String) throws -> Int {
                    var count = 0
                    for path in targets {
                        let root = try XMLMini.parse(try archive.readUTF8(path))
                        var changed = false
                        for p in root.descendants(localName: "p") {
                            if replaceInSlideParagraphPreservingRuns(p, old: oldNeedle, replacement: newText) {
                                changed = true
                                count += 1
                            }
                        }
                        if changed {
                            archive.setUTF8(path, text: root.serialize(xmlDeclaration: true))
                        }
                    }
                    return count
                }
                var appliedOld = old
                var appliedNew = replacement
                hits = try applyReplace(oldNeedle: old, newText: replacement)
                if hits == 0 {
                    // Models often copy Markdown heading/bullet prefixes ("# ", "## ", "- ") from
                    // read/diff output when targeting raw slide XML text.
                    let mdPrefixes = ["### ", "## ", "# ", "- "]
                    for prefix in mdPrefixes where old.hasPrefix(prefix) {
                        let strippedOld = String(old.dropFirst(prefix.count))
                        let strippedNew: String = {
                            for repPrefix in mdPrefixes where replacement.hasPrefix(repPrefix) {
                                return String(replacement.dropFirst(repPrefix.count))
                            }
                            return replacement
                        }()
                        if !strippedOld.isEmpty {
                            hits = try applyReplace(oldNeedle: strippedOld, newText: strippedNew)
                            if hits > 0 {
                                appliedOld = strippedOld
                                appliedNew = strippedNew
                                break
                            }
                        }
                    }
                }
                guard hits > 0 else {
                    var samples: [String] = []
                    for path in targets.prefix(3) {
                        if let root = try? XMLMini.parse(try archive.readUTF8(path)) {
                            let texts = root.descendants(localName: "t").map { $0.allText() }.joined(separator: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            if !texts.isEmpty {
                                samples.append(String(texts.prefix(120)))
                            }
                        }
                    }
                    let hint = samples.isEmpty ? "" : " Slide text starts with: \"\(samples.joined(separator: "\" | \""))\""
                    throw DocumentError("Text '\(old)' not found in presentation.\(hint)")
                }
                summaries.append("Replaced '\(appliedOld)' -> '\(appliedNew)' (\(hits)x)")

            case "set_notes":
                guard let slideNum = op.params["slide"]?.intValue,
                      let notes = op.params["text"]?.stringValue else {
                    throw DocumentError("Operation 'set_notes' requires 1-based 'slide' and 'text'.")
                }
                let paths = slideEntryPaths(in: archive)
                guard slideNum >= 1 && slideNum <= paths.count else {
                    throw DocumentError("Slide \(slideNum) not found.")
                }
                let slidePath = paths[slideNum - 1]
                let slideBase = (slidePath as NSString).lastPathComponent
                let existingNotes = notesPath(forSlideEntry: slidePath, in: archive)
                let nPath: String
                if let existingNotes {
                    nPath = existingNotes
                } else {
                    let nextNotesNum = nextNumericSuffix(prefix: "ppt/notesSlides/notesSlide", suffix: ".xml", in: archive.entryNames)
                    nPath = "ppt/notesSlides/notesSlide\(nextNotesNum).xml"
                }
                let notesBase = (nPath as NSString).lastPathComponent
                let noteParagraphs = notes.components(separatedBy: "\n").map { line in
                    "<a:p><a:r><a:t>\(XMLMini.escapeText(line))</a:t></a:r></a:p>"
                }.joined()
                let notesXML = """
                <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
                <p:notes xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
                  <p:cSld>
                    <p:spTree>
                      <p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>
                      <p:grpSpPr/>
                      <p:sp>
                        <p:nvSpPr><p:cNvPr id="2" name="Notes Placeholder 1"/><p:cNvSpPr><a:spLocks noGrp="1"/></p:cNvSpPr><p:nvPr><p:ph type="body" idx="1"/></p:nvPr></p:nvSpPr>
                        <p:spPr/>
                        <p:txBody><a:bodyPr/><a:lstStyle/>\(noteParagraphs)</p:txBody>
                      </p:sp>
                    </p:spTree>
                  </p:cSld>
                </p:notes>
                """
                archive.setUTF8(nPath, text: notesXML)

                let relsPath = "ppt/slides/_rels/\(slideBase).rels"
                let relRoot: XMLNode
                if archive.contains(relsPath), let parsed = try? XMLMini.parse(try archive.readUTF8(relsPath)) {
                    relRoot = parsed
                } else {
                    relRoot = XMLNode(
                        name: "Relationships",
                        attributes: [("xmlns", "http://schemas.openxmlformats.org/package/2006/relationships")]
                    )
                }
                if !relRoot.children(localName: "Relationship").contains(where: { ($0.attribute("Type") ?? "").contains("notesSlide") }) {
                    let rId = nextRelationshipID(in: relRoot)
                    relRoot.children.append(.element(XMLNode(
                        name: "Relationship",
                        attributes: [
                            ("Id", rId),
                            ("Type", "http://schemas.openxmlformats.org/officeDocument/2006/relationships/notesSlide"),
                            ("Target", "../notesSlides/\(notesBase)"),
                        ]
                    )))
                    archive.setUTF8(relsPath, text: relRoot.serialize(xmlDeclaration: true))
                }
                let notesRelsPath = "ppt/notesSlides/_rels/\(notesBase).rels"
                if !archive.contains(notesRelsPath) {
                    archive.setUTF8(notesRelsPath, text: """
                    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
                    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="../slides/\(slideBase)"/>
                    </Relationships>
                    """)
                }
                if archive.contains("[Content_Types].xml"),
                   let ctRoot = try? XMLMini.parse(try archive.readUTF8("[Content_Types].xml")) {
                    let partName = "/\(nPath)"
                    if !ctRoot.children(localName: "Override").contains(where: { $0.attribute("PartName") == partName }) {
                        ctRoot.children.append(.element(XMLNode(
                            name: "Override",
                            attributes: [
                                ("PartName", partName),
                                ("ContentType", "application/vnd.openxmlformats-officedocument.presentationml.notesSlide+xml"),
                            ]
                        )))
                        archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
                    }
                }
                summaries.append("Updated speaker notes on Slide \(slideNum)")

            case "add_slide":
                let title = op.params["title"]?.stringValue ?? ""
                let bullets = op.params["bullets"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let nextFileNum = nextNumericSuffix(prefix: "ppt/slides/slide", suffix: ".xml", in: archive.entryNames)
                let slideEntry = "ppt/slides/slide\(nextFileNum).xml"
                let presRoot = try XMLMini.parse(try archive.readUTF8("ppt/presentation.xml"))
                let sldIdLst: XMLNode
                if let existingLst = presRoot.firstChild(localName: "sldIdLst") {
                    sldIdLst = existingLst
                } else {
                    let created = XMLNode(name: "p:sldIdLst")
                    presRoot.children.append(.element(created))
                    sldIdLst = created
                }
                let maxSlideID = sldIdLst.children(localName: "sldId")
                    .compactMap { $0.attribute("id").flatMap(Int.init) }
                    .max() ?? 255
                let slideID = String(max(256, maxSlideID + 1))

                let relRoot = try XMLMini.parse(try archive.readUTF8("ppt/_rels/presentation.xml.rels"))
                let relID = nextRelationshipID(in: relRoot)
                archive.setUTF8(slideEntry, text: Self.makeSlideXML(title: title, bullets: bullets))

                if let layoutEntry = archive.entryNames.first(where: { $0.hasPrefix("ppt/slideLayouts/slideLayout") && $0.hasSuffix(".xml") }) {
                    let layoutBase = (layoutEntry as NSString).lastPathComponent
                    archive.setUTF8("ppt/slides/_rels/slide\(nextFileNum).xml.rels", text: """
                    <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
                    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
                      <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout" Target="../slideLayouts/\(layoutBase)"/>
                    </Relationships>
                    """)
                }

                sldIdLst.children.append(.element(XMLNode(name: "p:sldId", attributes: [("id", slideID), ("r:id", relID)])))
                archive.setUTF8("ppt/presentation.xml", text: presRoot.serialize(xmlDeclaration: true))

                relRoot.children.append(.element(XMLNode(
                    name: "Relationship",
                    attributes: [
                        ("Id", relID),
                        ("Type", "http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide"),
                        ("Target", "slides/slide\(nextFileNum).xml"),
                    ]
                )))
                archive.setUTF8("ppt/_rels/presentation.xml.rels", text: relRoot.serialize(xmlDeclaration: true))
                if archive.contains("[Content_Types].xml") {
                    let ctRoot = try XMLMini.parse(try archive.readUTF8("[Content_Types].xml"))
                    let partName = "/\(slideEntry)"
                    if !ctRoot.children(localName: "Override").contains(where: { $0.attribute("PartName") == partName }) {
                        ctRoot.children.append(.element(XMLNode(
                            name: "Override",
                            attributes: [
                                ("PartName", partName),
                                ("ContentType", "application/vnd.openxmlformats-officedocument.presentationml.slide+xml"),
                            ]
                        )))
                        archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
                    }
                }
                let displayNum = sldIdLst.children(localName: "sldId").count
                summaries.append("Added Slide \(displayNum) (\(title.isEmpty ? "untitled" : title))")

            case "reorder_slides":
                guard let order = op.params["order"]?.arrayValue?.compactMap(\.intValue), !order.isEmpty else {
                    throw DocumentError("Operation 'reorder_slides' requires 1-based 'order' array.")
                }
                let presRoot = try XMLMini.parse(try archive.readUTF8("ppt/presentation.xml"))
                guard let sldIdLst = presRoot.firstChild(localName: "sldIdLst") else {
                    throw DocumentError("PPTX missing sldIdLst.")
                }
                let existing = sldIdLst.children(localName: "sldId")
                guard order.count == existing.count, Set(order) == Set(1...existing.count) else {
                    throw DocumentError("Order must be a permutation of 1...\(existing.count).")
                }
                sldIdLst.children = order.map { .element(existing[$0 - 1]) }
                archive.setUTF8("ppt/presentation.xml", text: presRoot.serialize(xmlDeclaration: true))
                summaries.append("Reordered slides to \(order)")

            case "delete_slide":
                guard let slideNum = op.params["slide"]?.intValue else {
                    throw DocumentError("Operation 'delete_slide' requires 1-based 'slide'.")
                }
                let presRoot = try XMLMini.parse(try archive.readUTF8("ppt/presentation.xml"))
                guard let sldIdLst = presRoot.firstChild(localName: "sldIdLst") else {
                    throw DocumentError("PPTX missing sldIdLst.")
                }
                var existing = sldIdLst.children(localName: "sldId")
                guard slideNum >= 1 && slideNum <= existing.count else {
                    throw DocumentError("Slide \(slideNum) out of range (1...\(existing.count)).")
                }
                let removedNode = existing.remove(at: slideNum - 1)
                let removedRelID = removedNode.attribute("r:id") ?? removedNode.attribute("id")
                sldIdLst.children = existing.map { .element($0) }
                archive.setUTF8("ppt/presentation.xml", text: presRoot.serialize(xmlDeclaration: true))

                if let removedRelID, archive.contains("ppt/_rels/presentation.xml.rels"),
                   let relRoot = try? XMLMini.parse(try archive.readUTF8("ppt/_rels/presentation.xml.rels")) {
                    var targetSlidePath: String? = nil
                    relRoot.children.removeAll { child in
                        guard case .element(let el) = child, el.localName == "Relationship",
                              el.attribute("Id") == removedRelID else { return false }
                        if let t = el.attribute("Target") {
                            var clean = t.hasPrefix("/") ? String(t.dropFirst()) : t
                            if !clean.hasPrefix("ppt/") { clean = "ppt/\(clean)" }
                            targetSlidePath = clean
                        }
                        return true
                    }
                    archive.setUTF8("ppt/_rels/presentation.xml.rels", text: relRoot.serialize(xmlDeclaration: true))
                    if let targetSlidePath {
                        let base = (targetSlidePath as NSString).lastPathComponent
                        let orphanNotesPath = notesPath(forSlideEntry: targetSlidePath, in: archive)
                        archive.removeEntry(targetSlidePath)
                        archive.removeEntry("ppt/slides/_rels/\(base).rels")
                        var partsToDrop: Set<String> = ["/\(targetSlidePath)"]
                        if let orphanNotesPath {
                            let notesBase = (orphanNotesPath as NSString).lastPathComponent
                            archive.removeEntry(orphanNotesPath)
                            archive.removeEntry("ppt/notesSlides/_rels/\(notesBase).rels")
                            partsToDrop.insert("/\(orphanNotesPath)")
                        }
                        if archive.contains("[Content_Types].xml"),
                           let ctRoot = try? XMLMini.parse(try archive.readUTF8("[Content_Types].xml")) {
                            ctRoot.children.removeAll { child in
                                guard case .element(let el) = child, el.localName == "Override",
                                      let part = el.attribute("PartName") else { return false }
                                return partsToDrop.contains(part)
                            }
                            archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
                        }
                    }
                }
                summaries.append("Deleted Slide \(slideNum)")

            case "add_table":
                guard let rowsArr = op.params["rows"]?.arrayValue, !rowsArr.isEmpty else {
                    throw DocumentError("Operation 'add_table' requires non-empty 'rows' (array of string arrays).")
                }
                let paths = slideEntryPaths(in: archive)
                guard !paths.isEmpty else {
                    throw DocumentError("Presentation has no slides to add a table to.")
                }
                let slideNum = op.params["slide"]?.intValue ?? paths.count
                guard slideNum >= 1 && slideNum <= paths.count else {
                    throw DocumentError("Slide \(slideNum) not found.")
                }
                let slidePath = paths[slideNum - 1]
                let slideRoot = try XMLMini.parse(try archive.readUTF8(slidePath))
                guard let spTree = slideRoot.descendants(localName: "spTree").first else {
                    throw DocumentError("Slide \(slideNum) is missing p:spTree.")
                }
                let maxID = slideRoot.descendants(localName: "cNvPr")
                    .compactMap { $0.attribute("id").flatMap(Int.init) }
                    .max() ?? 10
                let rows = rowsArr.map { ($0.arrayValue ?? []).map { $0.stringValue ?? "" } }
                let colCount = max(1, rows.map(\.count).max() ?? 1)
                let tableWidth = 10_668_000
                let colWidth = tableWidth / colCount
                let rowHeight = 420_000
                let tableHeight = max(rowHeight, rowHeight * rows.count)

                let gridCols = (0..<colCount).map { _ in "<a:gridCol w=\"\(colWidth)\"/>" }.joined()
                let trXML = rows.map { row -> String in
                    let padded = row + Array(repeating: "", count: max(0, colCount - row.count))
                    let cells = padded.prefix(colCount).map { cell in
                        "<a:tc><a:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:t>\(XMLMini.escapeText(cell))</a:t></a:r></a:p></a:txBody><a:tcPr/></a:tc>"
                    }.joined()
                    return "<a:tr h=\"\(rowHeight)\">\(cells)</a:tr>"
                }.joined()
                let frameXML = """
                <p:graphicFrame xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
                  <p:nvGraphicFramePr><p:cNvPr id="\(maxID + 1)" name="Table \(maxID + 1)"/><p:cNvGraphicFramePr><a:graphicFrameLocks noGrp="1"/></p:cNvGraphicFramePr><p:nvPr/></p:nvGraphicFramePr>
                  <p:xfrm><a:off x="762000" y="1828800"/><a:ext cx="\(tableWidth)" cy="\(tableHeight)"/></p:xfrm>
                  <a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/table"><a:tbl><a:tblPr firstRow="1" bandRow="1"/><a:tblGrid>\(gridCols)</a:tblGrid>\(trXML)</a:tbl></a:graphicData></a:graphic>
                </p:graphicFrame>
                """
                let frameNode = try XMLMini.parse(frameXML)
                spTree.children.append(.element(frameNode))
                archive.setUTF8(slidePath, text: slideRoot.serialize(xmlDeclaration: true))
                summaries.append("Added table (\(rows.count)x\(colCount)) to Slide \(slideNum)")

            default:
                throw DocumentError("Unsupported presentation operation '\(op.op)'. Supported operations: replace_text, set_notes, add_slide, delete_slide, reorder_slides, add_table.")
            }
        }
        return summaries
    }

    private static func makeSlideXML(title: String, bullets: [String]) -> String {
        let titleShape = """
        <p:sp>
          <p:nvSpPr><p:cNvPr id="2" name="Title"/><p:cNvSpPr/><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr>
          <p:spPr><a:xfrm><a:off x="685800" y="457200"/><a:ext cx="10820400" cy="1143000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
          <p:txBody><a:bodyPr/><a:lstStyle/><a:p><a:r><a:rPr lang="en-US" sz="3200" b="1"/><a:t>\(XMLMini.escapeText(title))</a:t></a:r></a:p></p:txBody>
        </p:sp>
        """
        let bulletPs = bullets.map { "<a:p><a:r><a:rPr lang=\"en-US\" sz=\"2000\"/><a:t>\(XMLMini.escapeText($0))</a:t></a:r></a:p>" }.joined()
        let bodyShape = bullets.isEmpty ? "" : """
        <p:sp>
          <p:nvSpPr><p:cNvPr id="3" name="Content"/><p:cNvSpPr/><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr>
          <p:spPr><a:xfrm><a:off x="685800" y="1828800"/><a:ext cx="10820400" cy="4572000"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></p:spPr>
          <p:txBody><a:bodyPr/><a:lstStyle/>\(bulletPs)</p:txBody>
        </p:sp>
        """
        return """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main">
          <p:cSld><p:spTree><p:nvGrpSpPr><p:cNvPr id="1" name=""/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr><p:grpSpPr/>\(titleShape)\(bodyShape)</p:spTree></p:cSld>
        </p:sld>
        """
    }

    private static func minimalPPTXData(title: String) -> Data {
        var archive = OOXMLArchive()
        archive.setUTF8("[Content_Types].xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/ppt/presentation.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml"/>
          <Override PartName="/ppt/slides/slide1.xml" ContentType="application/vnd.openxmlformats-officedocument.presentationml.slide+xml"/>
        </Types>
        """)
        archive.setUTF8("_rels/.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="ppt/presentation.xml"/>
        </Relationships>
        """)
        archive.setUTF8("ppt/presentation.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <p:presentation xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <p:sldIdLst><p:sldId id="256" r:id="rId1"/></p:sldIdLst>
          <p:sldSz cx="12192000" cy="6858000" type="screen16x9"/>
          <p:notesSz cx="6858000" cy="9144000"/>
        </p:presentation>
        """)
        archive.setUTF8("ppt/_rels/presentation.xml.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide" Target="slides/slide1.xml"/>
        </Relationships>
        """)
        archive.setUTF8("ppt/slides/slide1.xml", text: makeSlideXML(title: title, bullets: []))
        return archive.serialize()
    }
}
