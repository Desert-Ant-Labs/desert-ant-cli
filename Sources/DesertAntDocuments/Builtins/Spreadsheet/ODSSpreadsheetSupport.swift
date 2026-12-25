import Foundation

/// OpenDocument Spreadsheet (`.ods`) reader support extracted from `SpreadsheetExtension`.
extension SpreadsheetExtension {
    func parseODS(data: Data) throws -> [DocumentTable] {
        let archive = try OOXMLArchive(data: data)
        let root = try XMLMini.parse(try archive.readUTF8("content.xml"))
        var out: [DocumentTable] = []
        for table in root.descendants(localName: "table") {
            let name = table.attribute("name") ?? "Sheet\(out.count + 1)"
            var rows: [[String]] = []
            for row in table.children(localName: "table-row") {
                let rowRepeat = min(500, max(1, Int(row.attribute("number-rows-repeated") ?? "1") ?? 1))
                var vals: [String] = []
                let cells = row.elementChildren.filter { $0.localName == "table-cell" || $0.localName == "covered-table-cell" }
                for (cIdx, cell) in cells.enumerated() {
                    let isLast = cIdx == cells.count - 1
                    let rawRepeat = max(1, Int(cell.attribute("number-columns-repeated") ?? "1") ?? 1)
                    // Only read <text:p> children so <office:annotation> comments are excluded.
                    let text = cell.children(localName: "p")
                        .map { $0.allText().trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " ")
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
        var lines: [String] = []
        for t in tables {
            if let sec = request.section, t.name.caseInsensitiveCompare(sec) != .orderedSame { continue }
            lines.append("## Sheet: \(t.name)")
            if !t.headers.isEmpty {
                lines.append("| " + t.headers.joined(separator: " | ") + " |")
                lines.append("| " + t.headers.map { _ in "---" }.joined(separator: " | ") + " |")
            }
            for row in t.rows.prefix(request.limit ?? 80) {
                lines.append("| " + row.joined(separator: " | ") + " |")
            }
        }
        return DocumentReadResult(
            format: "ods",
            text: lines.joined(separator: "\n"),
            returnedRange: request.section ?? "all",
            totalUnits: tables.reduce(0) { $0 + $1.rows.count },
            truncated: false,
            tables: tables
        )
    }
}
