import Foundation

/// Typed value returned by the native Excel formula evaluator.
public enum FormulaValue: Equatable, Sendable {
    case number(Double)
    case string(String)
    case bool(Bool)
    case empty
    case error(String)

    public var numberValue: Double? {
        switch self {
        case .number(let n): return n
        case .bool(let b): return b ? 1 : 0
        case .empty: return 0
        case .string(let s): return Double(s.trimmingCharacters(in: .whitespaces))
        case .error: return nil
        }
    }

    public var stringValue: String {
        switch self {
        case .number(let n):
            if n.isNaN || n.isInfinite { return "#NUM!" }
            if n.rounded() == n, abs(n) < 1e15 { return String(Int64(n)) }
            return String(n)
        case .string(let s): return s
        case .bool(let b): return b ? "TRUE" : "FALSE"
        case .empty: return ""
        case .error(let e): return e
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let b): return b
        case .number(let n): return n != 0
        case .empty: return false
        case .string(let s):
            let up = s.uppercased()
            if up == "TRUE" { return true }
            if up == "FALSE" { return false }
            return nil
        case .error: return nil
        }
    }

    public var isError: Bool {
        if case .error = self { return true }
        return false
    }
}

/// Cell coordinate helper (`A1` <-> `(col: 1, row: 1)`).
public struct CellCoordinate: Hashable, Sendable, Comparable {
    public let col: Int // 1-based (A = 1)
    public let row: Int // 1-based

    public init(col: Int, row: Int) {
        self.col = col
        self.row = row
    }

    public var a1: String {
        Self.columnLetters(col) + String(row)
    }

    public static func < (lhs: CellCoordinate, rhs: CellCoordinate) -> Bool {
        lhs.row != rhs.row ? lhs.row < rhs.row : lhs.col < rhs.col
    }

    public static func parse(_ raw: String) -> CellCoordinate? {
        let cleaned = raw.replacingOccurrences(of: "$", with: "").trimmingCharacters(in: .whitespaces).uppercased()
        var col = 0
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex, let ascii = cleaned[idx].asciiValue, ascii >= 65 && ascii <= 90 {
            col = col * 26 + Int(ascii - 64)
            idx = cleaned.index(after: idx)
        }
        guard col > 0, idx < cleaned.endIndex, let row = Int(cleaned[idx...]), row > 0 else {
            return nil
        }
        return CellCoordinate(col: col, row: row)
    }

    public static func columnLetters(_ col: Int) -> String {
        var n = col
        var chars: [Character] = []
        while n > 0 {
            let rem = (n - 1) % 26
            chars.append(Character(UnicodeScalar(65 + rem)!))
            n = (n - 1) / 26
        }
        return String(chars.reversed())
    }
}

/// Native Swift Excel formula evaluator for verifying and recalculating common formulas without LibreOffice.
public final class FormulaEvaluator {
    public typealias CellResolver = (_ sheet: String?, _ coord: CellCoordinate) -> FormulaValue

    private let defaultSheet: String
    private let resolveCell: CellResolver
    private var depth: Int = 0

    public init(defaultSheet: String, resolveCell: @escaping CellResolver) {
        self.defaultSheet = defaultSheet
        self.resolveCell = resolveCell
    }

    public func evaluate(_ rawFormula: String) -> FormulaValue {
        let trimmed = rawFormula.trimmingCharacters(in: .whitespacesAndNewlines)
        let expr = trimmed.hasPrefix("=") ? String(trimmed.dropFirst()) : trimmed
        let tokens = tokenize(expr)
        var pos = 0
        let val = parseComparison(tokens, &pos)
        return val
    }

    // MARK: - Tokenizer

    private enum Token: Equatable {
        case number(Double)
        case string(String)
        case ident(String)
        case op(String)
        case lparen
        case rparen
        case comma
        case colon
    }

    private func tokenize(_ s: String) -> [Token] {
        let chars = Array(s)
        var i = 0
        let n = chars.count
        var out: [Token] = []

        while i < n {
            let ch = chars[i]
            if ch.isWhitespace { i += 1; continue }
            if ch == "(" { out.append(.lparen); i += 1; continue }
            if ch == ")" { out.append(.rparen); i += 1; continue }
            if ch == "," { out.append(.comma); i += 1; continue }
            if ch == ":" { out.append(.colon); i += 1; continue }

            // String literal
            if ch == "\"" {
                i += 1
                var buf = ""
                while i < n {
                    if chars[i] == "\"" {
                        if i + 1 < n && chars[i + 1] == "\"" {
                            buf.append("\""); i += 2; continue
                        }
                        i += 1; break
                    }
                    buf.append(chars[i]); i += 1
                }
                out.append(.string(buf))
                continue
            }

            // Quoted sheet reference: 'My Sheet'!A1
            if ch == "'" {
                let start = i
                i += 1
                while i < n {
                    if chars[i] == "'" {
                        if i + 1 < n && chars[i + 1] == "'" { i += 2; continue }
                        i += 1; break
                    }
                    i += 1
                }
                if i < n && chars[i] == "!" {
                    i += 1
                    while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "$" || chars[i] == "_") {
                        i += 1
                    }
                }
                out.append(.ident(String(chars[start..<i])))
                continue
            }

            // Operators
            if i + 1 < n {
                let two = String(chars[i...(i + 1)])
                if two == "<>" || two == "<=" || two == ">=" {
                    out.append(.op(two)); i += 2; continue
                }
            }
            if "+-*/^&=<>".contains(ch) {
                out.append(.op(String(ch))); i += 1; continue
            }

            // Number
            if ch.isNumber || (ch == "." && i + 1 < n && chars[i + 1].isNumber) {
                let start = i
                while i < n && (chars[i].isNumber || chars[i] == ".") { i += 1 }
                if i < n && (chars[i] == "e" || chars[i] == "E") {
                    i += 1
                    if i < n && (chars[i] == "+" || chars[i] == "-") { i += 1 }
                    while i < n && chars[i].isNumber { i += 1 }
                }
                var num = Double(String(chars[start..<i])) ?? 0
                if i < n && chars[i] == "%" {
                    num /= 100.0
                    i += 1
                }
                out.append(.number(num))
                continue
            }

            // Excel error literal (#DIV/0!, #N/A, #REF!, #VALUE!, #NAME?, #NUM!, #NULL!)
            if ch == "#" {
                let start = i
                i += 1
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "/" || chars[i] == "!" || chars[i] == "?") {
                    i += 1
                }
                out.append(.ident(String(chars[start..<i])))
                continue
            }

            // Identifier, cell ref, or Sheet!Cell (never swallow '/' or '?' so A1/B1 tokenizes properly!)
            if ch.isLetter || ch == "$" || ch == "_" {
                let start = i
                while i < n && (chars[i].isLetter || chars[i].isNumber || chars[i] == "$" || chars[i] == "_" || chars[i] == "." || chars[i] == "!") {
                    i += 1
                }
                out.append(.ident(String(chars[start..<i])))
                continue
            }

            i += 1
        }
        return out
    }

    // MARK: - Recursive Descent Parser

    private func parseComparison(_ t: [Token], _ p: inout Int) -> FormulaValue {
        var left = parseConcat(t, &p)
        while p < t.count, case .op(let op) = t[p], ["=", "<>", "<", "<=", ">", ">="].contains(op) {
            p += 1
            let right = parseConcat(t, &p)
            if left.isError { return left }
            if right.isError { return right }
            let cmp = compare(left, right)
            let ok: Bool
            switch op {
            case "=": ok = cmp == 0
            case "<>": ok = cmp != 0
            case "<": ok = cmp < 0
            case "<=": ok = cmp <= 0
            case ">": ok = cmp > 0
            case ">=": ok = cmp >= 0
            default: ok = false
            }
            left = .bool(ok)
        }
        return left
    }

    private func parseConcat(_ t: [Token], _ p: inout Int) -> FormulaValue {
        var left = parseAddSub(t, &p)
        while p < t.count, t[p] == .op("&") {
            p += 1
            let right = parseAddSub(t, &p)
            if left.isError { return left }
            if right.isError { return right }
            left = .string(left.stringValue + right.stringValue)
        }
        return left
    }

    private func parseAddSub(_ t: [Token], _ p: inout Int) -> FormulaValue {
        var left = parseMulDiv(t, &p)
        while p < t.count, case .op(let op) = t[p], op == "+" || op == "-" {
            p += 1
            let right = parseMulDiv(t, &p)
            if left.isError { return left }
            if right.isError { return right }
            guard let a = left.numberValue, let b = right.numberValue else { return .error("#VALUE!") }
            let res = op == "+" ? a + b : a - b
            guard res.isFinite else { return .error("#NUM!") }
            left = .number(res)
        }
        return left
    }

    private func parseMulDiv(_ t: [Token], _ p: inout Int) -> FormulaValue {
        var left = parsePower(t, &p)
        while p < t.count, case .op(let op) = t[p], op == "*" || op == "/" {
            p += 1
            let right = parsePower(t, &p)
            if left.isError { return left }
            if right.isError { return right }
            guard let a = left.numberValue, let b = right.numberValue else { return .error("#VALUE!") }
            if op == "/" {
                if b == 0 { return .error("#DIV/0!") }
                let res = a / b
                guard res.isFinite else { return .error("#NUM!") }
                left = .number(res)
            } else {
                let res = a * b
                guard res.isFinite else { return .error("#NUM!") }
                left = .number(res)
            }
        }
        return left
    }

    private func parsePower(_ t: [Token], _ p: inout Int) -> FormulaValue {
        var left = parseUnary(t, &p)
        while p < t.count, t[p] == .op("^") {
            p += 1
            let right = parseUnary(t, &p)
            if left.isError { return left }
            if right.isError { return right }
            guard let a = left.numberValue, let b = right.numberValue else { return .error("#VALUE!") }
            let res = pow(a, b)
            guard res.isFinite else { return .error("#NUM!") }
            left = .number(res)
        }
        return left
    }

    private func parseUnary(_ t: [Token], _ p: inout Int) -> FormulaValue {
        if p < t.count, t[p] == .op("-") {
            p += 1
            let v = parseUnary(t, &p)
            if v.isError { return v }
            guard let n = v.numberValue else { return .error("#VALUE!") }
            return .number(-n)
        }
        if p < t.count, t[p] == .op("+") {
            p += 1
            return parseUnary(t, &p)
        }
        return parsePrimary(t, &p)
    }

    private func parsePrimary(_ t: [Token], _ p: inout Int) -> FormulaValue {
        guard p < t.count else { return .empty }
        switch t[p] {
        case .number(let n):
            p += 1
            return .number(n)
        case .string(let s):
            p += 1
            return .string(s)
        case .lparen:
            guard depth < 64 else { return .error("#REF!") }
            depth += 1
            defer { depth -= 1 }
            p += 1
            let val = parseComparison(t, &p)
            if p < t.count && t[p] == .rparen { p += 1 }
            return val
        case .ident(let raw):
            p += 1
            if raw.hasPrefix("#") { return .error(raw.uppercased()) }
            if p < t.count && t[p] == .lparen {
                return parseFunctionCall(name: raw.uppercased(), tokens: t, pos: &p)
            }
            let up = raw.uppercased()
            if up == "TRUE" { return .bool(true) }
            if up == "FALSE" { return .bool(false) }
            return evalSingleRef(raw)
        default:
            p += 1
            return .error("#VALUE!")
        }
    }

    // MARK: - Range & Function Evaluation

    private enum Arg {
        case value(FormulaValue)
        case range(sheet: String?, start: CellCoordinate, end: CellCoordinate)

        func expanded(_ resolve: CellResolver) -> [FormulaValue] {
            switch self {
            case .value(let v): return [v]
            case .range(let sheet, let start, let end):
                let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
                let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
                // Bound runaway full-sheet scans cleanly (max 100,000 cells)
                let maxCells = 100_000
                let colCount = max(1, c2 - c1 + 1)
                let maxRows = max(1, maxCells / colCount)
                let cappedR2 = min(r2, r1 + maxRows - 1)
                var vals: [FormulaValue] = []
                vals.reserveCapacity(min(maxCells, (cappedR2 - r1 + 1) * colCount))
                for r in r1...cappedR2 {
                    for c in c1...c2 {
                        vals.append(resolve(sheet, CellCoordinate(col: c, row: r)))
                    }
                }
                return vals
            }
        }
    }

    private static func parseColumnOnly(_ raw: String) -> Int? {
        let s = raw.replacingOccurrences(of: "$", with: "").uppercased()
        guard !s.isEmpty, s.allSatisfy({ $0 >= "A" && $0 <= "Z" }) else { return nil }
        var col = 0
        for scalar in s.unicodeScalars {
            col = col * 26 + Int(scalar.value - 64)
        }
        return col >= 1 && col <= 16_384 ? col : nil
    }

    private static func parseRowOnly(_ raw: String) -> Int? {
        let s = raw.replacingOccurrences(of: "$", with: "")
        guard !s.isEmpty, let row = Int(s), row >= 1, row <= 1_048_576 else { return nil }
        return row
    }

    private func parseFunctionCall(name: String, tokens t: [Token], pos p: inout Int) -> FormulaValue {
        guard depth < 32 else { return .error("#REF!") }
        depth += 1
        defer { depth -= 1 }

        if p < t.count && t[p] == .lparen { p += 1 }
        var args: [Arg] = []

        if p < t.count && t[p] != .rparen {
            while p < t.count {
                if p + 2 < t.count, t[p + 1] == .colon {
                    if case .ident(let a) = t[p], case .ident(let b) = t[p + 2] {
                        let (sheetA, rawA) = splitSheetAndRaw(a)
                        let (_, rawB) = splitSheetAndRaw(b)
                        p += 3
                        if let c1 = CellCoordinate.parse(rawA), let c2 = CellCoordinate.parse(rawB) {
                            args.append(.range(sheet: sheetA, start: c1, end: c2))
                        } else if let col1 = Self.parseColumnOnly(rawA), let col2 = Self.parseColumnOnly(rawB) {
                            // Whole-column range like A:A or B:D (bounded to 10,000 rows)
                            args.append(.range(
                                sheet: sheetA,
                                start: CellCoordinate(col: min(col1, col2), row: 1),
                                end: CellCoordinate(col: max(col1, col2), row: 10_000)
                            ))
                        } else {
                            args.append(.value(.error("#REF!")))
                        }
                    } else if case .number(let n1) = t[p], case .number(let n2) = t[p + 2],
                              n1 >= 1, n2 >= 1, n1.rounded() == n1, n2.rounded() == n2 {
                        // Whole-row range like 1:5 (bounded to 256 cols)
                        p += 3
                        args.append(.range(
                            sheet: nil,
                            start: CellCoordinate(col: 1, row: Int(min(n1, n2))),
                            end: CellCoordinate(col: 256, row: Int(max(n1, n2)))
                        ))
                    } else {
                        args.append(.value(parseComparison(t, &p)))
                    }
                } else {
                    args.append(.value(parseComparison(t, &p)))
                }
                if p < t.count && t[p] == .comma {
                    p += 1
                } else {
                    break
                }
            }
        }
        if p < t.count && t[p] == .rparen { p += 1 }

        return evalFunction(name, args: args)
    }

    private func splitSheetAndRaw(_ raw: String) -> (String?, String) {
        if let bang = raw.lastIndex(of: "!") {
            var sheet = String(raw[..<bang])
            if sheet.hasPrefix("'") && sheet.hasSuffix("'") && sheet.count >= 2 {
                sheet = String(sheet.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            }
            return (sheet, String(raw[raw.index(after: bang)...]))
        }
        return (nil, raw)
    }

    private func evalSingleRef(_ raw: String) -> FormulaValue {
        let (sheet, coord) = splitSheetRef(raw)
        guard let coord else { return .error("#NAME?") }
        return resolveCell(sheet, coord)
    }

    private func splitSheetRef(_ raw: String) -> (String?, CellCoordinate?) {
        if let bang = raw.lastIndex(of: "!") {
            var sheet = String(raw[..<bang])
            if sheet.hasPrefix("'") && sheet.hasSuffix("'") && sheet.count >= 2 {
                sheet = String(sheet.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            }
            let cellPart = String(raw[raw.index(after: bang)...])
            return (sheet, CellCoordinate.parse(cellPart))
        }
        return (nil, CellCoordinate.parse(raw))
    }

    private func scalar(_ arg: Arg) -> FormulaValue {
        switch arg {
        case .value(let v): return v
        case .range(let s, let start, _): return resolveCell(s, start)
        }
    }

    private func numericValues(from args: [Arg]) -> (nums: [Double], err: FormulaValue?) {
        var nums: [Double] = []
        for arg in args {
            switch arg {
            case .value(let v):
                if v.isError { return ([], v) }
                if let n = v.numberValue { nums.append(n) }
            case .range:
                for v in arg.expanded(resolveCell) {
                    if v.isError { return ([], v) }
                    if case .number(let n) = v { nums.append(n) }
                }
            }
        }
        return (nums, nil)
    }

    private func matchesCriteria(_ value: FormulaValue, criteria: FormulaValue) -> Bool {
        let critStr = criteria.stringValue.trimmingCharacters(in: .whitespaces)
        for prefix in [">=", "<=", "<>", ">", "<", "="] {
            if critStr.hasPrefix(prefix) {
                let rhsRaw = String(critStr.dropFirst(prefix.count))
                if let rhsNum = Double(rhsRaw) {
                    // Blank cells never match numeric criteria like "=0" or "<=0" (except "<>" which matches non-equal).
                    if value == .empty { return prefix == "<>" }
                    guard let lhsNum = value.numberValue else { return prefix == "<>" }
                    switch prefix {
                    case ">=": return lhsNum >= rhsNum
                    case "<=": return lhsNum <= rhsNum
                    case "<>": return lhsNum != rhsNum
                    case ">": return lhsNum > rhsNum
                    case "<": return lhsNum < rhsNum
                    case "=": return lhsNum == rhsNum
                    default: return false
                    }
                }
                let cmp = compare(value, .string(rhsRaw))
                switch prefix {
                case ">=": return cmp >= 0
                case "<=": return cmp <= 0
                case "<>": return cmp != 0
                case ">": return cmp > 0
                case "<": return cmp < 0
                case "=": return cmp == 0
                default: return false
                }
            }
        }
        if value == .empty { return critStr.isEmpty }
        if case .number(let a) = value, let b = criteria.numberValue {
            return a == b
        }
        return value.stringValue.lowercased() == critStr.lowercased()
    }

    private func compare(_ a: FormulaValue, _ b: FormulaValue) -> Int {
        if let na = a.numberValue, let nb = b.numberValue,
           !(a == .empty && b != .empty && { if case .string = b { return true }; return false }()),
           !(b == .empty && a != .empty && { if case .string = a { return true }; return false }()) {
            if na < nb { return -1 }
            if na > nb { return 1 }
            return 0
        }
        let sa = a.stringValue.lowercased()
        let sb = b.stringValue.lowercased()
        if sa < sb { return -1 }
        if sa > sb { return 1 }
        return 0
    }

    private func evalFunction(_ name: String, args: [Arg]) -> FormulaValue {
        switch name {
        case "SUM":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            return .number(nums.reduce(0, +))

        case "AVERAGE":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            guard !nums.isEmpty else { return .error("#DIV/0!") }
            return .number(nums.reduce(0, +) / Double(nums.count))

        case "MIN":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            return .number(nums.min() ?? 0)

        case "MAX":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            return .number(nums.max() ?? 0)

        case "MEDIAN":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            guard !nums.isEmpty else { return .error("#NUM!") }
            let sorted = nums.sorted()
            let mid = sorted.count / 2
            return .number(sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2.0 : sorted[mid])

        case "PRODUCT":
            let (nums, err) = numericValues(from: args)
            if let err { return err }
            return .number(nums.isEmpty ? 0 : nums.reduce(1, *))

        case "COUNT":
            var count = 0
            for arg in args {
                for v in arg.expanded(resolveCell) {
                    if case .number = v { count += 1 }
                }
            }
            return .number(Double(count))

        case "COUNTA":
            var count = 0
            for arg in args {
                for v in arg.expanded(resolveCell) where v != .empty {
                    if case .string(let s) = v, s.isEmpty { continue }
                    count += 1
                }
            }
            return .number(Double(count))

        case "COUNTBLANK":
            var count = 0
            for arg in args {
                for v in arg.expanded(resolveCell) {
                    if v == .empty || v == .string("") { count += 1 }
                }
            }
            return .number(Double(count))

        case "COUNTIF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let vals = args[0].expanded(resolveCell)
            let crit = scalar(args[1])
            return .number(Double(vals.filter { matchesCriteria($0, criteria: crit) }.count))

        case "SUMIF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let rangeVals = args[0].expanded(resolveCell)
            let crit = scalar(args[1])
            let sumVals = args.count >= 3 ? args[2].expanded(resolveCell) : rangeVals
            var total = 0.0
            for i in 0..<min(rangeVals.count, sumVals.count) {
                if matchesCriteria(rangeVals[i], criteria: crit), case .number(let n) = sumVals[i] {
                    total += n
                }
            }
            return .number(total)

        case "SUMIFS":
            guard args.count >= 3, (args.count - 1) % 2 == 0 else { return .error("#VALUE!") }
            let sumVals = args[0].expanded(resolveCell)
            var pairs: [([FormulaValue], FormulaValue)] = []
            var idx = 1
            while idx + 1 < args.count {
                pairs.append((args[idx].expanded(resolveCell), scalar(args[idx + 1])))
                idx += 2
            }
            var total = 0.0
            for i in 0..<sumVals.count {
                let ok = pairs.allSatisfy { (vals, crit) in
                    i < vals.count && matchesCriteria(vals[i], criteria: crit)
                }
                if ok, case .number(let n) = sumVals[i] {
                    total += n
                }
            }
            return .number(total)

        case "AVERAGEIF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let rangeVals = args[0].expanded(resolveCell)
            let crit = scalar(args[1])
            let avgVals = args.count >= 3 ? args[2].expanded(resolveCell) : rangeVals
            var total = 0.0
            var count = 0
            for i in 0..<min(rangeVals.count, avgVals.count) {
                if matchesCriteria(rangeVals[i], criteria: crit), case .number(let n) = avgVals[i] {
                    total += n
                    count += 1
                }
            }
            guard count > 0 else { return .error("#DIV/0!") }
            return .number(total / Double(count))

        case "IF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let cond = scalar(args[0])
            if cond.isError { return cond }
            guard let b = cond.boolValue else { return .error("#VALUE!") }
            if b { return scalar(args[1]) }
            return args.count >= 3 ? scalar(args[2]) : .bool(false)

        case "IFS":
            var idx = 0
            while idx + 1 < args.count {
                let cond = scalar(args[idx])
                if cond.isError { return cond }
                if cond.boolValue == true { return scalar(args[idx + 1]) }
                idx += 2
            }
            return .error("#N/A")

        case "IFERROR":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v = scalar(args[0])
            return v.isError ? scalar(args[1]) : v

        case "IFNA":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v = scalar(args[0])
            return v == .error("#N/A") ? scalar(args[1]) : v

        case "AND":
            for arg in args {
                for v in arg.expanded(resolveCell) {
                    if v.isError { return v }
                    if v.boolValue == false { return .bool(false) }
                }
            }
            return .bool(true)

        case "OR":
            for arg in args {
                for v in arg.expanded(resolveCell) {
                    if v.isError { return v }
                    if v.boolValue == true { return .bool(true) }
                }
            }
            return .bool(false)

        case "NOT":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let b = v.boolValue else { return .error("#VALUE!") }
            return .bool(!b)

        case "ABS":
            guard let first = args.first, let n = scalar(first).numberValue else { return .error("#VALUE!") }
            return .number(abs(n))

        case "ROUND":
            guard args.count >= 2, let n = scalar(args[0]).numberValue, let d = scalar(args[1]).numberValue else {
                return .error("#VALUE!")
            }
            let factor = pow(10.0, d)
            return .number((n * factor).rounded() / factor)

        case "ROUNDUP":
            guard args.count >= 2, let n = scalar(args[0]).numberValue, let d = scalar(args[1]).numberValue else {
                return .error("#VALUE!")
            }
            let factor = pow(10.0, d)
            return .number((n >= 0 ? ceil(n * factor) : floor(n * factor)) / factor)

        case "ROUNDDOWN":
            guard args.count >= 2, let n = scalar(args[0]).numberValue, let d = scalar(args[1]).numberValue else {
                return .error("#VALUE!")
            }
            let factor = pow(10.0, d)
            return .number(trunc(n * factor) / factor)

        case "INT":
            guard let first = args.first, let n = scalar(first).numberValue else { return .error("#VALUE!") }
            return .number(floor(n))

        case "MOD":
            guard args.count >= 2, let a = scalar(args[0]).numberValue, let b = scalar(args[1]).numberValue else {
                return .error("#VALUE!")
            }
            guard b != 0 else { return .error("#DIV/0!") }
            return .number(a - b * floor(a / b))

        case "POWER":
            guard args.count >= 2, let a = scalar(args[0]).numberValue, let b = scalar(args[1]).numberValue else {
                return .error("#VALUE!")
            }
            let res = pow(a, b)
            guard res.isFinite else { return .error("#NUM!") }
            return .number(res)

        case "SQRT":
            guard let first = args.first, let n = scalar(first).numberValue else { return .error("#VALUE!") }
            guard n >= 0 else { return .error("#NUM!") }
            return .number(sqrt(n))

        case "LEN":
            guard let first = args.first else { return .error("#VALUE!") }
            return .number(Double(scalar(first).stringValue.count))

        case "LEFT":
            guard let first = args.first else { return .error("#VALUE!") }
            let s = scalar(first).stringValue
            let count = args.count >= 2 ? max(0, Int(scalar(args[1]).numberValue ?? 1)) : 1
            return .string(String(s.prefix(count)))

        case "RIGHT":
            guard let first = args.first else { return .error("#VALUE!") }
            let s = scalar(first).stringValue
            let count = args.count >= 2 ? max(0, Int(scalar(args[1]).numberValue ?? 1)) : 1
            return .string(String(s.suffix(count)))

        case "MID":
            guard args.count >= 3,
                  let startNum = scalar(args[1]).numberValue,
                  let countNum = scalar(args[2]).numberValue else { return .error("#VALUE!") }
            let s = Array(scalar(args[0]).stringValue)
            let startIdx = max(0, Int(startNum) - 1)
            let len = max(0, Int(countNum))
            guard startIdx < s.count else { return .string("") }
            return .string(String(s[startIdx..<min(s.count, startIdx + len)]))

        case "TRIM":
            guard let first = args.first else { return .error("#VALUE!") }
            let parts = scalar(first).stringValue.split(whereSeparator: \.isWhitespace)
            return .string(parts.joined(separator: " "))

        case "UPPER":
            guard let first = args.first else { return .error("#VALUE!") }
            return .string(scalar(first).stringValue.uppercased())

        case "LOWER":
            guard let first = args.first else { return .error("#VALUE!") }
            return .string(scalar(first).stringValue.lowercased())

        case "CONCAT", "CONCATENATE":
            var buf = ""
            for arg in args {
                for v in arg.expanded(resolveCell) {
                    if v.isError { return v }
                    buf.append(v.stringValue)
                }
            }
            return .string(buf)

        case "VALUE":
            guard let first = args.first, let n = scalar(first).numberValue else { return .error("#VALUE!") }
            return .number(n)

        case "ISBLANK":
            guard let first = args.first else { return .bool(true) }
            return .bool(scalar(first) == .empty)

        case "ISNUMBER":
            guard let first = args.first else { return .bool(false) }
            if case .number = scalar(first) { return .bool(true) }
            return .bool(false)

        case "ISTEXT":
            guard let first = args.first else { return .bool(false) }
            if case .string = scalar(first) { return .bool(true) }
            return .bool(false)

        case "ISERROR":
            guard let first = args.first else { return .bool(false) }
            return .bool(scalar(first).isError)

        case "VLOOKUP":
            guard args.count >= 3,
                  case .range(let sheet, let start, let end) = args[1],
                  let colIdx = scalar(args[2]).numberValue.map(Int.init), colIdx >= 1 else {
                return .error("#VALUE!")
            }
            let needle = scalar(args[0])
            let approx = args.count >= 4 ? (scalar(args[3]).boolValue ?? true) : true
            let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
            let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
            guard c1 + colIdx - 1 <= c2 else { return .error("#REF!") }
            var bestRow: Int? = nil
            for r in r1...r2 {
                let v = resolveCell(sheet, CellCoordinate(col: c1, row: r))
                let cmp = compare(v, needle)
                if cmp == 0 {
                    return resolveCell(sheet, CellCoordinate(col: c1 + colIdx - 1, row: r))
                }
                if approx && cmp < 0 {
                    bestRow = r
                }
            }
            if let r = bestRow {
                return resolveCell(sheet, CellCoordinate(col: c1 + colIdx - 1, row: r))
            }
            return .error("#N/A")

        case "MATCH":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let needle = scalar(args[0])
            let vals = args[1].expanded(resolveCell)
            let matchType = args.count >= 3 ? Int(scalar(args[2]).numberValue ?? 1) : 1
            for (idx, v) in vals.enumerated() {
                if compare(v, needle) == 0 {
                    return .number(Double(idx + 1))
                }
            }
            if matchType == 1 {
                var best: Int? = nil
                for (idx, v) in vals.enumerated() where compare(v, needle) < 0 { best = idx + 1 }
                if let best { return .number(Double(best)) }
            }
            return .error("#N/A")

        case "INDEX":
            guard args.count >= 2, case .range(let sheet, let start, let end) = args[0] else {
                return .error("#VALUE!")
            }
            let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
            let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
            let rowOff = Int(scalar(args[1]).numberValue ?? 1)
            let colOff = args.count >= 3 ? Int(scalar(args[2]).numberValue ?? 1) : 1
            let rr = r1 + rowOff - 1
            let cc = c1 + colOff - 1
            guard rr >= r1 && rr <= r2 && cc >= c1 && cc <= c2 else { return .error("#REF!") }
            return resolveCell(sheet, CellCoordinate(col: cc, row: rr))

        case "CHOOSE":
            guard args.count >= 2, let idx = scalar(args[0]).numberValue.map(Int.init),
                  idx >= 1, idx < args.count else { return .error("#VALUE!") }
            return scalar(args[idx])

        case "TRUE": return .bool(true)
        case "FALSE": return .bool(false)
        case "PI": return .number(Double.pi)

        default:
            return .error("#NAME?")
        }
    }
}
