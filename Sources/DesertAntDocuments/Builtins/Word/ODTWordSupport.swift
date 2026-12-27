import Foundation

/// OpenDocument Text (`.odt`) extraction and minimal `.docx` scaffold extracted from `WordExtension`.
extension WordExtension {
    func extractODTBlocks(data: Data) throws -> [ExtractedBlock] {
        let archive = try OOXMLArchive(data: data)
        let root = try XMLMini.parse(try archive.readUTF8("content.xml"))
        let textRoot = root.descendants(localName: "text").first ?? root
        var blocks: [ExtractedBlock] = []
        var pCount = 0
        var tCount = 0
        var section: String? = nil

        func extractODTText(_ node: XMLNode) -> String {
            var out = ""
            for child in node.children {
                switch child {
                case .text(let s):
                    out.append(s)
                case .element(let el):
                    switch el.localName {
                    case "annotation":
                        continue
                    case "s":
                        let c = max(1, Int(el.attribute("c") ?? "1") ?? 1)
                        out.append(String(repeating: " ", count: min(c, 32)))
                    case "tab":
                        out.append("\t")
                    case "line-break":
                        out.append("\n")
                    default:
                        out.append(extractODTText(el))
                    }
                }
            }
            return out
        }

        func walk(_ node: XMLNode) {
            for child in node.elementChildren {
                switch child.localName {
                case "h":
                    let text = extractODTText(child).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    pCount += 1
                    let lvl = max(1, min(6, Int(child.attribute("outline-level") ?? "1") ?? 1))
                    section = text
                    blocks.append(ExtractedBlock(id: "P\(pCount)", kind: "heading", headingLevel: lvl, section: section, text: text, table: nil))
                case "p":
                    let text = extractODTText(child).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    pCount += 1
                    blocks.append(ExtractedBlock(id: "P\(pCount)", kind: "paragraph", headingLevel: nil, section: section, text: text, table: nil))
                case "table":
                    tCount += 1
                    var rows: [[String]] = []
                    var tableRowNodes: [XMLNode] = []
                    for tblChild in child.elementChildren {
                        if tblChild.localName == "table-header-rows" || tblChild.localName == "table-row-group" {
                            tableRowNodes.append(contentsOf: tblChild.children(localName: "table-row"))
                        } else if tblChild.localName == "table-row" {
                            tableRowNodes.append(tblChild)
                        }
                    }
                    for tr in tableRowNodes {
                        var cells: [String] = []
                        let cellNodes = tr.elementChildren.filter { $0.localName == "table-cell" || $0.localName == "covered-table-cell" }
                        for (cIdx, tc) in cellNodes.enumerated() {
                            let isLast = cIdx == cellNodes.count - 1
                            let repeatCount = min(64, max(1, Int(tc.attribute("number-columns-repeated") ?? "1") ?? 1))
                            let cellText = tc.children(localName: "p")
                                .map { extractODTText($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                                .filter { !$0.isEmpty }
                                .joined(separator: " ")
                            if isLast && cellText.isEmpty && repeatCount > 1 { continue }
                            for _ in 0..<repeatCount { cells.append(cellText) }
                        }
                        while let last = cells.last, last.isEmpty { cells.removeLast() }
                        if !cells.isEmpty { rows.append(cells) }
                    }
                    let headers = rows.first ?? []
                    let bodyRows = rows.count > 1 ? Array(rows.dropFirst()) : []
                    let flat = rows.map { $0.joined(separator: " | ") }.joined(separator: "\n")
                    blocks.append(ExtractedBlock(
                        id: "T\(tCount)",
                        kind: "table",
                        headingLevel: nil,
                        section: section,
                        text: flat,
                        table: DocumentTable(name: "Table \(tCount)", headers: headers, rows: bodyRows)
                    ))
                case "list", "list-item", "section":
                    walk(child)
                default:
                    break
                }
            }
        }
        walk(textRoot)
        return blocks
    }

    static func minimalDOCXData(title: String?) -> Data {
        var archive = OOXMLArchive()
        archive.setUTF8("[Content_Types].xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>
          <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>
        </Types>
        """)
        archive.setUTF8("_rels/.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>
        </Relationships>
        """)
        archive.setUTF8("word/_rels/document.xml.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """)
        archive.setUTF8("word/styles.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:pPr><w:outlineLvl w:val="0"/></w:pPr><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style>
          <w:style w:type="paragraph" w:styleId="Heading2"><w:name w:val="heading 2"/><w:pPr><w:outlineLvl w:val="1"/></w:pPr><w:rPr><w:b/><w:sz w:val="26"/></w:rPr></w:style>
          <w:style w:type="paragraph" w:styleId="Heading3"><w:name w:val="heading 3"/><w:pPr><w:outlineLvl w:val="2"/></w:pPr><w:rPr><w:b/><w:sz w:val="22"/></w:rPr></w:style>
        </w:styles>
        """)
        let titleXML: String
        if let title, !title.isEmpty {
            titleXML = "<w:p><w:pPr><w:pStyle w:val=\"Heading1\"/></w:pPr><w:r><w:t xml:space=\"preserve\">\(XMLMini.escapeText(title))</w:t></w:r></w:p>"
        } else {
            titleXML = ""
        }
        archive.setUTF8("word/document.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">
          <w:body>\(titleXML)<w:sectPr/></w:body>
        </w:document>
        """)
        return archive.serialize()
    }
}
