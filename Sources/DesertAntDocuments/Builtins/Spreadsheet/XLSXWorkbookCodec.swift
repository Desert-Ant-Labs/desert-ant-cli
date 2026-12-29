import Foundation

/// OOXML `.xlsx` / `.xlsm` workbook reader, cycle-safe formula recalculator,
/// surgical worksheet XML patcher, and minimal workbook scaffold extracted from `SpreadsheetExtension`.
extension SpreadsheetExtension {
    struct SheetCellKey: Hashable {
        let sheetLower: String
        let coord: CellCoordinate
    }

    enum EvalState {
        case visiting
        case done(FormulaValue)
    }

    func loadXLSX(data: Data) throws -> WorkbookData {
        let archive = try OOXMLArchive(data: data)

        // Shared strings (optional)
        var sharedStrings: [String] = []
        if archive.contains("xl/sharedStrings.xml"),
           let ssXML = try? archive.readUTF8("xl/sharedStrings.xml"),
           let ssRoot = try? XMLMini.parse(ssXML) {
            for si in ssRoot.children(localName: "si") {
                // Read direct <t> and rich-text <r><t>, skipping <rPh> CJK phonetic ruby guides.
                var text = ""
                for child in si.elementChildren {
                    if child.localName == "t" {
                        text.append(child.allText())
                    } else if child.localName == "r" {
                        for t in child.children(localName: "t") { text.append(t.allText()) }
                    }
                }
                sharedStrings.append(text)
            }
        }

        // Relationships: rId -> target
        var relTargets: [String: String] = [:]
        if archive.contains("xl/_rels/workbook.xml.rels"),
           let relXML = try? archive.readUTF8("xl/_rels/workbook.xml.rels"),
           let relRoot = try? XMLMini.parse(relXML) {
            for rel in relRoot.children(localName: "Relationship") {
                if let id = rel.attribute("Id"), let target = rel.attribute("Target") {
                    relTargets[id] = target
                }
            }
        }

        let wbXML = try archive.readUTF8("xl/workbook.xml")
        let wbRoot = try XMLMini.parse(wbXML)
        let sheetNodes = wbRoot.firstChild(localName: "sheets")?.children(localName: "sheet") ?? []

        var sheets: [SheetData] = []
        for (idx, sNode) in sheetNodes.enumerated() {
            let name = sNode.attribute("name") ?? "Sheet\(idx + 1)"
            let relID = sNode.attribute("r:id") ?? sNode.attribute("id") ?? "rId\(idx + 1)"
            let sheetID = sNode.attribute("sheetId") ?? String(idx + 1)
            let rawTarget = relTargets[relID] ?? "worksheets/sheet\(idx + 1).xml"
            let normalizedTarget: String
            if rawTarget.hasPrefix("/xl/") {
                normalizedTarget = String(rawTarget.dropFirst())
            } else if rawTarget.hasPrefix("/") {
                normalizedTarget = String(rawTarget.dropFirst())
            } else if rawTarget.hasPrefix("xl/") {
                normalizedTarget = rawTarget
            } else {
                normalizedTarget = "xl/\(rawTarget)"
            }

            var cells: [CellCoordinate: SheetCell] = [:]
            if archive.contains(normalizedTarget) {
                let sheetXML = try archive.readUTF8(normalizedTarget)
                let sheetRoot = try XMLMini.parse(sheetXML)
                if let sheetData = sheetRoot.firstChild(localName: "sheetData") {
                    var sharedMasters: [String: (origin: CellCoordinate, formula: String)] = [:]
                    for rowNode in sheetData.children(localName: "row") {
                        for cNode in rowNode.children(localName: "c") {
                            guard let ref = cNode.attribute("r"), let coord = CellCoordinate.parse(ref) else { continue }
                            let type = cNode.attribute("t")
                            let style = cNode.attribute("s")
                            var formula: String? = nil
                            if let fNode = cNode.firstChild(localName: "f") {
                                let rawF = fNode.allText()
                                let isShared = fNode.attribute("t")?.lowercased() == "shared"
                                if isShared, let si = fNode.attribute("si") {
                                    if !rawF.isEmpty {
                                        sharedMasters[si] = (coord, rawF)
                                        formula = rawF
                                    } else if let master = sharedMasters[si] {
                                        let dCol = coord.col - master.origin.col
                                        let dRow = coord.row - master.origin.row
                                        formula = Self.shiftFormulaReferences(master.formula, dCol: dCol, dRow: dRow)
                                    }
                                } else if !rawF.isEmpty {
                                    formula = rawF
                                }
                            }
                            var value: String?
                            if type == "inlineStr" {
                                value = cNode.firstChild(localName: "is")?.descendants(localName: "t").map { $0.allText() }.joined()
                            } else if let vText = cNode.firstChild(localName: "v")?.allText() {
                                if type == "s", let ssIdx = Int(vText), ssIdx >= 0, ssIdx < sharedStrings.count {
                                    value = sharedStrings[ssIdx]
                                } else {
                                    value = vText
                                }
                            }
                            cells[coord] = SheetCell(coord: coord, rawValue: value, formula: formula, type: type, styleIndex: style)
                        }
                    }
                }
            }
            sheets.append(SheetData(name: name, entryPath: normalizedTarget, relID: relID, sheetID: sheetID, cells: cells))
        }

        return WorkbookData(archive: archive, sharedStrings: sharedStrings, sheets: sheets)
    }

    func nextWorkbookRelID(in archive: OOXMLArchive) -> String {
        var maxNum = 0
        if archive.contains("xl/_rels/workbook.xml.rels"),
           let relRoot = try? XMLMini.parse(try archive.readUTF8("xl/_rels/workbook.xml.rels")) {
            for rel in relRoot.children(localName: "Relationship") {
                if let id = rel.attribute("Id"), id.hasPrefix("rId"), let n = Int(id.dropFirst(3)) {
                    maxNum = max(maxNum, n)
                }
            }
        }
        return "rId\(maxNum + 1)"
    }

    func nextWorksheetFileNum(in archive: OOXMLArchive) -> Int {
        var maxNum = 0
        for name in archive.entryNames where name.hasPrefix("xl/worksheets/sheet") && name.hasSuffix(".xml") {
            let mid = name.dropFirst("xl/worksheets/sheet".count).dropLast(".xml".count)
            if let n = Int(mid) { maxNum = max(maxNum, n) }
        }
        return maxNum + 1
    }

    func removeCalcChain(from archive: inout OOXMLArchive) {
        guard archive.contains("xl/calcChain.xml") else { return }
        archive.removeEntry("xl/calcChain.xml")
        if archive.contains("xl/_rels/workbook.xml.rels"),
           let relRoot = try? XMLMini.parse(try archive.readUTF8("xl/_rels/workbook.xml.rels")) {
            relRoot.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "Relationship" else { return false }
                let target = (el.attribute("Target") ?? "").lowercased()
                let type = (el.attribute("Type") ?? "").lowercased()
                return target.contains("calcchain") || type.contains("calcchain")
            }
            archive.setUTF8("xl/_rels/workbook.xml.rels", text: relRoot.serialize(xmlDeclaration: true))
        }
        if archive.contains("[Content_Types].xml"),
           let ctRoot = try? XMLMini.parse(try archive.readUTF8("[Content_Types].xml")) {
            ctRoot.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "Override" else { return false }
                return (el.attribute("PartName") ?? "").lowercased() == "/xl/calcchain.xml"
            }
            archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
        }
    }

    /// Cycle-safe, memoized whole-workbook formula recalculation that resolves forward and
    /// cross-sheet dependencies accurately without stack overflow.
    func recalculateAllFormulas(_ wb: inout WorkbookData) -> [String: Set<CellCoordinate>] {
        let sheetsSnapshot = wb.sheets
        var memo: [SheetCellKey: EvalState] = [:]
        var changedBySheet: [String: Set<CellCoordinate>] = [:]

        func resolveMemoized(sheetName: String, coord: CellCoordinate) -> FormulaValue {
            guard let sheet = sheetsSnapshot.first(where: { $0.name.caseInsensitiveCompare(sheetName) == .orderedSame }) else {
                return .error("#REF!")
            }
            guard let cell = sheet.cells[coord] else { return .empty }
            guard let f = cell.formula, !f.isEmpty else {
                return cell.formulaValue
            }
            let key = SheetCellKey(sheetLower: sheet.name.lowercased(), coord: coord)
            if let state = memo[key] {
                switch state {
                case .visiting:
                    return .error("#REF!")
                case .done(let cached):
                    return cached
                }
            }
            memo[key] = .visiting
            let eval = FormulaEvaluator(defaultSheet: sheet.name) { reqSheet, reqCoord in
                resolveMemoized(sheetName: reqSheet ?? sheet.name, coord: reqCoord)
            }
            let computed = eval.evaluate(f)
            let finalVal: FormulaValue
            if case .error("#NAME?") = computed, cell.rawValue != nil {
                finalVal = cell.formulaValue
            } else {
                finalVal = computed
            }
            memo[key] = .done(finalVal)
            return finalVal
        }

        for sIdx in wb.sheets.indices {
            let sheetName = wb.sheets[sIdx].name
            let formulaCoords = wb.sheets[sIdx].cells.values.filter { $0.formula != nil }.map(\.coord).sorted()
            for coord in formulaCoords {
                let oldRaw = wb.sheets[sIdx].cells[coord]?.rawValue
                let oldType = wb.sheets[sIdx].cells[coord]?.type
                let val = resolveMemoized(sheetName: sheetName, coord: coord)
                switch val {
                case .number(let n):
                    guard n.isFinite else {
                        wb.sheets[sIdx].cells[coord]?.rawValue = "#NUM!"
                        wb.sheets[sIdx].cells[coord]?.type = "e"
                        break
                    }
                    let s = (n.rounded() == n && abs(n) < 1e15) ? String(Int64(n)) : String(n)
                    wb.sheets[sIdx].cells[coord]?.rawValue = s
                    wb.sheets[sIdx].cells[coord]?.type = nil
                case .string(let s):
                    wb.sheets[sIdx].cells[coord]?.rawValue = s
                    wb.sheets[sIdx].cells[coord]?.type = "str"
                case .bool(let b):
                    wb.sheets[sIdx].cells[coord]?.rawValue = b ? "1" : "0"
                    wb.sheets[sIdx].cells[coord]?.type = "b"
                case .error(let e):
                    if e != "#NAME?" {
                        wb.sheets[sIdx].cells[coord]?.rawValue = e
                        wb.sheets[sIdx].cells[coord]?.type = "e"
                    }
                case .empty:
                    wb.sheets[sIdx].cells[coord]?.rawValue = ""
                    wb.sheets[sIdx].cells[coord]?.type = nil
                }
                if wb.sheets[sIdx].cells[coord]?.rawValue != oldRaw || wb.sheets[sIdx].cells[coord]?.type != oldType {
                    changedBySheet[sheetName, default: []].insert(coord)
                }
            }
        }
        return changedBySheet
    }

    func evaluateFormula(_ formula: String, inSheet currentSheet: String, workbook wb: WorkbookData) -> FormulaValue {
        var visiting: Set<SheetCellKey> = []
        func evalRec(_ f: String, inSheet sName: String) -> FormulaValue {
            let eval = FormulaEvaluator(defaultSheet: sName) { requestedSheet, coord in
                let targetName = requestedSheet ?? sName
                guard let sheet = wb.sheets.first(where: { $0.name.caseInsensitiveCompare(targetName) == .orderedSame }) else {
                    return .error("#REF!")
                }
                guard let cell = sheet.cells[coord] else { return .empty }
                if let subFormula = cell.formula, !subFormula.isEmpty {
                    let key = SheetCellKey(sheetLower: sheet.name.lowercased(), coord: coord)
                    if visiting.contains(key) { return .error("#REF!") }
                    visiting.insert(key)
                    defer { visiting.remove(key) }
                    let res = evalRec(subFormula, inSheet: sheet.name)
                    if case .error("#NAME?") = res, cell.rawValue != nil {
                        return cell.formulaValue
                    }
                    return res
                }
                return cell.formulaValue
            }
            return eval.evaluate(f)
        }
        return evalRec(formula, inSheet: currentSheet)
    }

    /// Surgically patches ONLY modified `<c>` elements inside existing `<row>` nodes in `<sheetData>`,
    /// preserving untouched rows/cells verbatim (shared formulas `t="shared"`, array formulas,
    /// rich-text shared strings `t="s"`, row heights, hidden/outline flags, charts, styles, and merges).
    func patchSheetXML(_ sheet: SheetData, dirtyCoords: Set<CellCoordinate>, into archive: inout OOXMLArchive) throws {
        let sheetRoot: XMLNode
        if archive.contains(sheet.entryPath), let existing = try? archive.readUTF8(sheet.entryPath) {
            sheetRoot = try XMLMini.parse(existing)
        } else {
            sheetRoot = XMLNode(
                name: "worksheet",
                attributes: [("xmlns", "http://schemas.openxmlformats.org/spreadsheetml/2006/main")]
            )
        }

        let sheetData: XMLNode
        if let existingSD = sheetRoot.firstChild(localName: "sheetData") {
            sheetData = existingSD
        } else {
            let created = XMLNode(name: "sheetData")
            sheetRoot.children.append(.element(created))
            sheetData = created
        }

        var rowNodesByNum: [Int: XMLNode] = [:]
        for rowNode in sheetData.children(localName: "row") {
            if let rStr = rowNode.attribute("r"), let rNum = Int(rStr) {
                rowNodesByNum[rNum] = rowNode
            }
        }

        var dirtyByRow: [Int: [CellCoordinate]] = [:]
        for coord in dirtyCoords {
            dirtyByRow[coord.row, default: []].append(coord)
        }

        for rNum in dirtyByRow.keys.sorted() {
            let coords = (dirtyByRow[rNum] ?? []).sorted()
            let rowNode: XMLNode
            if let existing = rowNodesByNum[rNum] {
                rowNode = existing
            } else {
                let created = XMLNode(name: "row", attributes: [("r", String(rNum))])
                rowNodesByNum[rNum] = created
                let insertPos = sheetData.children.firstIndex { child in
                    guard case .element(let el) = child, el.localName == "row",
                          let rn = el.attribute("r").flatMap(Int.init) else { return false }
                    return rn > rNum
                } ?? sheetData.children.count
                sheetData.children.insert(.element(created), at: insertPos)
                rowNode = created
            }

            for coord in coords {
                let targetRef = coord.a1
                let existingIdx = rowNode.children.firstIndex { child in
                    guard case .element(let el) = child, el.localName == "c" else { return false }
                    return el.attribute("r")?.uppercased() == targetRef
                }

                guard let cell = sheet.cells[coord] else {
                    if let idx = existingIdx { rowNode.children.remove(at: idx) }
                    continue
                }

                if let idx = existingIdx,
                   case .element(let existingCell) = rowNode.children[idx],
                   let existingF = existingCell.firstChild(localName: "f"),
                   let fType = existingF.attribute("t"), !fType.isEmpty,
                   let cellF = cell.formula, !cellF.isEmpty,
                   (existingF.allText() == cellF || (fType.lowercased() == "shared" && existingF.allText().isEmpty)) {
                    if let t = cell.type, t == "str" || t == "b" || t == "e" {
                        existingCell.setAttribute("t", value: t)
                    } else {
                        existingCell.removeAttribute("t")
                    }
                    existingCell.children.removeAll { ch in
                        if case .element(let el) = ch { return el.localName == "v" }
                        return false
                    }
                    if let v = cell.rawValue, !v.isEmpty {
                        existingCell.children.append(.element(XMLNode(name: "v", children: [.text(v)])))
                    }
                    continue
                }

                let newNode = makeCellNode(cell)
                if let idx = existingIdx {
                    rowNode.children[idx] = .element(newNode)
                } else {
                    let insertPos = rowNode.children.firstIndex { child in
                        guard case .element(let el) = child, el.localName == "c",
                              let ref = el.attribute("r"), let c = CellCoordinate.parse(ref) else { return false }
                        return c.col > coord.col
                    } ?? rowNode.children.count
                    rowNode.children.insert(.element(newNode), at: insertPos)
                }
            }
        }

        if let dimNode = sheetRoot.firstChild(localName: "dimension"), sheet.maxRow > 0 && sheet.maxCol > 0 {
            dimNode.setAttribute("ref", value: sheet.dimension)
        }
        archive.setUTF8(sheet.entryPath, text: sheetRoot.serialize(xmlDeclaration: true))
    }

    func makeCellNode(_ cell: SheetCell) -> XMLNode {
        var attrs: [(String, String)] = [("r", cell.coord.a1)]
        if let s = cell.styleIndex { attrs.append(("s", s)) }
        var children: [XMLNode.XMLChild] = []
        if let f = cell.formula, !f.isEmpty {
            if let t = cell.type {
                if t == "s" || t == "inlineStr" {
                    attrs.append(("t", "str"))
                } else if t == "str" || t == "b" || t == "e" {
                    attrs.append(("t", t))
                }
            }
            children.append(.element(XMLNode(name: "f", children: [.text(f)])))
            if let v = cell.rawValue, !v.isEmpty {
                children.append(.element(XMLNode(name: "v", children: [.text(v)])))
            }
        } else if cell.type == "inlineStr" || cell.type == "s" || cell.type == "str" {
            attrs.append(("t", "inlineStr"))
            let tNode = XMLNode(name: "t", attributes: [("xml:space", "preserve")], children: [.text(cell.rawValue ?? "")])
            children.append(.element(XMLNode(name: "is", children: [.element(tNode)])))
        } else if cell.type == "b" || cell.type == "e" {
            attrs.append(("t", cell.type!))
            if let v = cell.rawValue {
                children.append(.element(XMLNode(name: "v", children: [.text(v)])))
            }
        } else if let v = cell.rawValue, !v.isEmpty {
            children.append(.element(XMLNode(name: "v", children: [.text(v)])))
        }
        return XMLNode(name: "c", attributes: attrs, children: children)
    }

    func addSheetMetadata(to wb: inout WorkbookData, sheet: SheetData) throws {
        let wbRoot = try XMLMini.parse(try wb.archive.readUTF8("xl/workbook.xml"))
        if let sheetsNode = wbRoot.firstChild(localName: "sheets") {
            sheetsNode.children.append(.element(XMLNode(
                name: "sheet",
                attributes: [("name", sheet.name), ("sheetId", sheet.sheetID), ("r:id", sheet.relID)]
            )))
            wb.archive.setUTF8("xl/workbook.xml", text: wbRoot.serialize(xmlDeclaration: true))
        }
        let relRoot = try XMLMini.parse(try wb.archive.readUTF8("xl/_rels/workbook.xml.rels"))
        let targetRel = sheet.entryPath.hasPrefix("xl/") ? String(sheet.entryPath.dropFirst(3)) : sheet.entryPath
        relRoot.children.append(.element(XMLNode(
            name: "Relationship",
            attributes: [
                ("Id", sheet.relID),
                ("Type", "http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"),
                ("Target", targetRel),
            ]
        )))
        wb.archive.setUTF8("xl/_rels/workbook.xml.rels", text: relRoot.serialize(xmlDeclaration: true))
        let ctRoot = try XMLMini.parse(try wb.archive.readUTF8("[Content_Types].xml"))
        ctRoot.children.append(.element(XMLNode(
            name: "Override",
            attributes: [
                ("PartName", "/\(sheet.entryPath)"),
                ("ContentType", "application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"),
            ]
        )))
        wb.archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
    }

    func updateWorkbookSheetName(in wb: inout WorkbookData, relID: String, newName: String) throws {
        let wbRoot = try XMLMini.parse(try wb.archive.readUTF8("xl/workbook.xml"))
        if let sheetsNode = wbRoot.firstChild(localName: "sheets") {
            for s in sheetsNode.children(localName: "sheet") where (s.attribute("r:id") ?? s.attribute("id")) == relID {
                s.setAttribute("name", value: newName)
            }
            wb.archive.setUTF8("xl/workbook.xml", text: wbRoot.serialize(xmlDeclaration: true))
        }
    }

    func removeSheetMetadata(from wb: inout WorkbookData, sheet: SheetData, removedIndex: Int, remainingCount: Int) throws {
        let wbRoot = try XMLMini.parse(try wb.archive.readUTF8("xl/workbook.xml"))
        if let sheetsNode = wbRoot.firstChild(localName: "sheets") {
            sheetsNode.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "sheet" else { return false }
                return (el.attribute("r:id") ?? el.attribute("id")) == sheet.relID
            }
        }
        // Clamp activeTab / firstSheet so Excel never opens with an out-of-bounds tab index.
        if let bookViews = wbRoot.firstChild(localName: "bookViews") {
            let maxIdx = max(0, remainingCount - 1)
            for view in bookViews.children(localName: "workbookView") {
                if let activeStr = view.attribute("activeTab"), let active = Int(activeStr) {
                    let nextActive = active == removedIndex ? min(removedIndex, maxIdx) : (active > removedIndex ? active - 1 : active)
                    view.setAttribute("activeTab", value: String(max(0, min(nextActive, maxIdx))))
                }
                if let firstStr = view.attribute("firstSheet"), let first = Int(firstStr) {
                    let nextFirst = first > removedIndex ? first - 1 : first
                    view.setAttribute("firstSheet", value: String(max(0, min(nextFirst, maxIdx))))
                }
            }
        }
        // Prune or shift localSheetId on <definedNames> so sheet-scoped names stay consistent.
        if let definedNames = wbRoot.firstChild(localName: "definedNames") {
            definedNames.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "definedName",
                      let localStr = el.attribute("localSheetId"), let localIdx = Int(localStr) else {
                    return false
                }
                if localIdx == removedIndex { return true }
                if localIdx > removedIndex {
                    el.setAttribute("localSheetId", value: String(localIdx - 1))
                }
                return false
            }
        }
        wb.archive.setUTF8("xl/workbook.xml", text: wbRoot.serialize(xmlDeclaration: true))

        if wb.archive.contains("xl/_rels/workbook.xml.rels"),
           let relRoot = try? XMLMini.parse(try wb.archive.readUTF8("xl/_rels/workbook.xml.rels")) {
            relRoot.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "Relationship" else { return false }
                return el.attribute("Id") == sheet.relID
            }
            wb.archive.setUTF8("xl/_rels/workbook.xml.rels", text: relRoot.serialize(xmlDeclaration: true))
        }
        if wb.archive.contains("[Content_Types].xml"),
           let ctRoot = try? XMLMini.parse(try wb.archive.readUTF8("[Content_Types].xml")) {
            let targetPart = "/\(sheet.entryPath)".lowercased()
            ctRoot.children.removeAll { child in
                guard case .element(let el) = child, el.localName == "Override" else { return false }
                return (el.attribute("PartName") ?? "").lowercased() == targetPart
            }
            wb.archive.setUTF8("[Content_Types].xml", text: ctRoot.serialize(xmlDeclaration: true))
        }
        wb.archive.removeEntry(sheet.entryPath)
        // Remove orphaned worksheet relationships entry (e.g. xl/worksheets/_rels/sheet2.xml.rels) if present.
        let nsPath = sheet.entryPath as NSString
        let relsEntry = "\(nsPath.deletingLastPathComponent)/_rels/\(nsPath.lastPathComponent).rels"
        if wb.archive.contains(relsEntry) {
            wb.archive.removeEntry(relsEntry)
        }
    }

    /// Shifts relative A1 cell references in a shared Excel formula by `(dCol, dRow)`,
    /// honoring `$` absolute locks and skipping quoted string literals and function names.
    static func shiftFormulaReferences(_ formula: String, dCol: Int, dRow: Int) -> String {
        guard dCol != 0 || dRow != 0 else { return formula }
        let chars = Array(formula)
        let n = chars.count
        var out = ""
        var i = 0
        while i < n {
            let ch = chars[i]
            if ch == "\"" {
                out.append(ch)
                i += 1
                while i < n {
                    out.append(chars[i])
                    if chars[i] == "\"" {
                        if i + 1 < n && chars[i + 1] == "\"" {
                            out.append(chars[i + 1])
                            i += 2
                            continue
                        }
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            if ch == "'" {
                out.append(ch)
                i += 1
                while i < n {
                    out.append(chars[i])
                    if chars[i] == "'" {
                        i += 1
                        break
                    }
                    i += 1
                }
                continue
            }
            let prevIsIdent: Bool = {
                guard i > 0 else { return false }
                let p = chars[i - 1]
                return p.isLetter || p.isNumber || p == "_" || p == "."
            }()
            if !prevIsIdent && (ch == "$" || (ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z")) {
                var j = i
                var absCol = false
                if j < n && chars[j] == "$" { absCol = true; j += 1 }
                let colStart = j
                while j < n && ((chars[j] >= "A" && chars[j] <= "Z") || (chars[j] >= "a" && chars[j] <= "z")) {
                    j += 1
                }
                let colLen = j - colStart
                if colLen >= 1 && colLen <= 3 {
                    var absRow = false
                    if j < n && chars[j] == "$" { absRow = true; j += 1 }
                    let rowStart = j
                    while j < n && chars[j] >= "0" && chars[j] <= "9" { j += 1 }
                    let rowLen = j - rowStart
                    let nextIsForbidden: Bool = {
                        guard j < n else { return false }
                        let nx = chars[j]
                        return nx.isLetter || nx.isNumber || nx == "_" || nx == "(" || nx == "!"
                    }()
                    if rowLen >= 1 && !nextIsForbidden {
                        let colStr = String(chars[colStart..<(colStart + colLen)]).uppercased()
                        let rowStr = String(chars[rowStart..<(rowStart + rowLen)])
                        if let coord = CellCoordinate.parse("\(colStr)\(rowStr)") {
                            let newCol = absCol ? coord.col : max(1, coord.col + dCol)
                            let newRow = absRow ? coord.row : max(1, coord.row + dRow)
                            let shiftedCol = CellCoordinate.columnLetters(newCol)
                            out.append((absCol ? "$" : "") + shiftedCol + (absRow ? "$" : "") + String(newRow))
                            i = j
                            continue
                        }
                    }
                }
            }
            out.append(ch)
            i += 1
        }
        return out
    }

    static func minimalXLSXData(sheetName: String) -> Data {
        var archive = OOXMLArchive()
        let escName = XMLMini.escapeAttribute(sheetName)
        archive.setUTF8("[Content_Types].xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">
          <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>
          <Default Extension="xml" ContentType="application/xml"/>
          <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>
          <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>
          <Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>
        </Types>
        """)
        archive.setUTF8("_rels/.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>
        </Relationships>
        """)
        archive.setUTF8("xl/workbook.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
          <sheets><sheet name="\(escName)" sheetId="1" r:id="rId1"/></sheets>
        </workbook>
        """)
        archive.setUTF8("xl/_rels/workbook.xml.rels", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
          <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
          <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>
        </Relationships>
        """)
        archive.setUTF8("xl/styles.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
          <fills count="1"><fill><patternFill patternType="none"/></fill></fills>
          <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>
        </styleSheet>
        """)
        archive.setUTF8("xl/worksheets/sheet1.xml", text: """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <sheetData/>
        </worksheet>
        """)
        return archive.serialize()
    }
}
