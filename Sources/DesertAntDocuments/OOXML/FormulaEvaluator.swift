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
        if tokens.contains(.lbrace) || tokens.contains(.rbrace) {
            return .error("#NAME?")
        }
        var pos = 0
        let val = parseComparison(tokens, &pos)
        if !val.isError && pos < tokens.count {
            // Range operator inside an arithmetic/array expression (e.g. =(A1:A5)*(B1:B5)) is
            // unsupported array syntax -> return #NAME? so Excel/Calc evaluates it without false #VALUE!.
            if tokens[pos] == .colon {
                return .error("#NAME?")
            }
            return .error("#VALUE!")
        }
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
        case lbrace
        case rbrace
        case comma
        case colon
        case bang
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
            if ch == "{" { out.append(.lbrace); i += 1; continue }
            if ch == "}" { out.append(.rbrace); i += 1; continue }
            if ch == "," { out.append(.comma); i += 1; continue }
            if ch == ":" { out.append(.colon); i += 1; continue }
            if ch == "!" { out.append(.bang); i += 1; continue }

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
            if p < t.count && t[p] == .colon {
                // Range inside parenthesized array expression (e.g. (A1:A5)*(B1:B5)) -> skip to matching ')'
                var parenDepth = 1
                while p < t.count && parenDepth > 0 {
                    if t[p] == .lparen { parenDepth += 1 }
                    else if t[p] == .rparen { parenDepth -= 1 }
                    p += 1
                }
                return .error("#NAME?")
            }
            if p < t.count && t[p] == .rparen { p += 1 }
            return val
        case .ident(let raw):
            p += 1
            if raw.hasPrefix("#") { return .error(raw.uppercased()) }
            if p < t.count && t[p] == .lparen {
                return parseFunctionCall(name: raw.uppercased(), tokens: t, pos: &p)
            }
            if p < t.count && t[p] == .colon {
                // Range expression in scalar position (e.g. A1:A5*2) -> unsupported array syntax
                p += 1
                if p < t.count { p += 1 }
                return .error("#NAME?")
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

        var shape: (rows: Int, cols: Int) {
            switch self {
            case .value: return (1, 1)
            case .range(_, let start, let end):
                let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
                let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
                let colCount = max(1, c2 - c1 + 1)
                let maxRows = max(1, 100_000 / colCount)
                let cappedR2 = min(r2, r1 + maxRows - 1)
                return (cappedR2 - r1 + 1, colCount)
            }
        }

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

    private static func safeInt(_ d: Double) -> Int? {
        guard d.isFinite, d >= Double(Int.min), d < Double(Int.max) else { return nil }
        return Int(d)
    }

    private func parseCriteriaPairs(
        args: [Arg],
        startIndex: Int,
        expectedShape: (rows: Int, cols: Int)?
    ) -> (pairs: [([FormulaValue], FormulaValue)], err: FormulaValue?) {
        var pairs: [([FormulaValue], FormulaValue)] = []
        var refShape = expectedShape
        var idx = startIndex
        while idx + 1 < args.count {
            let crit = scalar(args[idx + 1])
            if crit.isError { return ([], crit) }
            let shape = args[idx].shape
            if let expected = refShape, shape != expected {
                return ([], .error("#VALUE!"))
            }
            refShape = shape
            pairs.append((args[idx].expanded(resolveCell), crit))
            idx += 2
        }
        return (pairs, nil)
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
            if crit.isError { return crit }
            return .number(Double(vals.filter { matchesCriteria($0, criteria: crit) }.count))

        case "COUNTIFS":
            guard args.count >= 2, args.count % 2 == 0 else { return .error("#VALUE!") }
            let (pairs, err) = parseCriteriaPairs(args: args, startIndex: 0, expectedShape: nil)
            if let err { return err }
            let countRows = pairs.first?.0.count ?? 0
            var matched = 0
            for i in 0..<countRows {
                if pairs.allSatisfy({ matchesCriteria($0.0[i], criteria: $0.1) }) {
                    matched += 1
                }
            }
            return .number(Double(matched))

        case "SUMIF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let rangeVals = args[0].expanded(resolveCell)
            let crit = scalar(args[1])
            if crit.isError { return crit }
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
            let (pairs, err) = parseCriteriaPairs(args: args, startIndex: 1, expectedShape: args[0].shape)
            if let err { return err }
            var total = 0.0
            for i in 0..<sumVals.count {
                if pairs.allSatisfy({ matchesCriteria($0.0[i], criteria: $0.1) }),
                   case .number(let n) = sumVals[i] {
                    total += n
                }
            }
            return .number(total)

        case "AVERAGEIF":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let rangeVals = args[0].expanded(resolveCell)
            let crit = scalar(args[1])
            if crit.isError { return crit }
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

        case "AVERAGEIFS":
            guard args.count >= 3, (args.count - 1) % 2 == 0 else { return .error("#VALUE!") }
            let avgVals = args[0].expanded(resolveCell)
            let (pairs, err) = parseCriteriaPairs(args: args, startIndex: 1, expectedShape: args[0].shape)
            if let err { return err }
            var total = 0.0
            var count = 0
            for i in 0..<avgVals.count {
                if pairs.allSatisfy({ matchesCriteria($0.0[i], criteria: $0.1) }),
                   case .number(let n) = avgVals[i] {
                    total += n
                    count += 1
                }
            }
            guard count > 0 else { return .error("#DIV/0!") }
            return .number(total / Double(count))

        case "MAXIFS", "MINIFS":
            guard args.count >= 3, (args.count - 1) % 2 == 0 else { return .error("#VALUE!") }
            let targetVals = args[0].expanded(resolveCell)
            let (pairs, err) = parseCriteriaPairs(args: args, startIndex: 1, expectedShape: args[0].shape)
            if let err { return err }
            var matches: [Double] = []
            for i in 0..<targetVals.count {
                if pairs.allSatisfy({ matchesCriteria($0.0[i], criteria: $0.1) }),
                   case .number(let n) = targetVals[i] {
                    matches.append(n)
                }
            }
            guard !matches.isEmpty else { return .number(0) }
            return .number(name == "MAXIFS" ? (matches.max() ?? 0) : (matches.min() ?? 0))

        case "SUMPRODUCT":
            guard !args.isEmpty else { return .error("#VALUE!") }
            // Only evaluate pure range arguments natively; complex array expressions like
            // SUMPRODUCT((A1:A5="x")*(B1:B5)) fall through as #NAME? so Excel/LibreOffice handles them.
            guard args.allSatisfy({ if case .range = $0 { return true }; return false }) else {
                return .error("#NAME?")
            }
            let expectedShape = args[0].shape
            guard args.allSatisfy({ $0.shape == expectedShape }) else {
                return .error("#VALUE!")
            }
            let arrays = args.map { $0.expanded(resolveCell) }
            let expectedLen = arrays[0].count
            var total = 0.0
            for i in 0..<expectedLen {
                var prod = 1.0
                for arr in arrays {
                    let v = arr[i]
                    if v.isError { return v }
                    if case .number(let n) = v {
                        prod *= n
                    } else {
                        prod = 0.0
                    }
                }
                total += prod
            }
            return .number(total)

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
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let n = v.numberValue else { return .error("#VALUE!") }
            return .number(abs(n))

        case "ROUND":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            guard let n = v0.numberValue, let d = v1.numberValue else { return .error("#VALUE!") }
            let factor = pow(10.0, d)
            return .number((n * factor).rounded() / factor)

        case "ROUNDUP":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            guard let n = v0.numberValue, let d = v1.numberValue else { return .error("#VALUE!") }
            let factor = pow(10.0, d)
            return .number((n >= 0 ? ceil(n * factor) : floor(n * factor)) / factor)

        case "ROUNDDOWN":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            guard let n = v0.numberValue, let d = v1.numberValue else { return .error("#VALUE!") }
            let factor = pow(10.0, d)
            return .number(trunc(n * factor) / factor)

        case "INT":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let n = v.numberValue else { return .error("#VALUE!") }
            return .number(floor(n))

        case "MOD":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            guard let a = v0.numberValue, let b = v1.numberValue else { return .error("#VALUE!") }
            guard b != 0 else { return .error("#DIV/0!") }
            return .number(a - b * floor(a / b))

        case "POWER":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            guard let a = v0.numberValue, let b = v1.numberValue else { return .error("#VALUE!") }
            let res = pow(a, b)
            guard res.isFinite else { return .error("#NUM!") }
            return .number(res)

        case "SQRT":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let n = v.numberValue else { return .error("#VALUE!") }
            guard n >= 0 else { return .error("#NUM!") }
            return .number(sqrt(n))

        case "LEN":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            return .number(Double(v.stringValue.count))

        case "LEFT":
            guard let first = args.first else { return .error("#VALUE!") }
            let v0 = scalar(first)
            if v0.isError { return v0 }
            var count = 1
            if args.count >= 2 {
                let v1 = scalar(args[1])
                if v1.isError { return v1 }
                guard let n = v1.numberValue, let c = Self.safeInt(n), c >= 0 else { return .error("#VALUE!") }
                count = c
            }
            return .string(String(v0.stringValue.prefix(count)))

        case "RIGHT":
            guard let first = args.first else { return .error("#VALUE!") }
            let v0 = scalar(first)
            if v0.isError { return v0 }
            var count = 1
            if args.count >= 2 {
                let v1 = scalar(args[1])
                if v1.isError { return v1 }
                guard let n = v1.numberValue, let c = Self.safeInt(n), c >= 0 else { return .error("#VALUE!") }
                count = c
            }
            return .string(String(v0.stringValue.suffix(count)))

        case "MID":
            guard args.count >= 3 else { return .error("#VALUE!") }
            let v0 = scalar(args[0]), v1 = scalar(args[1]), v2 = scalar(args[2])
            if v0.isError { return v0 }
            if v1.isError { return v1 }
            if v2.isError { return v2 }
            guard let startNum = v1.numberValue, let countNum = v2.numberValue,
                  let startInt = Self.safeInt(startNum), let len = Self.safeInt(countNum),
                  startInt >= 1, len >= 0 else { return .error("#VALUE!") }
            let s = Array(v0.stringValue)
            let startIdx = startInt - 1
            guard startIdx < s.count else { return .string("") }
            let endIdx = startIdx + min(s.count - startIdx, len)
            return .string(String(s[startIdx..<endIdx]))

        case "FIND", "SEARCH":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let vNeedle = scalar(args[0]), vHay = scalar(args[1])
            if vNeedle.isError { return vNeedle }
            if vHay.isError { return vHay }
            if name == "SEARCH" && (vNeedle.stringValue.contains("*") || vNeedle.stringValue.contains("?") || vNeedle.stringValue.contains("~")) {
                return .error("#NAME?")
            }
            var startPos = 1
            if args.count >= 3 {
                let vStart = scalar(args[2])
                if vStart.isError { return vStart }
                guard let sn = vStart.numberValue, let sp = Self.safeInt(sn) else { return .error("#VALUE!") }
                startPos = sp
            }
            let hay = Array(name == "SEARCH" ? vHay.stringValue.lowercased() : vHay.stringValue)
            let needle = Array(name == "SEARCH" ? vNeedle.stringValue.lowercased() : vNeedle.stringValue)
            guard startPos >= 1, startPos - 1 <= hay.count else { return .error("#VALUE!") }
            if needle.isEmpty { return .number(Double(startPos)) }
            let limit = hay.count - needle.count
            if startPos - 1 <= limit {
                for i in (startPos - 1)...limit {
                    if Array(hay[i..<(i + needle.count)]) == needle {
                        return .number(Double(i + 1))
                    }
                }
            }
            return .error("#VALUE!")

        case "SUBSTITUTE":
            guard args.count >= 3 else { return .error("#VALUE!") }
            let vText = scalar(args[0]), vOld = scalar(args[1]), vNew = scalar(args[2])
            if vText.isError { return vText }
            if vOld.isError { return vOld }
            if vNew.isError { return vNew }
            let text = vText.stringValue, oldStr = vOld.stringValue, newStr = vNew.stringValue
            guard !oldStr.isEmpty else { return .string(text) }
            if args.count >= 4 {
                let vInst = scalar(args[3])
                if vInst.isError { return vInst }
                guard let instNum = vInst.numberValue, let targetIdx = Self.safeInt(instNum), targetIdx >= 1 else {
                    return .error("#VALUE!")
                }
                var count = 0
                var result = ""
                var cursor = text.startIndex
                while let range = text.range(of: oldStr, range: cursor..<text.endIndex) {
                    count += 1
                    result += text[cursor..<range.lowerBound]
                    if count == targetIdx {
                        result += newStr
                        result += text[range.upperBound...]
                        return .string(result)
                    } else {
                        result += text[range]
                        cursor = range.upperBound
                    }
                }
                result += text[cursor...]
                return .string(result)
            }
            return .string(text.replacingOccurrences(of: oldStr, with: newStr))

        case "REPLACE":
            guard args.count >= 4 else { return .error("#VALUE!") }
            let vOld = scalar(args[0]), vStart = scalar(args[1]), vCount = scalar(args[2]), vNew = scalar(args[3])
            if vOld.isError { return vOld }
            if vStart.isError { return vStart }
            if vCount.isError { return vCount }
            if vNew.isError { return vNew }
            guard let startNum = vStart.numberValue, let countNum = vCount.numberValue,
                  let startInt = Self.safeInt(startNum), let countInt = Self.safeInt(countNum),
                  startInt >= 1, countInt >= 0 else { return .error("#VALUE!") }
            let chars = Array(vOld.stringValue)
            let sIdx = min(chars.count, startInt - 1)
            let eIdx = sIdx + min(chars.count - sIdx, countInt)
            return .string(String(chars[..<sIdx]) + vNew.stringValue + String(chars[eIdx...]))

        case "TRIM":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            let parts = v.stringValue.split(whereSeparator: \.isWhitespace)
            return .string(parts.joined(separator: " "))

        case "UPPER":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            return .string(v.stringValue.uppercased())

        case "LOWER":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            return .string(v.stringValue.lowercased())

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
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let n = v.numberValue else { return .error("#VALUE!") }
            return .number(n)

        case "DATE":
            guard args.count >= 3 else { return .error("#VALUE!") }
            let vy = scalar(args[0]), vm = scalar(args[1]), vd = scalar(args[2])
            if vy.isError { return vy }
            if vm.isError { return vm }
            if vd.isError { return vd }
            guard let yRaw = vy.numberValue, let mRaw = vm.numberValue, let dRaw = vd.numberValue,
                  let yInt = Self.safeInt(yRaw), let mInt = Self.safeInt(mRaw), let dInt = Self.safeInt(dRaw) else {
                return .error("#VALUE!")
            }
            guard yInt >= 0 && yInt < 10_000 else { return .error("#NUM!") }
            let year = yInt < 1900 ? (1900 + yInt) : yInt
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let epoch = cal.date(from: DateComponents(year: 1899, month: 12, day: 30)),
                  let dt = cal.date(from: DateComponents(year: year, month: mInt, day: dInt)),
                  let jan1_1900 = cal.date(from: DateComponents(year: 1900, month: 1, day: 1)),
                  let mar1_1900 = cal.date(from: DateComponents(year: 1900, month: 3, day: 1)) else {
                return .error("#NUM!")
            }
            guard dt >= jan1_1900 else { return .error("#NUM!") }
            var days = Int(round(dt.timeIntervalSince(epoch) / 86400.0))
            // Account for Excel's 1900 leap-year bug (serial 1 = 1900-01-01, serial 60 = 1900-02-29, serial 61 = 1900-03-01).
            if dt < mar1_1900 { days -= 1 }
            return .number(Double(days))

        case "YEAR", "MONTH", "DAY":
            guard let first = args.first else { return .error("#VALUE!") }
            let v = scalar(first)
            if v.isError { return v }
            guard let serialRaw = v.numberValue, let serial = Self.safeInt(floor(serialRaw)), serial >= 0 else {
                return .error("#NUM!")
            }
            if serial == 0 {
                switch name {
                case "YEAR": return .number(1900)
                case "MONTH": return .number(1)
                default: return .number(0)
                }
            }
            if serial == 60 {
                switch name {
                case "YEAR": return .number(1900)
                case "MONTH": return .number(2)
                default: return .number(29)
                }
            }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0)!
            let adjustedDays = serial < 60 ? serial + 1 : serial
            guard let epoch = cal.date(from: DateComponents(year: 1899, month: 12, day: 30)),
                  let dt = cal.date(byAdding: .day, value: adjustedDays, to: epoch) else {
                return .error("#NUM!")
            }
            let comps = cal.dateComponents([.year, .month, .day], from: dt)
            switch name {
            case "YEAR": return .number(Double(comps.year ?? 1900))
            case "MONTH": return .number(Double(comps.month ?? 1))
            default: return .number(Double(comps.day ?? 1))
            }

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
            guard args.count >= 3 else { return .error("#VALUE!") }
            let needle = scalar(args[0])
            if needle.isError { return needle }
            let vCol = scalar(args[2])
            if vCol.isError { return vCol }
            guard case .range(let sheet, let start, let end) = args[1],
                  let colNum = vCol.numberValue, let colIdx = Self.safeInt(colNum), colIdx >= 1 else {
                return .error("#VALUE!")
            }
            var approx = true
            if args.count >= 4 {
                let vApprox = scalar(args[3])
                if vApprox.isError { return vApprox }
                guard let b = vApprox.boolValue else { return .error("#VALUE!") }
                approx = b
            }
            let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
            let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
            guard colIdx - 1 <= c2 - c1 else { return .error("#REF!") }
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
            if needle.isError { return needle }
            let vals = args[1].expanded(resolveCell)
            var matchType = 1
            if args.count >= 3 {
                let vType = scalar(args[2])
                if vType.isError { return vType }
                guard let n = vType.numberValue, let mt = Self.safeInt(n) else { return .error("#VALUE!") }
                matchType = mt
            }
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
            guard args.count >= 2 else { return .error("#VALUE!") }
            let vRow = scalar(args[1])
            if vRow.isError { return vRow }
            guard let rowNum = vRow.numberValue, let rowOff = Self.safeInt(rowNum) else { return .error("#VALUE!") }
            var colOff = 1
            if args.count >= 3 {
                let vCol = scalar(args[2])
                if vCol.isError { return vCol }
                guard let colNum = vCol.numberValue, let c = Self.safeInt(colNum) else { return .error("#VALUE!") }
                colOff = c
            }
            guard case .range(let sheet, let start, let end) = args[0] else {
                return .error("#VALUE!")
            }
            let r1 = min(start.row, end.row), r2 = max(start.row, end.row)
            let c1 = min(start.col, end.col), c2 = max(start.col, end.col)
            guard rowOff >= 1, colOff >= 1, rowOff - 1 <= r2 - r1, colOff - 1 <= c2 - c1 else {
                return .error("#REF!")
            }
            let rr = r1 + (rowOff - 1)
            let cc = c1 + (colOff - 1)
            return resolveCell(sheet, CellCoordinate(col: cc, row: rr))

        case "CHOOSE":
            guard args.count >= 2 else { return .error("#VALUE!") }
            let vIdx = scalar(args[0])
            if vIdx.isError { return vIdx }
            guard let idxNum = vIdx.numberValue, let idx = Self.safeInt(idxNum), idx >= 1, idx < args.count else {
                return .error("#VALUE!")
            }
            return scalar(args[idx])

        case "TRUE": return .bool(true)
        case "FALSE": return .bool(false)
        case "PI": return .number(Double.pi)

        default:
            return .error("#NAME?")
        }
    }
}
