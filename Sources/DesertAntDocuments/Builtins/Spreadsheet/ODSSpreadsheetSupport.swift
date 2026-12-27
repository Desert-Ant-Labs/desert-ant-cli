import Foundation

/// OpenDocument Spreadsheet (`.ods`) reader support extracted from `SpreadsheetExtension`.
extension SpreadsheetExtension {
    func parseODS(data: Data) throws -> [DocumentTable] {
        let archive = try OOXMLArchive(data: data)
        let root = try XMLMini.parse(try archive.readUTF8("content.xml"))
        var out: [DocumentTable] = []
        func extractODSText(_ node: XMLNode) -> String {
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
                        out.append(extractODSText(el))
                    }
                }
            }
            return out
        }

        for table in root.descendants(localName: "table") {
            let name = table.attribute("name") ?? "Sheet\(out.count + 1)"
            var rows: [[String]] = []
            var rowNodes: [XMLNode] = []
            for tChild in table.elementChildren {
                if tChild.localName == "table-header-rows" || tChild.localName == "table-row-group" {
                    rowNodes.append(contentsOf: tChild.children(localName: "table-row"))
                } else if tChild.localName == "table-row" {
                    rowNodes.append(tChild)
                }
            }
            for row in rowNodes {
                let rowRepeat = min(500, max(1, Int(row.attribute("number-rows-repeated") ?? "1") ?? 1))
                var vals: [String] = []
                let cells = row.elementChildren.filter { $0.localName == "table-cell" || $0.localName == "covered-table-cell" }
                for (cIdx, cell) in cells.enumerated() {
                    let isLast = cIdx == cells.count - 1
                    let rawRepeat = max(1, Int(cell.attribute("number-columns-repeated") ?? "1") ?? 1)
                    // Only read <text:p> children so <office:annotation> comments are excluded,
                    // while preserving ODF <text:s/>, <text:tab/>, and <text:line-break/> spans.
                    var text = cell.children(localName: "p")
                        .map { extractODSText($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
                    if text.isEmpty {
                        text = cell.attribute("value")
                            ?? cell.attribute("date-value")
                            ?? cell.attribute("string-value")
                            ?? cell.attribute("boolean-value")
                            ?? ""
                    }
                    if isLast && text.isEmpty { continue }
                    let repeatCount = min(rawRepeat, 256)
                    for _ in 0..<repeatCount { vals.append(text) }
                }
                while let last = vals.last, last.isEmpty { vals.removeLast() }
                if !vals.isEmpty {
                    for _ in 0..<rowRepeat { rows.append(vals) }
                }
            }
            let headers = rows.first ?? []
            let body = rows.count > 1 ? Array(rows.dropFirst()) : []
            out.append(DocumentTable(name: name, headers: headers, rows: body))
        }
        return out
    }

    func readODS(url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        let tables = try parseODS(data: try Data(contentsOf: url))
        let filtered = request.section.map { sec in
            tables.filter { $0.name.caseInsensitiveCompare(sec) == .orderedSame }
        } ?? tables
        let startIdx = max(0, (request.offset ?? 1) - 1)
        let rowLimit = request.limit ?? 100
        var lines: [String] = []
        var truncated = false
        for t in filtered {
            lines.append("## Sheet: \(t.name)")
            if !t.headers.isEmpty {
                lines.append("| " + t.headers.joined(separator: " | ") + " |")
                lines.append("| " + t.headers.map { _ in "---" }.joined(separator: " | ") + " |")
            }
            let endIdx = min(t.rows.count, startIdx + rowLimit)
            if endIdx < t.rows.count { truncated = true }
            if startIdx < endIdx {
                for row in t.rows[startIdx..<endIdx] {
                    lines.append("| " + row.joined(separator: " | ") + " |")
                    if lines.joined(separator: "\n").utf8.count >= request.maxBytes {
                        truncated = true
                        break
                    }
                }
            }
            if truncated { break }
        }
        let totalRows = filtered.reduce(0) { $0 + $1.rows.count }
        return DocumentReadResult(
            format: "ods",
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? "rows \(startIdx + 1)-\(startIdx + rowLimit)",
            totalUnits: totalRows,
            truncated: truncated,
            tables: filtered
        )
    }
}
