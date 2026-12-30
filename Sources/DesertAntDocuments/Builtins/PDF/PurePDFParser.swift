import Foundation

/// Cross-platform pure-Swift PDF text extractor supporting:
/// - Uncompressed & FlateDecode streams
/// - PDF 1.5+ `/ObjStm` compressed object streams
/// - `/ToUnicode` CMap decoding (`beginbfchar` / `beginbfrange`, 1-byte and 2-byte CID hex/literal strings)
/// - `BT..ET` text operators (`Tf`, `Tj`, `TJ`, `'`, `"`, `T*`, `Td`, `TD`, `Tm`), octal escapes, and WinAnsi decoding
public enum PurePDFParser {
    private static let streamNeedle: [UInt8] = Array("stream".utf8)
    private static let endstreamNeedle: [UInt8] = Array("endstream".utf8)

    struct CMapTable {
        var singleByte: [UInt8: String] = [:]
        var doubleByte: [UInt16: String] = [:]

        var isEmpty: Bool { singleByte.isEmpty && doubleByte.isEmpty }

        mutating func merge(_ other: CMapTable) {
            for (k, v) in other.singleByte where singleByte[k] == nil { singleByte[k] = v }
            for (k, v) in other.doubleByte where doubleByte[k] == nil { doubleByte[k] = v }
        }
    }

    private static func findBytes(_ needle: [UInt8], in haystack: [UInt8], from start: Int) -> Int? {
        let m = needle.count
        let n = haystack.count
        guard m > 0, start >= 0, start + m <= n else { return nil }
        var i = start
        while i <= n - m {
            if haystack[i] == needle[0] {
                var ok = true
                for j in 1..<m where haystack[i + j] != needle[j] { ok = false; break }
                if ok { return i }
            }
            i += 1
        }
        return nil
    }

    private struct RawStreamObj {
        let objNum: Int?
        let header: String
        let decoded: Data
    }

    /// Estimates the number of `/Type /Page` objects in raw PDF bytes (works even for scanned image-only PDFs).
    public static func estimatePageCount(from data: Data) -> Int {
        let text = String(decoding: data, as: UTF8.self)
        var count = 0
        var searchStart = text.startIndex
        while let r = text.range(of: "/Type", range: searchStart..<text.endIndex) {
            searchStart = r.upperBound
            var cur = r.upperBound
            while cur < text.endIndex && text[cur].isWhitespace { cur = text.index(after: cur) }
            if text[cur...].hasPrefix("/Page") {
                let after = text.index(cur, offsetBy: 5, limitedBy: text.endIndex) ?? text.endIndex
                if after == text.endIndex || !text[after].isLetter {
                    count += 1
                }
            }
        }
        return max(1, count)
    }

    public static func extractPages(from data: Data) -> [String] {
        let bytes = [UInt8](data)
        var rawStreams: [RawStreamObj] = []
        var searchPos = 0

        // Pass 1: Collect all streams & decompress FlateDecode payloads.
        while let streamIdx = findBytes(streamNeedle, in: bytes, from: searchPos) {
            let afterKeyword = streamIdx + streamNeedle.count
            guard afterKeyword < bytes.count else { break }
            var dataStart = afterKeyword
            if bytes[dataStart] == 0x0D && dataStart + 1 < bytes.count && bytes[dataStart + 1] == 0x0A {
                dataStart += 2
            } else if bytes[dataStart] == 0x0A {
                dataStart += 1
            } else {
                searchPos = afterKeyword
                continue
            }

            guard let endIdx = findBytes(endstreamNeedle, in: bytes, from: dataStart) else { break }
            searchPos = endIdx + endstreamNeedle.count

            let headerStart = max(0, streamIdx - 640)
            let headerSnippet = String(decoding: bytes[headerStart..<streamIdx], as: UTF8.self)
            let objNum = parsePrecedingObjNum(in: headerSnippet)

            var endByte = endIdx
            while endByte > dataStart && (bytes[endByte - 1] == 0x0A || bytes[endByte - 1] == 0x0D) {
                endByte -= 1
            }
            guard endByte > dataStart else { continue }
            let rawStream = Data(bytes[dataStart..<endByte])

            // Skip image & embedded font program streams immediately for speed and safety.
            if headerSnippet.contains("/Subtype /Image") || headerSnippet.contains("/Subtype/Image") {
                continue
            }

            let decoded: Data
            if headerSnippet.contains("/FlateDecode") {
                decoded = (try? DeflateCodec.inflateZlib(rawStream, maxOutputBytes: 16 * 1024 * 1024)) ?? Data()
            } else {
                decoded = rawStream
            }
            guard !decoded.isEmpty else { continue }
            rawStreams.append(RawStreamObj(objNum: objNum, header: headerSnippet, decoded: decoded))
        }

        // Pass 2: Unpack PDF 1.5+ /ObjStm object streams and harvest all /ToUnicode CMaps.
        var cmapsByObj: [Int: CMapTable] = [:]
        var mergedCMap = CMapTable()
        var metadataChunks: [String] = [String(decoding: bytes, as: UTF8.self)]

        for s in rawStreams {
            if s.header.contains("/Type /ObjStm") || s.header.contains("/Type/ObjStm") {
                let text = String(bytes: s.decoded, encoding: .isoLatin1) ?? String(decoding: s.decoded, as: UTF8.self)
                metadataChunks.append(text)
                continue
            }
            if s.header.contains("/Type /XRef") || s.header.contains("/Type/XRef") {
                continue
            }
            let text = String(bytes: s.decoded, encoding: .isoLatin1) ?? String(decoding: s.decoded, as: UTF8.self)
            if text.contains("beginbfchar") || text.contains("beginbfrange") {
                let cmap = parseToUnicodeCMap(text)
                if !cmap.isEmpty {
                    if let num = s.objNum { cmapsByObj[num] = cmap }
                    mergedCMap.merge(cmap)
                }
            }
        }

        // Map font resource names (/F1, /TT0, /C2_0, etc.) -> font object -> /ToUnicode CMap object.
        let fontObjToCMap = buildFontObjectToCMapMap(chunks: metadataChunks, cmapsByObj: cmapsByObj)
        let fontNameToCMap = buildFontResourceNameToCMapMap(chunks: metadataChunks, fontObjToCMap: fontObjToCMap)

        // Pass 3: Walk the active /Pages tree when available so incremental updates
        // (extract_pages, delete_pages, merge) exclude orphaned/deleted page streams.
        var streamByObj: [Int: RawStreamObj] = [:]
        for s in rawStreams {
            if let objNum = s.objNum {
                streamByObj[objNum] = s
            }
        }
        let store = PurePDFEditor.unpackObjects(from: data)
        if let (_, activePageObjs) = PurePDFEditor.orderedPageObjNums(in: store), !activePageObjs.isEmpty {
            var treePages: [String] = []
            treePages.reserveCapacity(activePageObjs.count)
            var matchedAnyStream = false
            for pageNum in activePageObjs {
                guard let pageData = store.objects[pageNum],
                      let pageStr = String(bytes: pageData, encoding: .isoLatin1) else {
                    treePages.append("")
                    continue
                }
                let contentNums = PurePDFEditor.resolvePageContentStreamNums(pageStr: pageStr, store: store)
                var parts: [String] = []
                for cnum in contentNums {
                    guard let s = streamByObj[cnum] else { continue }
                    matchedAnyStream = true
                    let content = String(bytes: s.decoded, encoding: .isoLatin1) ?? String(decoding: s.decoded, as: UTF8.self)
                    if content.contains("beginbfchar") || content.contains("beginbfrange") { continue }
                    let extracted = extractTextOperators(from: content, fontCMaps: fontNameToCMap, fallbackCMap: mergedCMap)
                    if !extracted.isEmpty {
                        parts.append(extracted)
                    }
                }
                treePages.append(parts.joined(separator: "\n"))
            }
            if matchedAnyStream || rawStreams.isEmpty {
                return treePages
            }
        }

        // Fallback: Extract text from all content streams when no /Pages tree is resolvable.
        var pages: [String] = []
        for s in rawStreams {
            if s.header.contains("/Type /ObjStm") || s.header.contains("/Type/ObjStm")
                || s.header.contains("/Type /XRef") || s.header.contains("/Type/XRef") {
                continue
            }
            let content = String(bytes: s.decoded, encoding: .isoLatin1) ?? String(decoding: s.decoded, as: UTF8.self)
            if content.contains("beginbfchar") || content.contains("beginbfrange") { continue }
            let extracted = extractTextOperators(from: content, fontCMaps: fontNameToCMap, fallbackCMap: mergedCMap)
            if !extracted.isEmpty {
                pages.append(extracted)
            }
        }

        if pages.isEmpty {
            let estimated = estimatePageCount(from: data)
            return [String](repeating: "", count: min(estimated, 200))
        }
        return pages
    }

    // MARK: - Font & ToUnicode CMap Resolution

    private static func parsePrecedingObjNum(in snippet: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)\s+\d+\s+obj\b"#) else { return nil }
        let ns = snippet as NSString
        let matches = regex.matches(in: snippet, range: NSRange(location: 0, length: ns.length))
        guard let last = matches.last, last.numberOfRanges >= 2 else { return nil }
        return Int(ns.substring(with: last.range(at: 1)))
    }

    private static func buildFontObjectToCMapMap(chunks: [String], cmapsByObj: [Int: CMapTable]) -> [Int: CMapTable] {
        guard !cmapsByObj.isEmpty else { return [:] }
        var out: [Int: CMapTable] = [:]
        guard let objRegex = try? NSRegularExpression(pattern: #"(\d+)\s+\d+\s+obj\b(.*?)endobj"#, options: [.dotMatchesLineSeparators]),
              let tuRegex = try? NSRegularExpression(pattern: #"/ToUnicode\s+(\d+)\s+\d+\s+R"#) else {
            return out
        }
        for chunk in chunks {
            let ns = chunk as NSString
            // Fast check before running regex over large chunks
            guard chunk.contains("/ToUnicode") else { continue }
            for m in objRegex.matches(in: chunk, range: NSRange(location: 0, length: ns.length)) {
                guard m.numberOfRanges >= 3 else { continue }
                let body = ns.substring(with: m.range(at: 2))
                guard body.contains("/ToUnicode"),
                      let objNum = Int(ns.substring(with: m.range(at: 1))),
                      let tm = tuRegex.firstMatch(in: body, range: NSRange(location: 0, length: (body as NSString).length)),
                      let tuNum = Int((body as NSString).substring(with: tm.range(at: 1))),
                      let cmap = cmapsByObj[tuNum] else {
                    continue
                }
                out[objNum] = cmap
            }
        }
        return out
    }

    private static func buildFontResourceNameToCMapMap(chunks: [String], fontObjToCMap: [Int: CMapTable]) -> [String: CMapTable] {
        guard !fontObjToCMap.isEmpty else { return [:] }
        var out: [String: CMapTable] = [:]
        guard let refRegex = try? NSRegularExpression(pattern: #"/([A-Za-z0-9_+\-]+)\s+(\d+)\s+\d+\s+R"#) else {
            return out
        }
        for chunk in chunks {
            guard chunk.contains("/Font") else { continue }
            let ns = chunk as NSString
            for m in refRegex.matches(in: chunk, range: NSRange(location: 0, length: ns.length)) {
                guard m.numberOfRanges >= 3,
                      let objNum = Int(ns.substring(with: m.range(at: 2))),
                      let cmap = fontObjToCMap[objNum] else {
                    continue
                }
                let fontName = ns.substring(with: m.range(at: 1))
                out[fontName] = cmap
            }
        }
        return out
    }

    /// Parses PDF `/ToUnicode` CMap `beginbfchar` and `beginbfrange` sections into glyph lookup tables.
    static func parseToUnicodeCMap(_ text: String) -> CMapTable {
        var table = CMapTable()
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        enum Mode { case none, bfchar, bfrange }
        var mode: Mode = .none

        func hexTokens(in line: String) -> [String] {
            var tokens: [String] = []
            let chars = Array(line)
            var i = 0
            while i < chars.count {
                if chars[i] == "<" {
                    i += 1
                    var hex = ""
                    while i < chars.count && chars[i] != ">" {
                        if !chars[i].isWhitespace { hex.append(chars[i]) }
                        i += 1
                    }
                    if !hex.isEmpty { tokens.append(hex) }
                }
                i += 1
            }
            return tokens
        }

        func decodeUTF16Hex(_ hex: String) -> String {
            var h = hex
            if h.count % 2 == 1 { h = "0" + h }
            if h.count == 2, let b = UInt32(h, radix: 16), let sc = UnicodeScalar(b) {
                return String(sc)
            }
            let arr = Array(h)
            var units: [UInt16] = []
            for j in stride(from: 0, to: arr.count - 3, by: 4) {
                if let u = UInt16(String(arr[j...(j + 3)]), radix: 16) {
                    units.append(u)
                }
            }
            if !units.isEmpty {
                return String(decoding: units, as: UTF16.self)
            }
            if let v = UInt32(h, radix: 16), let sc = UnicodeScalar(v) {
                return String(sc)
            }
            return ""
        }

        func addMapping(srcHex: String, srcCode: UInt32, dst: String) {
            guard !dst.isEmpty else { return }
            if srcHex.count <= 2 && srcCode <= 0xFF {
                table.singleByte[UInt8(srcCode)] = dst
            } else if srcCode <= 0xFFFF {
                table.doubleByte[UInt16(srcCode)] = dst
            }
        }

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.contains("beginbfchar") { mode = .bfchar; continue }
            if line.contains("endbfchar") { mode = .none; continue }
            if line.contains("beginbfrange") { mode = .bfrange; continue }
            if line.contains("endbfrange") { mode = .none; continue }

            switch mode {
            case .none:
                break
            case .bfchar:
                let toks = hexTokens(in: line)
                var idx = 0
                while idx + 1 < toks.count {
                    let srcHex = toks[idx]
                    let dstHex = toks[idx + 1]
                    if let srcCode = UInt32(srcHex, radix: 16) {
                        addMapping(srcHex: srcHex, srcCode: srcCode, dst: decodeUTF16Hex(dstHex))
                    }
                    idx += 2
                }
            case .bfrange:
                let toks = hexTokens(in: line)
                guard toks.count >= 3,
                      let lo = UInt32(toks[0], radix: 16),
                      let hi = UInt32(toks[1], radix: 16),
                      hi >= lo, hi - lo <= 1024 else {
                    continue
                }
                if line.contains("[") {
                    for offset in 0...Int(hi - lo) {
                        let dstIdx = 2 + offset
                        guard dstIdx < toks.count else { break }
                        addMapping(srcHex: toks[0], srcCode: lo + UInt32(offset), dst: decodeUTF16Hex(toks[dstIdx]))
                    }
                } else {
                    let baseDstHex = toks[2]
                    if let baseDst = UInt32(baseDstHex, radix: 16), baseDstHex.count <= 4 {
                        for offset in 0...(hi - lo) {
                            if let sc = UnicodeScalar(baseDst + offset) {
                                addMapping(srcHex: toks[0], srcCode: lo + offset, dst: String(sc))
                            }
                        }
                    } else {
                        let baseStr = decodeUTF16Hex(baseDstHex)
                        addMapping(srcHex: toks[0], srcCode: lo, dst: baseStr)
                    }
                }
            }
        }
        return table
    }

    // MARK: - Content Stream Operator Scanner

    static func extractTextForRedaction(
        from stream: String,
        fontCMaps: [String: CMapTable] = [:],
        fallbackCMap: CMapTable
    ) -> String {
        extractTextOperators(from: stream, fontCMaps: fontCMaps, fallbackCMap: fallbackCMap)
    }

    private static func extractTextOperators(
        from stream: String,
        fontCMaps: [String: CMapTable],
        fallbackCMap: CMapTable
    ) -> String {
        guard stream.contains("BT") && (stream.contains("Tj") || stream.contains("TJ") || stream.contains("'")) else {
            return ""
        }
        let chars = Array(stream)
        let n = chars.count
        var i = 0
        var inBT = false
        var out: [String] = []
        var currentLine = ""
        var activeFont: String? = nil

        func activeCMap() -> CMapTable {
            if let f = activeFont, let exact = fontCMaps[f] { return exact }
            return fallbackCMap
        }

        func decodeBytesWithCMap(_ rawBytes: [UInt8], preferTwoByte: Bool) -> String {
            let cmap = activeCMap()
            if !cmap.isEmpty {
                // If 2-byte CMap entries exist and byte count is even (typical CIDFont hex strings), decode pairs first.
                if (preferTwoByte || !cmap.doubleByte.isEmpty) && rawBytes.count >= 2 && rawBytes.count % 2 == 0 {
                    var mapped = ""
                    var hits = 0
                    for j in stride(from: 0, to: rawBytes.count, by: 2) {
                        let code = (UInt16(rawBytes[j]) << 8) | UInt16(rawBytes[j + 1])
                        if let s = cmap.doubleByte[code] {
                            mapped.append(s)
                            hits += 1
                        }
                    }
                    if hits > 0 && hits * 2 >= (rawBytes.count / 2) {
                        return mapped
                    }
                }
                if !cmap.singleByte.isEmpty {
                    var mapped = ""
                    var hits = 0
                    for b in rawBytes {
                        if let s = cmap.singleByte[b] {
                            mapped.append(s)
                            hits += 1
                        } else {
                            mapped.append(decodeWinAnsiByte(b))
                        }
                    }
                    if hits > 0 { return mapped }
                }
            }
            if rawBytes.count >= 2 && rawBytes[0] == 0xFE && rawBytes[1] == 0xFF {
                var u16: [UInt16] = []
                for j in stride(from: 2, to: rawBytes.count - 1, by: 2) {
                    u16.append((UInt16(rawBytes[j]) << 8) | UInt16(rawBytes[j + 1]))
                }
                return String(decoding: u16, as: UTF16.self)
            }
            return rawBytes.map { decodeWinAnsiByte($0) }.joined()
        }

        func readParenString() -> String {
            i += 1 // skip '('
            var depth = 1
            var rawBytes: [UInt8] = []
            while i < n && depth > 0 {
                let c = chars[i]
                if c == "\\" && i + 1 < n {
                    let next = chars[i + 1]
                    if next == "\n" || next == "\r" {
                        i += (next == "\r" && i + 2 < n && chars[i + 2] == "\n") ? 3 : 2
                        continue
                    }
                    if next >= "0" && next <= "7" {
                        var oct = String(next)
                        var k = i + 2
                        while k < n && oct.count < 3 && chars[k] >= "0" && chars[k] <= "7" {
                            oct.append(chars[k]); k += 1
                        }
                        if let val = UInt8(oct, radix: 8) { rawBytes.append(val) }
                        i = k
                        continue
                    }
                    switch next {
                    case "n": rawBytes.append(0x0A)
                    case "r": rawBytes.append(0x0D)
                    case "t": rawBytes.append(0x09)
                    case "b": rawBytes.append(0x08)
                    case "f": rawBytes.append(0x0C)
                    default:
                        if let b = next.asciiValue { rawBytes.append(b) }
                    }
                    i += 2
                    continue
                }
                if c == "(" { depth += 1; rawBytes.append(0x28) }
                else if c == ")" {
                    depth -= 1
                    if depth > 0 { rawBytes.append(0x29) }
                } else if let scalar = c.unicodeScalars.first, scalar.value <= 0xFF {
                    rawBytes.append(UInt8(scalar.value))
                } else {
                    rawBytes.append(contentsOf: String(c).utf8)
                }
                i += 1
            }
            return decodeBytesWithCMap(rawBytes, preferTwoByte: false)
        }

        func readHexString() -> String {
            i += 1 // skip '<'
            var hex = ""
            while i < n && chars[i] != ">" {
                if !chars[i].isWhitespace { hex.append(chars[i]) }
                i += 1
            }
            if i < n && chars[i] == ">" { i += 1 }
            if hex.count % 2 == 1 { hex.append("0") }
            var rawBytes: [UInt8] = []
            let hChars = Array(hex)
            for j in stride(from: 0, to: hChars.count, by: 2) {
                if let b = UInt8(String(hChars[j...(j + 1)]), radix: 16) {
                    rawBytes.append(b)
                }
            }
            return decodeBytesWithCMap(rawBytes, preferTwoByte: true)
        }

        while i < n {
            if !inBT {
                if chars[i] == "B" && i + 1 < n && chars[i + 1] == "T"
                    && (i == 0 || chars[i - 1].isWhitespace)
                    && (i + 2 >= n || chars[i + 2].isWhitespace) {
                    inBT = true
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            if chars[i] == "E" && i + 1 < n && chars[i + 1] == "T"
                && (i == 0 || chars[i - 1].isWhitespace)
                && (i + 2 >= n || chars[i + 2].isWhitespace) {
                if !currentLine.trimmingCharacters(in: .whitespaces).isEmpty {
                    out.append(currentLine)
                    currentLine = ""
                }
                inBT = false
                i += 2
                continue
            }
            // Track active font switch: `/FontName <size> Tf`
            if chars[i] == "/" {
                let start = i + 1
                var k = start
                while k < n && !chars[k].isWhitespace && chars[k] != "/" && chars[k] != "[" && chars[k] != "(" && chars[k] != "<" {
                    k += 1
                }
                let candidate = String(chars[start..<k])
                var p = k
                while p < n && chars[p].isWhitespace { p += 1 }
                while p < n && (chars[p].isNumber || chars[p] == "." || chars[p] == "-") { p += 1 }
                while p < n && chars[p].isWhitespace { p += 1 }
                if p + 1 < n && chars[p] == "T" && chars[p + 1] == "f" {
                    activeFont = candidate
                    i = p + 2
                    continue
                }
                i = k
                continue
            }
            if chars[i] == "(" {
                currentLine.append(readParenString())
            } else if chars[i] == "<" && (i + 1 < n && chars[i + 1] != "<") {
                currentLine.append(readHexString())
            } else if chars[i] == "-" && i + 1 < n && chars[i + 1].isNumber {
                let start = i
                i += 1
                while i < n && (chars[i].isNumber || chars[i] == ".") { i += 1 }
                if let val = Double(String(chars[start..<i])), val <= -120, !currentLine.isEmpty, !currentLine.hasSuffix(" ") {
                    currentLine.append(" ")
                }
            } else if chars[i] == "T" && i + 1 < n && (chars[i + 1] == "*" || chars[i + 1] == "d" || chars[i + 1] == "D" || chars[i + 1] == "m") {
                if !currentLine.trimmingCharacters(in: .whitespaces).isEmpty {
                    out.append(currentLine)
                    currentLine = ""
                }
                i += 2
            } else {
                i += 1
            }
        }
        if !currentLine.trimmingCharacters(in: .whitespaces).isEmpty {
            out.append(currentLine)
        }
        return out.joined(separator: "\n")
    }

    private static func decodeWinAnsiByte(_ b: UInt8) -> String {
        switch b {
        case 0x80: return "\u{20AC}" // Euro
        case 0x85: return "\u{2026}"
        case 0x91: return "\u{2018}"
        case 0x92: return "\u{2019}"
        case 0x93: return "\u{201C}"
        case 0x94: return "\u{201D}"
        case 0x95: return "\u{2022}"
        case 0x96: return "\u{2013}"
        case 0x97: return "\u{2014}"
        case 0x99: return "\u{2122}"
        default:
            if let sc = UnicodeScalar(UInt32(b)) { return String(sc) }
            return ""
        }
    }
}
