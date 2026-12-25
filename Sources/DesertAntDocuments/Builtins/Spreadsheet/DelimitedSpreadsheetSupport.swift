import Foundation

/// CSV / TSV support extracted from `SpreadsheetExtension`.
extension SpreadsheetExtension {
    func parseDelimited(_ rawText: String, delimiter: Character) -> [[String]] {
        let text = rawText.hasPrefix("\u{FEFF}") ? String(rawText.dropFirst()) : rawText
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        field.append("\""); i += 2; continue
                    }
                    inQuotes = false
                } else {
                    field.append(ch)
                }
            } else {
                if ch == "\"" && field.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    row.append(field); field = ""
                } else if ch == "\r\n" || ch == "\n" {
                    row.append(field); field = ""
                    rows.append(row); row = []
                } else if ch == "\r" {
                    if i + 1 < chars.count && chars[i + 1] == "\n" { i += 1 }
                    row.append(field); field = ""
                    rows.append(row); row = []
                } else {
                    field.append(ch)
                }
            }
            i += 1
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    func formatDelimited(_ rows: [[String]], delimiter: Character) -> String {
        let delim = String(delimiter)
        return rows.map { row in
            row.map { val in
                if val.contains(delimiter) || val.contains("\"") || val.contains("\n") || val.contains("\r") {
                    return "\"" + val.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return val
            }.joined(separator: delim)
        }.joined(separator: "\n") + (rows.isEmpty ? "" : "\n")
    }

    func readDelimited(url: URL, delimiter: Character, format: String, request: DocumentReadRequest) throws -> DocumentReadResult {
        let rows = parseDelimited(try String(contentsOf: url, encoding: .utf8), delimiter: delimiter)
        let start = max(1, request.offset ?? 1)
        let limit = request.limit ?? 80
        let end = min(rows.count, start + limit - 1)
        let cols = rows.map(\.count).max() ?? 0
        let headers = (1...max(1, cols)).map { CellCoordinate.columnLetters($0) }
        var lines = ["| Row | " + headers.joined(separator: " | ") + " |", "| --- | " + headers.map { _ in "---" }.joined(separator: " | ") + " |"]
        var sliceRows: [[String]] = []
        if start <= end {
            for r in start...end {
                var vals = rows[r - 1]
                while vals.count < headers.count { vals.append("") }
                sliceRows.append(vals)
                lines.append("| \(r) | " + vals.map {
                    $0.replacingOccurrences(of: "|", with: "\\|")
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                }.joined(separator: " | ") + " |")
            }
        }
        return DocumentReadResult(
            format: format,
            text: lines.joined(separator: "\n"),
            returnedRange: "rows \(start)-\(end)",
            totalUnits: rows.count,
            truncated: end < rows.count,
            tables: [DocumentTable(name: url.lastPathComponent, headers: headers, rows: sliceRows)]
        )
    }

    func editDelimited(beforeData: Data, url: URL, delimiter: Character, operations: [DocumentOperation]) throws -> DocumentEditPlan {
        var rows = beforeData.isEmpty ? [] : parseDelimited(String(decoding: beforeData, as: UTF8.self), delimiter: delimiter)
        for op in operations {
            if op.op.lowercased() == "set_cells" || op.op.lowercased() == "set_cell" {
                var updates: [(CellCoordinate, String)] = []
                if let map = op.params["cells"]?.objectValue {
                    for (k, v) in map {
                        guard let c = CellCoordinate.parse(k) else { throw DocumentError("Invalid cell '\(k)'.") }
                        updates.append((c, v.stringValue ?? ""))
                    }
                } else if let ref = op.params["cell"]?.stringValue, let c = CellCoordinate.parse(ref) {
                    updates.append((c, op.params["value"]?.stringValue ?? ""))
                }
                for (c, val) in updates {
                    while rows.count < c.row { rows.append([]) }
                    while rows[c.row - 1].count < c.col { rows[c.row - 1].append("") }
                    rows[c.row - 1][c.col - 1] = val
                }
            } else {
                throw DocumentError("Unsupported delimited operation '\(op.op)'.")
            }
        }
        let afterData = Data(formatDelimited(rows, delimiter: delimiter).utf8)
        let d = diffDelimited(before: beforeData, after: afterData, delimiter: delimiter, relativePath: url.lastPathComponent)
        return DocumentEditPlan(proposedBytes: afterData, summary: d.summary, diff: d)
    }

    func diffDelimited(before: Data, after: Data, delimiter: Character, relativePath: String) -> DocumentSemanticDiff {
        let a = before.isEmpty ? [] : parseDelimited(String(decoding: before, as: UTF8.self), delimiter: delimiter)
        let b = after.isEmpty ? [] : parseDelimited(String(decoding: after, as: UTF8.self), delimiter: delimiter)
        let maxR = max(a.count, b.count)
        var changes: [CellChange] = []
        var lines: [String] = []
        for r in 0..<maxR {
            let ra = r < a.count ? a[r] : []
            let rb = r < b.count ? b[r] : []
            for c in 0..<max(ra.count, rb.count) {
                let va = c < ra.count ? ra[c] : ""
                let vb = c < rb.count ? rb[c] : ""
                if va != vb {
                    let coord = CellCoordinate(col: c + 1, row: r + 1).a1
                    changes.append(CellChange(sheet: "Sheet1", cell: coord, before: va, after: vb))
                    lines.append("  \(coord): \(va.isEmpty ? "(empty)" : va) -> \(vb.isEmpty ? "(empty)" : vb)")
                }
            }
        }
        return DocumentSemanticDiff(
            relativePath: relativePath,
            format: delimiter == "\t" ? "tsv" : "csv",
            summary: changes.isEmpty ? "No cell changes" : "\(changes.count) cell(s) changed",
            cellChanges: changes,
            unifiedText: lines.prefix(120).joined(separator: "\n")
        )
    }
}
