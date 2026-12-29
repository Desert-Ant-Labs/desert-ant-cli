import Foundation

/// Built-in zero-dependency Spreadsheet extension (`.xlsx`, `.xlsm`, `.ods`, `.csv`, `.tsv`).
///
/// Preserves untouched ZIP entries (charts, styles, conditional formatting, images, themes, macros)
/// byte-for-byte during surgical edits, recalculates formulas natively via `FormulaEvaluator`,
/// and produces structured `CellChange` diffs for both CLI `/diff` and native app tables.
public struct SpreadsheetExtension: DocumentExtension, Sendable {
    public let descriptor = DocumentExtensionDescriptor(
        id: "builtin.spreadsheet",
        name: "Spreadsheets",
        version: "1.4.0",
        summary: "Native OOXML (.xlsx/.xlsm), OpenDocument (.ods), and CSV/TSV reader, surgical editor, formula evaluator, and cell diff engine.",
        extensions: ["xlsx", "xlsm", "ods", "csv", "tsv"],
        capabilities: [.read, .outline, .search, .edit, .create, .validate, .diff],
        priority: 100,
        source: .builtIn
    )

    public init() {}

    public func isAvailable() -> DocumentExtensionAvailability {
        DocumentExtensionAvailability(
            available: true,
            backend: "native-ooxml",
            note: "Native Swift OOXML + FormulaEvaluator."
        )
    }

    // MARK: - Internal Workbook Model

    struct SheetCell {
        var coord: CellCoordinate
        var rawValue: String?
        var formula: String?
        var type: String? // "s", "b", "e", "str", "inlineStr", nil (number)
        var styleIndex: String?

        var displayValue: String {
            if type == "b" { return rawValue == "1" ? "TRUE" : "FALSE" }
            return rawValue ?? ""
        }

        var formulaValue: FormulaValue {
            if let t = type {
                switch t {
                case "b": return .bool(rawValue == "1")
                case "e": return .error(rawValue ?? "#ERROR!")
                case "s", "str", "inlineStr": return .string(rawValue ?? "")
                default: break
                }
            }
            guard let raw = rawValue, !raw.isEmpty else { return .empty }
            if let num = Double(raw) { return .number(num) }
            return .string(raw)
        }
    }

    struct SheetData {
        var name: String
        var entryPath: String
        var relID: String
        var sheetID: String
        var cells: [CellCoordinate: SheetCell]

        var maxRow: Int { cells.keys.map(\.row).max() ?? 0 }
        var maxCol: Int { cells.keys.map(\.col).max() ?? 0 }

        var dimension: String {
            guard maxRow > 0 && maxCol > 0 else { return "empty" }
            return "A1:\(CellCoordinate.columnLetters(maxCol))\(maxRow)"
        }
    }

    struct WorkbookData {
        var archive: OOXMLArchive
        var sharedStrings: [String]
        var sheets: [SheetData]
    }

    // MARK: - Outline

    public func outline(at url: URL) throws -> DocumentOutline {
        let ext = url.pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" {
            let rows = parseDelimited(try String(contentsOf: url, encoding: .utf8), delimiter: ext == "tsv" ? "\t" : ",")
            let headers = rows.first ?? []
            let cols = rows.map(\.count).max() ?? 0
            let sec = DocumentSection(
                id: "Sheet1",
                title: url.deletingPathExtension().lastPathComponent,
                kind: "sheet",
                level: 1,
                location: "A1:\(CellCoordinate.columnLetters(max(1, cols)))\(max(1, rows.count))",
                itemCount: rows.count,
                detail: headers.isEmpty ? nil : "Headers: \(headers.prefix(8).joined(separator: ", "))"
            )
            return DocumentOutline(
                format: ext,
                fileName: url.lastPathComponent,
                summary: "\(rows.count) rows x \(cols) cols",
                metadata: ["rows": String(rows.count), "cols": String(cols)],
                sections: [sec]
            )
        }
        if ext == "ods" {
            let tables = try parseODS(data: try Data(contentsOf: url))
            let sections = tables.map { t in
                DocumentSection(
                    id: t.name,
                    title: t.name,
                    kind: "sheet",
                    level: 1,
                    location: "\(t.name)!A1:\(CellCoordinate.columnLetters(max(1, t.headers.count)))\(max(1, t.rows.count + 1))",
                    itemCount: t.rows.count + (t.headers.isEmpty ? 0 : 1),
                    detail: t.headers.isEmpty ? nil : "Headers: \(t.headers.prefix(8).joined(separator: ", "))"
                )
            }
            return DocumentOutline(
                format: "ods",
                fileName: url.lastPathComponent,
                summary: "\(tables.count) sheet(s)",
                metadata: ["sheets": String(tables.count)],
                sections: sections
            )
        }

        let wb = try loadXLSX(data: try Data(contentsOf: url))
        var sections: [DocumentSection] = []
        var totalFormulas = 0
        for sheet in wb.sheets {
            let formulaCount = sheet.cells.values.filter { $0.formula != nil }.count
            totalFormulas += formulaCount
            let headerRow: [String] = sheet.maxCol > 0
                ? (1...min(sheet.maxCol, 10)).compactMap { col -> String? in
                    let val = sheet.cells[CellCoordinate(col: col, row: 1)]?.displayValue ?? ""
                    return val.isEmpty ? nil : val
                }
                : []
            var details: [String] = ["\(sheet.cells.count) cells"]
            if formulaCount > 0 { details.append("\(formulaCount) formulas") }
            if !headerRow.isEmpty { details.append("Row 1: \(headerRow.prefix(6).joined(separator: ", "))") }
            sections.append(DocumentSection(
                id: sheet.name,
                title: sheet.name,
                kind: "sheet",
                level: 1,
                location: "\(sheet.name)!\(sheet.dimension)",
                itemCount: sheet.maxRow,
                detail: details.joined(separator: " | ")
            ))
        }
        return DocumentOutline(
            format: ext,
            fileName: url.lastPathComponent,
            summary: "\(wb.sheets.count) sheet(s), \(totalFormulas) formula(s)",
            metadata: ["sheets": String(wb.sheets.count), "formulas": String(totalFormulas)],
            sections: sections
        )
    }

    // MARK: - Read

    public func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        let ext = url.pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" {
            return try readDelimited(url: url, delimiter: ext == "tsv" ? "\t" : ",", format: ext, request: request)
        }
        if ext == "ods" {
            return try readODS(url: url, request: request)
        }

        let wb = try loadXLSX(data: try Data(contentsOf: url))
        let (targetSheetName, rangeBounds) = parseSectionAndRange(request.section, sheetNames: wb.sheets.map(\.name))
        let selectedSheets: [SheetData]
        if let name = targetSheetName, !name.isEmpty {
            if let exact = wb.sheets.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                selectedSheets = [exact]
            } else {
                throw DocumentError("Sheet '\(name)' not found. Available sheets: \(wb.sheets.map(\.name).joined(separator: ", ")).")
            }
        } else {
            selectedSheets = wb.sheets
        }

        let startRowReq = max(1, request.offset ?? rangeBounds?.0.row ?? 1)
        let rowLimit = request.limit ?? 80
        var outLines: [String] = []
        var tables: [DocumentTable] = []
        var sections: [DocumentSection] = []
        var truncated = false
        var totalUnits = 0

        for sheet in selectedSheets {
            totalUnits += sheet.maxRow
            let rStart = rangeBounds?.0.row ?? startRowReq
            let rEndCap = rangeBounds?.1.row ?? min(sheet.maxRow, rStart + rowLimit - 1)
            let cStart = rangeBounds?.0.col ?? 1
            let cEnd = min(rangeBounds?.1.col ?? sheet.maxCol, cStart + 40)

            sections.append(DocumentSection(
                id: sheet.name,
                title: sheet.name,
                kind: "sheet",
                level: 1,
                location: "\(sheet.name)!\(sheet.dimension)",
                itemCount: sheet.maxRow
            ))

            outLines.append("## Sheet: \(sheet.name) (\(sheet.dimension))")
            guard sheet.maxRow > 0 && sheet.maxCol > 0 && rStart <= rEndCap else {
                outLines.append("(empty)")
                continue
            }

            let colHeaders = (cStart...max(cStart, cEnd)).map { CellCoordinate.columnLetters($0) }
            outLines.append("| Row | " + colHeaders.joined(separator: " | ") + " |")
            outLines.append("| --- | " + colHeaders.map { _ in "---" }.joined(separator: " | ") + " |")

            var tableRows: [[String]] = []
            for r in rStart...rEndCap {
                var rowVals: [String] = []
                var hasAny = false
                for c in cStart...max(cStart, cEnd) {
                    let coord = CellCoordinate(col: c, row: r)
                    if let cell = sheet.cells[coord] {
                        hasAny = true
                        let valText = cell.displayValue
                        if request.includeFormulas, let f = cell.formula, !f.isEmpty {
                            let fText = f.hasPrefix("=") ? f : "=\(f)"
                            rowVals.append(valText.isEmpty ? "[\(fText)]" : "\(valText) [\(fText)]")
                        } else {
                            rowVals.append(valText)
                        }
                    } else {
                        rowVals.append("")
                    }
                }
                if !hasAny && rangeBounds == nil { continue }
                tableRows.append(rowVals)
                let escaped = rowVals.map {
                    $0.replacingOccurrences(of: "|", with: "\\|")
                        .replacingOccurrences(of: "\r\n", with: " ")
                        .replacingOccurrences(of: "\r", with: " ")
                        .replacingOccurrences(of: "\n", with: " ")
                }
                outLines.append("| \(r) | " + escaped.joined(separator: " | ") + " |")
                if outLines.joined(separator: "\n").utf8.count >= request.maxBytes {
                    truncated = true
                    break
                }
            }
            if rEndCap < sheet.maxRow { truncated = true }
            tables.append(DocumentTable(name: sheet.name, headers: colHeaders, rows: tableRows))
            if truncated { break }
        }

        let text = outLines.joined(separator: "\n")
        return DocumentReadResult(
            format: ext,
            text: text,
            returnedRange: request.section ?? "rows \(startRowReq)-\(startRowReq + rowLimit - 1)",
            totalUnits: totalUnits,
            truncated: truncated,
            sections: sections,
            tables: tables,
            metadata: ["sheets": String(wb.sheets.count)]
        )
    }

    // MARK: - Search

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        let ext = url.pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" || ext == "ods" {
            let r = try read(at: url, request: DocumentReadRequest(maxBytes: 512 * 1024))
            return DocumentSearchHelper.searchText(r.text, query: query, defaultSection: nil)
        }
        let wb = try loadXLSX(data: try Data(contentsOf: url))
        var hits: [DocumentSearchHit] = []
        for sheet in wb.sheets {
            for coord in sheet.cells.keys.sorted() {
                guard let cell = sheet.cells[coord] else { continue }
                let combined: String
                if let f = cell.formula, !f.isEmpty {
                    combined = "\(cell.displayValue) [=\(f)]"
                } else {
                    combined = cell.displayValue
                }
                if let matched = DocumentSearchHelper.matches(combined, query: query) {
                    hits.append(DocumentSearchHit(
                        location: "\(sheet.name)!\(coord.a1)",
                        section: sheet.name,
                        snippet: combined,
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
        let ext = url.pathExtension.lowercased()
        let beforeData = try Data(contentsOf: url)
        if ext == "csv" || ext == "tsv" {
            return try editDelimited(beforeData: beforeData, url: url, delimiter: ext == "tsv" ? "\t" : ",", operations: operations)
        }
        guard ext == "xlsx" || ext == "xlsm" else {
            throw DocumentError("Surgical editing is supported for .xlsx, .xlsm, .csv, and .tsv (got .\(ext)).")
        }
        var wb = try loadXLSX(data: beforeData)
        let summaries = try applyXLSXOperations(&wb, operations: operations)
        let afterData = wb.archive.serialize()
        let semanticDiff = diff(before: beforeData, after: afterData, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: ext, summary: summaries.joined(separator: "; "), unifiedText: summaries.joined(separator: "\n"))
        return DocumentEditPlan(
            proposedBytes: afterData,
            summary: summaries.isEmpty ? "Updated workbook" : summaries.joined(separator: "; "),
            diff: semanticDiff
        )
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        let ext = url.pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" {
            let empty = Data()
            return try editDelimited(beforeData: empty, url: url, delimiter: ext == "tsv" ? "\t" : ",", operations: spec.operations)
        }
        guard ext == "xlsx" || ext == "xlsm" else {
            throw DocumentError("Creating new spreadsheets is supported for .xlsx, .xlsm, .csv, and .tsv (got .\(ext)).")
        }
        let initialSheet = spec.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? spec.title! : "Sheet1"
        var wb = try loadXLSX(data: Self.minimalXLSXData(sheetName: initialSheet))
        let summaries = try applyXLSXOperations(&wb, operations: spec.operations)
        let bytes = wb.archive.serialize()
        let semanticDiff = diff(before: Data(), after: bytes, relativePath: url.lastPathComponent)
            ?? DocumentSemanticDiff(relativePath: url.lastPathComponent, format: "xlsx", summary: "Created \(url.lastPathComponent)", unifiedText: "Created \(url.lastPathComponent)")
        return DocumentEditPlan(
            proposedBytes: bytes,
            summary: summaries.isEmpty ? "Created workbook '\(url.lastPathComponent)'" : "Created workbook: \(summaries.joined(separator: "; "))",
            diff: semanticDiff
        )
    }

    // MARK: - Validate

    public func validate(at url: URL) -> [DocumentValidationIssue] {
        validate(at: url, evaluateFormulas: true)
    }

    public func validate(at url: URL, evaluateFormulas: Bool) -> [DocumentValidationIssue] {
        let ext = url.pathExtension.lowercased()
        if ext == "ods" {
            do {
                let archive = try OOXMLArchive(url: url)
                guard archive.contains("content.xml") else {
                    return [DocumentValidationIssue(code: "missing_content_xml", message: "ODS is missing content.xml.")]
                }
                _ = try XMLMini.parse(try archive.readUTF8("content.xml"))
                return []
            } catch {
                return [DocumentValidationIssue(code: "corrupt_ods", message: error.localizedDescription)]
            }
        }
        guard ext == "xlsx" || ext == "xlsm" else { return [] }
        guard let data = try? Data(contentsOf: url) else {
            return [DocumentValidationIssue(code: "read_error", message: "Could not read workbook bytes.")]
        }
        let wb: WorkbookData
        do {
            wb = try loadXLSX(data: data)
        } catch {
            return [DocumentValidationIssue(code: "corrupt_xlsx", message: error.localizedDescription)]
        }

        // When an authoritative external evaluator (such as LibreOffice) already recalculated and
        // audited cell values, stop after structural ZIP/XML validation so stale cached XML values
        // or shifted static error rows cannot contradict the authoritative pass.
        guard evaluateFormulas else { return [] }

        var issues: [DocumentValidationIssue] = []
        let formulaErrors: Set<String> = ["#REF!", "#DIV/0!", "#VALUE!", "#NAME?", "#N/A", "#NUM!", "#NULL!"]

        for sheet in wb.sheets {
            for coord in sheet.cells.keys.sorted() {
                guard let cell = sheet.cells[coord] else { continue }
                let val = cell.displayValue
                let upperVal = val.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let hasFormula = cell.formula.map { !$0.isEmpty } ?? false
                // Static non-formula "#N/A" cells are frequently intentional dataset values
                // (e.g. "keep only #N/A rows"); only flag "#N/A" when produced by a formula.
                if formulaErrors.contains(upperVal) && (hasFormula || upperVal != "#N/A") {
                    issues.append(DocumentValidationIssue(
                        severity: .error,
                        code: "formula_error",
                        location: "\(sheet.name)!\(coord.a1)",
                        message: "Cell \(sheet.name)!\(coord.a1) evaluates to \(val)"
                    ))
                    continue
                }
                if let formula = cell.formula, !formula.isEmpty, !Self.usesUnsupportedFormulaSyntax(formula) {
                    let evaluated = evaluateFormula(formula, inSheet: sheet.name, workbook: wb)
                    if case .error(let errCode) = evaluated, errCode != "#NAME?" {
                        // Skip #NAME? for exotic Excel functions not yet in native evaluator; catch real #DIV/0!, #REF!, #VALUE!.
                        issues.append(DocumentValidationIssue(
                            severity: .error,
                            code: "formula_eval_error",
                            location: "\(sheet.name)!\(coord.a1)",
                            message: "Formula =\(formula) in \(sheet.name)!\(coord.a1) evaluates to \(errCode)"
                        ))
                    }
                }
            }
        }
        return issues
    }

    /// True when a formula uses Excel syntax (structured table references, dynamic-array /
    /// future-function prefixes, implicit intersection, or external workbook links) that the
    /// lightweight native evaluator does not implement, avoiding false `#VALUE!` reports.
    private static func usesUnsupportedFormulaSyntax(_ formula: String) -> Bool {
        if formula.contains("[[") || formula.contains("[#") || formula.contains("_xlfn.") || formula.contains("_xlws.") {
            return true
        }
        // Strip string literals before checking for `@` or `[...]` external/table references.
        var inQuote = false
        for ch in formula {
            if ch == "\"" {
                inQuote.toggle()
                continue
            }
            if !inQuote, ch == "[" || ch == "]" || ch == "@" {
                return true
            }
        }
        return false
    }

    // MARK: - Semantic Diff

    public func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        let ext = (relativePath as NSString).pathExtension.lowercased()
        if ext == "csv" || ext == "tsv" {
            return diffDelimited(before: before, after: after, delimiter: ext == "tsv" ? "\t" : ",", relativePath: relativePath)
        }
        guard ext == "xlsx" || ext == "xlsm" else { return nil }
        let leftWB: WorkbookData?
        if before.isEmpty {
            leftWB = nil
        } else {
            guard let parsedLeft = try? loadXLSX(data: before) else { return nil }
            leftWB = parsedLeft
        }
        guard let rightWB = try? loadXLSX(data: after) else { return nil }

        var leftMap: [String: [CellCoordinate: SheetCell]] = [:]
        if let leftWB {
            for s in leftWB.sheets { leftMap[s.name] = s.cells }
        }
        var rightMap: [String: [CellCoordinate: SheetCell]] = [:]
        for s in rightWB.sheets { rightMap[s.name] = s.cells }

        let allSheetNames = Array(Set(leftMap.keys).union(rightMap.keys)).sorted()
        var changes: [CellChange] = []
        var lines: [String] = []

        for sheetName in allSheetNames {
            let lc = leftMap[sheetName] ?? [:]
            let rc = rightMap[sheetName] ?? [:]
            let coords = Array(Set(lc.keys).union(rc.keys)).sorted()
            for coord in coords {
                let a = lc[coord]
                let b = rc[coord]
                let av = a?.displayValue
                let bv = b?.displayValue
                let af = a?.formula
                let bf = b?.formula
                if av == bv && af == bf { continue }
                changes.append(CellChange(
                    sheet: sheetName,
                    cell: coord.a1,
                    before: av,
                    after: bv,
                    formulaBefore: af,
                    formulaAfter: bf
                ))
                let leftDesc = formatDiffVal(av, af)
                let rightDesc = formatDiffVal(bv, bf)
                lines.append("  \(sheetName)!\(coord.a1): \(leftDesc) -> \(rightDesc)")
            }
        }

        let summary = changes.isEmpty ? "No cell changes" : "\(changes.count) cell(s) changed"
        return DocumentSemanticDiff(
            relativePath: relativePath,
            format: ext,
            summary: summary,
            cellChanges: changes,
            unifiedText: lines.prefix(120).joined(separator: "\n")
        )
    }

    private func formatDiffVal(_ val: String?, _ formula: String?) -> String {
        let v = (val ?? "").isEmpty ? "(empty)" : val!
        if let f = formula, !f.isEmpty {
            return "\(v) [=\(f)]"
        }
        return v
    }

    // MARK: - XLSX Helpers

    private func scalarSheetName(_ key: String, in params: [String: DocumentJSONValue]) -> String? {
        guard let raw = params[key] else { return nil }
        switch raw {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d):
            guard d.isFinite else { return nil }
            if d.rounded() == d, abs(d) < 1e15 { return String(Int64(d)) }
            return String(d)
        default: return nil
        }
    }

    private func resolveSheetIndex(named sheetName: String, in wb: WorkbookData, suggestAdd: Bool = true) throws -> Int {
        if let idx = wb.sheets.firstIndex(where: { $0.name.caseInsensitiveCompare(sheetName) == .orderedSame }) {
            return idx
        }
        let avail = wb.sheets.map(\.name).prefix(12).joined(separator: ", ") + (wb.sheets.count > 12 ? ", ..." : "")
        let addHint = suggestAdd ? " To create a new sheet first, include {\"op\":\"add_sheet\",\"name\":\"\(sheetName)\"}." : ""
        throw DocumentError("Sheet '\(sheetName)' not found. Available sheets: \(avail).\(addHint)")
    }

    private func makeSheetCell(coord: CellCoordinate, value: DocumentJSONValue, existingStyle: String?) -> SheetCell? {
        switch value {
        case .null:
            return nil
        case .int(let i):
            return SheetCell(coord: coord, rawValue: String(i), formula: nil, type: nil, styleIndex: existingStyle)
        case .double(let d):
            guard d.isFinite else {
                return SheetCell(coord: coord, rawValue: "#NUM!", formula: nil, type: "e", styleIndex: existingStyle)
            }
            let s = (d.rounded() == d && abs(d) < 1e15) ? String(Int64(d)) : String(d)
            return SheetCell(coord: coord, rawValue: s, formula: nil, type: nil, styleIndex: existingStyle)
        case .bool(let b):
            return SheetCell(coord: coord, rawValue: b ? "1" : "0", formula: nil, type: "b", styleIndex: existingStyle)
        case .string(let s):
            if s.hasPrefix("=") {
                return SheetCell(coord: coord, rawValue: nil, formula: String(s.dropFirst()), type: nil, styleIndex: existingStyle)
            }
            return SheetCell(coord: coord, rawValue: s, formula: nil, type: "inlineStr", styleIndex: existingStyle)
        default:
            return SheetCell(coord: coord, rawValue: value.stringValue ?? "", formula: nil, type: "inlineStr", styleIndex: existingStyle)
        }
    }

    /// Returns true if an Excel sheet name requires single-quote wrapping in formula references
    /// (e.g. starts with a digit like `2024`, contains spaces/punctuation, looks like a cell ref, or is `TRUE`/`FALSE`).
    static func excelSheetNameNeedsQuotes(_ name: String) -> Bool {
        guard let first = name.first else { return true }
        if !(first.isLetter || first == "_") { return true }
        if name.contains(where: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == ".") }) { return true }
        let up = name.uppercased()
        if up == "TRUE" || up == "FALSE" { return true }
        if CellCoordinate.parse(up) != nil { return true }
        // R1C1-style identifier (e.g. R1C1, C1, R2)
        if up.range(of: #"^(?:R\d*C\d*|C\d+|R\d+)$"#, options: .regularExpression) != nil { return true }
        return false
    }

    // MARK: - XLSX Loader & Surgical Patcher

    private func applyXLSXOperations(_ wb: inout WorkbookData, operations: [DocumentOperation]) throws -> [String] {
        var summaries: [String] = []
        var dirtyCellsBySheet: [String: Set<CellCoordinate>] = [:]
        var newlyAddedSheets: Set<String> = []
        var structureChanged = false

        for op in operations {
            switch op.op.lowercased() {
            case "set_cells", "set_cell":
                let sheetName = scalarSheetName("sheet", in: op.params) ?? wb.sheets.first?.name ?? "Sheet1"
                let sheetIdx = try resolveSheetIndex(named: sheetName, in: wb)
                var cellUpdates: [(CellCoordinate, DocumentJSONValue)] = []
                if let map = op.params["cells"]?.objectValue {
                    for (k, v) in map {
                        guard let coord = CellCoordinate.parse(k) else {
                            throw DocumentError("Invalid cell reference '\(k)'.")
                        }
                        cellUpdates.append((coord, v))
                    }
                } else if let cellRef = op.params["cell"]?.stringValue, let coord = CellCoordinate.parse(cellRef) {
                    cellUpdates.append((coord, op.params["value"] ?? .null))
                } else {
                    throw DocumentError("Operation '\(op.op)' requires 'cells' object or 'cell' + 'value'.")
                }
                cellUpdates.sort { $0.0 < $1.0 }
                for (coord, val) in cellUpdates {
                    let existingStyle = wb.sheets[sheetIdx].cells[coord]?.styleIndex
                    if let cell = makeSheetCell(coord: coord, value: val, existingStyle: existingStyle) {
                        wb.sheets[sheetIdx].cells[coord] = cell
                    } else {
                        wb.sheets[sheetIdx].cells.removeValue(forKey: coord)
                    }
                    dirtyCellsBySheet[wb.sheets[sheetIdx].name, default: []].insert(coord)
                }
                summaries.append("Updated \(cellUpdates.count) cell(s) in \(wb.sheets[sheetIdx].name)")

            case "clear_range", "clear_cells":
                let sheetName = scalarSheetName("sheet", in: op.params) ?? wb.sheets.first?.name ?? "Sheet1"
                let sheetIdx = try resolveSheetIndex(named: sheetName, in: wb, suggestAdd: false)
                if let cellList = op.params["cells"]?.arrayValue, !cellList.isEmpty {
                    var cleared = 0
                    for item in cellList {
                        guard let ref = item.stringValue, let coord = CellCoordinate.parse(ref) else {
                            throw DocumentError("Invalid cell reference in 'clear_cells'.")
                        }
                        if wb.sheets[sheetIdx].cells.removeValue(forKey: coord) != nil {
                            dirtyCellsBySheet[wb.sheets[sheetIdx].name, default: []].insert(coord)
                            cleared += 1
                        }
                    }
                    summaries.append("Cleared \(cleared) cell(s) in \(wb.sheets[sheetIdx].name)")
                } else if let rangeStr = op.params["range"]?.stringValue,
                          let (_, bounds) = Optional(parseSectionAndRange(rangeStr)),
                          let (start, end) = bounds {
                    let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
                    let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
                    var cleared = 0
                    for coord in Array(wb.sheets[sheetIdx].cells.keys) {
                        if coord.row >= r1 && coord.row <= r2 && coord.col >= c1 && coord.col <= c2 {
                            wb.sheets[sheetIdx].cells.removeValue(forKey: coord)
                            dirtyCellsBySheet[wb.sheets[sheetIdx].name, default: []].insert(coord)
                            cleared += 1
                        }
                    }
                    summaries.append("Cleared \(cleared) cell(s) in \(wb.sheets[sheetIdx].name)!\(rangeStr)")
                } else {
                    throw DocumentError("Operation '\(op.op)' requires valid 'range' (e.g. 'A2:D10') or 'cells' array.")
                }

            case "append_rows":
                let sheetName = scalarSheetName("sheet", in: op.params) ?? wb.sheets.first?.name ?? "Sheet1"
                let sheetIdx = try resolveSheetIndex(named: sheetName, in: wb)
                guard let rows = op.params["rows"]?.arrayValue, !rows.isEmpty else {
                    throw DocumentError("Operation 'append_rows' requires valid 'sheet' and non-empty 'rows' array.")
                }
                var nextRow = wb.sheets[sheetIdx].maxRow + 1
                var appended = 0
                for rowVal in rows {
                    guard let cols = rowVal.arrayValue else { continue }
                    for (cIdx, val) in cols.enumerated() {
                        let coord = CellCoordinate(col: cIdx + 1, row: nextRow)
                        if let cell = makeSheetCell(coord: coord, value: val, existingStyle: nil) {
                            wb.sheets[sheetIdx].cells[coord] = cell
                            dirtyCellsBySheet[wb.sheets[sheetIdx].name, default: []].insert(coord)
                        }
                    }
                    nextRow += 1
                    appended += 1
                }
                summaries.append("Appended \(appended) row(s) to \(wb.sheets[sheetIdx].name)")

            case "add_sheet":
                guard let name = scalarSheetName("name", in: op.params) ?? scalarSheetName("sheet", in: op.params),
                      !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DocumentError("Operation 'add_sheet' requires 'name'.")
                }
                guard !wb.sheets.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
                    throw DocumentError("Sheet '\(name)' already exists.")
                }
                let newRelID = nextWorkbookRelID(in: wb.archive)
                let nextFileNum = nextWorksheetFileNum(in: wb.archive)
                let newSheetID = String((wb.sheets.compactMap { Int($0.sheetID) }.max() ?? 0) + 1)
                let entryPath = "xl/worksheets/sheet\(nextFileNum).xml"
                wb.sheets.append(SheetData(name: name, entryPath: entryPath, relID: newRelID, sheetID: newSheetID, cells: [:]))
                try addSheetMetadata(to: &wb, sheet: wb.sheets.last!)
                newlyAddedSheets.insert(name)
                structureChanged = true
                summaries.append("Added sheet '\(name)'")

            case "delete_sheet":
                guard let name = scalarSheetName("name", in: op.params) ?? scalarSheetName("sheet", in: op.params),
                      !name.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DocumentError("Operation 'delete_sheet' requires an existing sheet 'name'.")
                }
                let idx = try resolveSheetIndex(named: name, in: wb, suggestAdd: false)
                guard wb.sheets.count > 1 else {
                    throw DocumentError("Cannot delete the only remaining sheet '\(wb.sheets[idx].name)'.")
                }
                let removed = wb.sheets.remove(at: idx)
                try removeSheetMetadata(from: &wb, sheet: removed, removedIndex: idx, remainingCount: wb.sheets.count)
                dirtyCellsBySheet.removeValue(forKey: removed.name)
                newlyAddedSheets.remove(removed.name)
                structureChanged = true
                summaries.append("Deleted sheet '\(removed.name)'")

            case "rename_sheet":
                guard let oldName = scalarSheetName("old", in: op.params) ?? scalarSheetName("from", in: op.params) ?? scalarSheetName("old_name", in: op.params),
                      let newName = scalarSheetName("new", in: op.params) ?? scalarSheetName("to", in: op.params) ?? scalarSheetName("new_name", in: op.params),
                      !oldName.trimmingCharacters(in: .whitespaces).isEmpty,
                      !newName.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw DocumentError("Operation 'rename_sheet' requires existing 'old' and 'new' sheet names.")
                }
                let idx = try resolveSheetIndex(named: oldName, in: wb, suggestAdd: false)
                let priorName = wb.sheets[idx].name
                wb.sheets[idx].name = newName
                try updateWorkbookSheetName(in: &wb, relID: wb.sheets[idx].relID, newName: newName)
                // Rewrite cross-sheet references in formulas across all sheets so renamed sheets stay valid.
                let needsQuote = Self.excelSheetNameNeedsQuotes(newName)
                let quotedNew = needsQuote ? "'\(newName.replacingOccurrences(of: "'", with: "''"))'!" : "\(newName)!"
                let candidates = ["'\(priorName.replacingOccurrences(of: "'", with: "''"))'!", "\(priorName)!"]
                for sIdx in wb.sheets.indices {
                    for (coord, var cell) in wb.sheets[sIdx].cells {
                        guard var f = cell.formula, !f.isEmpty else { continue }
                        var changed = false
                        for pat in candidates where f.contains(pat) {
                            f = f.replacingOccurrences(of: pat, with: quotedNew)
                            changed = true
                        }
                        if changed {
                            cell.formula = f
                            wb.sheets[sIdx].cells[coord] = cell
                            dirtyCellsBySheet[wb.sheets[sIdx].name, default: []].insert(coord)
                        }
                    }
                }
                if let movedDirty = dirtyCellsBySheet.removeValue(forKey: priorName) {
                    dirtyCellsBySheet[newName, default: []].formUnion(movedDirty)
                }
                structureChanged = true
                summaries.append("Renamed sheet '\(priorName)' -> '\(newName)'")

            default:
                throw DocumentError("Unsupported spreadsheet operation '\(op.op)'. Supported operations: set_cells, append_rows, clear_range, clear_cells, add_sheet, delete_sheet, rename_sheet.")
            }
        }

        // Recalculate all formulas (cycle-safe, memoized across all sheets) and collect cells whose cached <v> changed.
        let recalcChanged = recalculateAllFormulas(&wb)
        for (sheetName, coords) in recalcChanged {
            dirtyCellsBySheet[sheetName, default: []].formUnion(coords)
        }

        // Invalidate stale xl/calcChain.xml whenever cells or sheet structure changed so Excel never shows a repair dialog.
        if !dirtyCellsBySheet.isEmpty || !newlyAddedSheets.isEmpty || structureChanged {
            removeCalcChain(from: &wb.archive)
        }

        for sheet in wb.sheets {
            let dirty = dirtyCellsBySheet[sheet.name] ?? []
            if !dirty.isEmpty || newlyAddedSheets.contains(sheet.name) {
                try patchSheetXML(sheet, dirtyCoords: dirty, into: &wb.archive)
            }
        }
        return summaries
    }

    // MARK: - Section / Range Parsing

    private func parseSectionAndRange(_ raw: String?, sheetNames: [String] = []) -> (String?, (CellCoordinate, CellCoordinate)?) {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return (nil, nil)
        }
        if let bang = raw.lastIndex(of: "!") {
            let sheet = String(raw[..<bang]).trimmingCharacters(in: CharacterSet(charactersIn: "' "))
            let rangePart = String(raw[raw.index(after: bang)...])
            return (sheet.isEmpty ? nil : sheet, parseRangeOnly(rangePart))
        }
        let unquoted = raw.trimmingCharacters(in: CharacterSet(charactersIn: "' "))
        if sheetNames.contains(where: { $0.caseInsensitiveCompare(unquoted) == .orderedSame }) {
            return (unquoted, nil)
        }
        if let r = parseRangeOnly(raw) {
            return (nil, r)
        }
        return (unquoted, nil)
    }

    private func parseRangeOnly(_ raw: String) -> (CellCoordinate, CellCoordinate)? {
        let parts = raw.split(separator: ":")
        if parts.count == 2, let a = CellCoordinate.parse(String(parts[0])), let b = CellCoordinate.parse(String(parts[1])) {
            return (a, b)
        }
        if parts.count == 1, let a = CellCoordinate.parse(String(parts[0])) {
            return (a, a)
        }
        return nil
    }
}
