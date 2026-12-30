import Foundation

/// Cross-platform pure-Swift PDF object store, AcroForm inspector, and incremental-update editor.
///
/// Supports PDF 1.4 classic `xref` tables AND PDF 1.5+ `/Type /XRef` cross-reference streams
/// with `/Type /ObjStm` compressed object streams, enabling native zero-dependency PDF editing
/// (`fill_form`, `rotate_pages`, `extract_pages`, `delete_pages`, `redact_text`) on Linux,
/// Windows, and macOS alike.
public enum PurePDFEditor {
    public struct FormField: Sendable, Equatable {
        public let objNum: Int
        public let name: String
        public let fieldType: String // "Tx", "Btn", "Ch", "Sig", or ""
        public let value: String
        public let kidObjNums: [Int]
    }

    struct ObjectStore {
        var objects: [Int: Data] = [:]
        var maxObjNum: Int = 0
        var lastStartXRef: Int = 0
        var isXRefStream: Bool = false
        var rootRef: String? = nil
        var infoRef: String? = nil
        var idArray: String? = nil
    }

    // MARK: - Object Unpacking (Top-Level + Incremental Updates + /ObjStm)

    static func unpackObjects(from data: Data) -> ObjectStore {
        let bytes = [UInt8](data)
        let latin = String(bytes: bytes, encoding: .isoLatin1) ?? String(decoding: bytes, as: UTF8.self)
        var store = ObjectStore()

        // Locate last startxref offset
        if let sxRange = latin.range(of: "startxref", options: .backwards) {
            let tail = latin[sxRange.upperBound...]
            let numStr = tail.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(while: { $0.isNumber })
            if let off = Int(numStr) {
                store.lastStartXRef = off
            }
        }

        // Scan top-level objects in file order so later incremental updates override earlier ones.
        let ns = latin as NSString
        guard let objRegex = try? NSRegularExpression(
            pattern: #"(?:^|[\r\n])(\d+)\s+(\d+)\s+obj\b"#,
            options: []
        ) else {
            return store
        }
        let matches = objRegex.matches(in: latin, range: NSRange(location: 0, length: ns.length))
        var objStmNums: [Int] = []

        for idx in 0..<matches.count {
            let m = matches[idx]
            guard m.numberOfRanges >= 2,
                  let objNum = Int(ns.substring(with: m.range(at: 1))) else { continue }
            let bodyStart = m.range.location + m.range.length
            let searchEnd = (idx + 1 < matches.count) ? matches[idx + 1].range.location : ns.length
            guard bodyStart < searchEnd else { continue }
            let window = ns.substring(with: NSRange(location: bodyStart, length: searchEnd - bodyStart))
            guard let endRange = window.range(of: "endobj", options: .backwards) else { continue }
            let bodyStr = String(window[..<endRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let bodyData = bodyStr.data(using: .isoLatin1) else { continue }

            store.objects[objNum] = bodyData
            if objNum > store.maxObjNum { store.maxObjNum = objNum }

            if bodyStr.contains("/Type/ObjStm") || bodyStr.contains("/Type /ObjStm") {
                objStmNums.append(objNum)
            }
            if bodyStr.contains("/Type/XRef") || bodyStr.contains("/Type /XRef") {
                store.isXRefStream = true
                if let r = firstCapture(#"/Root\s+(\d+\s+\d+\s+R)"#, in: bodyStr) { store.rootRef = r }
                if let inf = firstCapture(#"/Info\s+(\d+\s+\d+\s+R)"#, in: bodyStr) { store.infoRef = inf }
                if let idv = firstCapture(#"/ID\s*(\[[^\]]*\])"#, in: bodyStr) { store.idArray = idv }
            }
        }

        // Scan ALL classic trailer blocks (linearized PDFs put /Root in the first trailer, not the EOF trailer).
        var trSearch = latin.startIndex
        while let trRange = latin.range(of: "trailer", range: trSearch..<latin.endIndex) {
            trSearch = trRange.upperBound
            let trEnd = latin.index(trRange.upperBound, offsetBy: 600, limitedBy: latin.endIndex) ?? latin.endIndex
            let trSlice = String(latin[trRange.upperBound..<trEnd])
            if store.rootRef == nil, let r = firstCapture(#"/Root\s+(\d+\s+\d+\s+R)"#, in: trSlice) {
                store.rootRef = r
            }
            if store.infoRef == nil, let inf = firstCapture(#"/Info\s+(\d+\s+\d+\s+R)"#, in: trSlice) {
                store.infoRef = inf
            }
            if store.idArray == nil, let idv = firstCapture(#"/ID\s*(\[[^\]]*\])"#, in: trSlice) {
                store.idArray = idv
            }
        }
        // Ultimate fallback: locate /Type /Catalog object directly if trailer omitted /Root.
        if store.rootRef == nil {
            for (num, body) in store.objects {
                if let s = String(bytes: body, encoding: .isoLatin1),
                   s.contains("/Type/Catalog") || s.contains("/Type /Catalog") {
                    store.rootRef = "\(num) 0 R"
                    break
                }
            }
        }

        // Check whether lastStartXRef points directly at an XRef stream object or classic xref table.
        if store.lastStartXRef > 0 && store.lastStartXRef < bytes.count {
            let sliceEnd = min(bytes.count, store.lastStartXRef + 40)
            let head = String(bytes: bytes[store.lastStartXRef..<sliceEnd], encoding: .isoLatin1) ?? ""
            if head.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("xref") {
                store.isXRefStream = false
            } else if head.contains("obj") {
                store.isXRefStream = true
            }
        }

        // Unpack /ObjStm compressed object streams (only fill entries not already overridden at top-level later).
        // Because we collected top-level objects in file order, we unpack ObjStms first into a temp dict
        // and then let any top-level object with a higher file position win.
        var compressedObjs: [Int: Data] = [:]
        for stmNum in objStmNums {
            guard let stmData = store.objects[stmNum],
                  let stmStr = String(bytes: stmData, encoding: .isoLatin1),
                  let nStr = firstCapture(#"/N\s+(\d+)"#, in: stmStr), let n = Int(nStr),
                  let fStr = firstCapture(#"/First\s+(\d+)"#, in: stmStr), let first = Int(fStr),
                  let payload = extractStreamPayload(from: stmData) else {
                continue
            }
            let raw: Data
            if stmStr.contains("/FlateDecode") {
                guard let inflated = try? DeflateCodec.inflateZlib(payload, maxOutputBytes: 16 * 1024 * 1024) else {
                    continue
                }
                raw = inflated
            } else {
                raw = payload
            }
            guard first <= raw.count else { continue }
            let headerStr = String(bytes: raw[0..<first], encoding: .isoLatin1) ?? ""
            let nums = headerStr.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
            guard nums.count >= n * 2 else { continue }
            var pairs: [(Int, Int)] = []
            pairs.reserveCapacity(n)
            for i in 0..<n {
                pairs.append((nums[2 * i], nums[2 * i + 1]))
            }
            for i in 0..<pairs.count {
                let (onum, off) = pairs[i]
                let start = first + off
                let end = (i + 1 < pairs.count) ? (first + pairs[i + 1].1) : raw.count
                guard start >= first, end >= start, end <= raw.count else { continue }
                let objSlice = Data(raw[start..<end])
                compressedObjs[onum] = objSlice
                if onum > store.maxObjNum { store.maxObjNum = onum }
            }
        }

        // Merge: any top-level object overrides compressed ObjStm copy (critical for incremental updates!).
        for (onum, slice) in compressedObjs where store.objects[onum] == nil {
            store.objects[onum] = slice
        }

        return store
    }

    // MARK: - AcroForm Inspection

    public static func extractFormFields(from data: Data) -> [FormField] {
        let store = unpackObjects(from: data)
        return extractFormFields(from: store)
    }

    static func extractFormFields(from store: ObjectStore) -> [FormField] {
        var results: [FormField] = []
        for objNum in store.objects.keys.sorted() {
            guard let bodyData = store.objects[objNum],
                  let body = String(bytes: bodyData, encoding: .isoLatin1) else { continue }
            guard body.contains("/T(") || body.contains("/T (") || body.contains("/T<") || body.contains("/T <") else {
                continue
            }
            // Must be a field or widget annotation
            let hasFT = body.contains("/FT/") || body.contains("/FT /")
            let isWidget = body.contains("/Subtype/Widget") || body.contains("/Subtype /Widget")
            guard hasFT || isWidget else { continue }

            guard let rawName = parsePDFStringValue(afterKey: "/T", in: body), !rawName.isEmpty else {
                continue
            }
            let ft = parsePDFNameValue(afterKey: "/FT", in: body) ?? inheritedFieldType(for: body, store: store) ?? ""
            let val = parseFieldValue(in: body, fieldType: ft, store: store)
            let kids = parseRefArray(afterKey: "/Kids", in: body)

            results.append(FormField(
                objNum: objNum,
                name: rawName,
                fieldType: ft,
                value: val,
                kidObjNums: kids
            ))
        }
        return results
    }

    private static func inheritedFieldType(for body: String, store: ObjectStore) -> String? {
        guard let parentRef = firstCapture(#"/Parent\s+(\d+)\s+\d+\s+R"#, in: body),
              let pNum = Int(parentRef),
              let pData = store.objects[pNum],
              let pBody = String(bytes: pData, encoding: .isoLatin1) else {
            return nil
        }
        return parsePDFNameValue(afterKey: "/FT", in: pBody)
    }

    private static func parseFieldValue(in body: String, fieldType: String, store: ObjectStore) -> String {
        if let strVal = parsePDFStringValue(afterKey: "/V", in: body) {
            return strVal
        }
        if let nameVal = parsePDFNameValue(afterKey: "/V", in: body) {
            return nameVal
        }
        if fieldType == "Btn" {
            if let asVal = parsePDFNameValue(afterKey: "/AS", in: body) {
                return asVal
            }
            for kid in parseRefArray(afterKey: "/Kids", in: body) {
                if let kd = store.objects[kid], let kb = String(bytes: kd, encoding: .isoLatin1),
                   let asVal = parsePDFNameValue(afterKey: "/AS", in: kb), asVal != "Off" {
                    return asVal
                }
            }
        }
        return ""
    }

    // MARK: - AcroForm Fill (Incremental Update)

    public struct FillFormResult: Sendable {
        public let data: Data
        public let filledCount: Int
        public let matchedKeys: Set<String>
        public let availableFieldNames: [String]
        public let remainingUnfilledTextFields: [String]
    }

    public static func fillForm(
        data: Data,
        fields: [String: DocumentJSONValue]
    ) throws -> (data: Data, filledCount: Int) {
        let res = try fillFormDetailed(data: data, fields: fields)
        if res.availableFieldNames.isEmpty {
            throw DocumentError("PDF contains no AcroForm fields.")
        }
        return (res.data, res.filledCount)
    }

    /// Fills AcroForm fields in a single object-unpack pass and reports exact matched keys,
    /// available field names, and remaining unfilled text fields.
    public static func fillFormDetailed(
        data: Data,
        fields: [String: DocumentJSONValue]
    ) throws -> FillFormResult {
        let store = unpackObjects(from: data)
        let existing = extractFormFields(from: store)
        var seenAvail: Set<String> = []
        let availableFieldNames = existing.map(\.name).filter { seenAvail.insert($0).inserted }
        guard !existing.isEmpty else {
            return FillFormResult(
                data: data,
                filledCount: 0,
                matchedKeys: [],
                availableFieldNames: [],
                remainingUnfilledTextFields: []
            )
        }

        // Build exact & trimmed case-insensitive lookup maps
        var byExact: [String: FormField] = [:]
        var byLower: [String: [FormField]] = [:]
        for f in existing {
            byExact[f.name] = f
            byLower[f.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), default: []].append(f)
        }

        var updatedObjects: [Int: Data] = [:]
        var filled = 0
        var matchedKeys: Set<String> = []
        var filledTextObjNums: Set<Int> = []

        for (reqName, rawVal) in fields {
            let matchedField: FormField?
            if let exact = byExact[reqName] {
                matchedField = exact
            } else {
                let key = reqName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let cands = byLower[key] ?? []
                matchedField = cands.count == 1 ? cands[0] : nil
            }
            guard let field = matchedField,
                  let origData = store.objects[field.objNum],
                  var dictStr = String(bytes: origData, encoding: .isoLatin1) else {
                continue
            }

            if field.fieldType == "Btn" {
                let isOn = rawVal.boolValue
                    ?? ["true", "1", "yes", "on"].contains((rawVal.stringValue ?? "").lowercased())
                let onState = detectButtonOnState(field: field, store: store)
                let chosenState = isOn ? onState : "Off"
                dictStr = setOrReplaceDictEntry(dictStr, key: "/V", value: "/\(chosenState)")
                if dictStr.contains("/Subtype/Widget") || dictStr.contains("/Subtype /Widget") {
                    dictStr = setOrReplaceDictEntry(dictStr, key: "/AS", value: "/\(chosenState)")
                }
                if let d = dictStr.data(using: .isoLatin1) {
                    updatedObjects[field.objNum] = d
                }
                for kidNum in field.kidObjNums {
                    guard let kd = updatedObjects[kidNum] ?? store.objects[kidNum],
                          var kStr = String(bytes: kd, encoding: .isoLatin1) else { continue }
                    kStr = setOrReplaceDictEntry(kStr, key: "/AS", value: "/\(chosenState)")
                    if let d = kStr.data(using: .isoLatin1) {
                        updatedObjects[kidNum] = d
                    }
                }
                filled += 1
                matchedKeys.insert(reqName)
            } else if let strVal = rawVal.stringValue ?? rawVal.intValue.map({ "\($0)" }) ?? rawVal.doubleValue.map({ "\($0)" }) {
                let encoded = encodePDFString(strVal)
                dictStr = setOrReplaceDictEntry(dictStr, key: "/V", value: encoded)
                dictStr = removeDictEntry(dictStr, key: "/AP")
                if let d = dictStr.data(using: .isoLatin1) {
                    updatedObjects[field.objNum] = d
                }
                for kidNum in field.kidObjNums {
                    guard let kd = updatedObjects[kidNum] ?? store.objects[kidNum],
                          var kStr = String(bytes: kd, encoding: .isoLatin1) else { continue }
                    kStr = removeDictEntry(kStr, key: "/AP")
                    if let d = kStr.data(using: .isoLatin1) {
                        updatedObjects[kidNum] = d
                    }
                }
                filled += 1
                matchedKeys.insert(reqName)
                if !strVal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    filledTextObjNums.insert(field.objNum)
                }
            }
        }

        // Set /NeedAppearances true on /AcroForm so viewers & Poppler render updated values
        if filled > 0, let rootRef = store.rootRef,
           let rootNum = parseFirstInt(in: rootRef),
           let rootData = store.objects[rootNum],
           let rootStr = String(bytes: rootData, encoding: .isoLatin1),
           let afRef = firstCapture(#"/AcroForm\s+(\d+)\s+\d+\s+R"#, in: rootStr),
           let afNum = Int(afRef),
           let afData = store.objects[afNum],
           var afStr = String(bytes: afData, encoding: .isoLatin1) {
            afStr = setOrReplaceDictEntry(afStr, key: "/NeedAppearances", value: "true")
            if let d = afStr.data(using: .isoLatin1) {
                updatedObjects[afNum] = d
            }
        }

        let fieldObjNums = Set(existing.map(\.objNum))
        var seenRem: Set<String> = []
        let remainingUnfilled = existing
            .filter { f in
                f.fieldType == "Tx"
                    && !filledTextObjNums.contains(f.objNum)
                    && f.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !f.kidObjNums.contains(where: { fieldObjNums.contains($0) })
            }
            .map(\.name)
            .filter { seenRem.insert($0).inserted }

        guard !updatedObjects.isEmpty else {
            return FillFormResult(
                data: data,
                filledCount: 0,
                matchedKeys: matchedKeys,
                availableFieldNames: availableFieldNames,
                remainingUnfilledTextFields: remainingUnfilled
            )
        }
        let outData = try appendIncrementalUpdate(to: data, store: store, updatedObjects: updatedObjects)
        return FillFormResult(
            data: outData,
            filledCount: filled,
            matchedKeys: matchedKeys,
            availableFieldNames: availableFieldNames,
            remainingUnfilledTextFields: remainingUnfilled
        )
    }

    private static func detectButtonOnState(field: FormField, store: ObjectStore) -> String {
        let targets = [field.objNum] + field.kidObjNums
        for num in targets {
            guard let d = store.objects[num], let s = String(bytes: d, encoding: .isoLatin1) else { continue }
            // Look for /AP << /N << /Yes 12 0 R /Off 13 0 R >> >>
            if let nDict = extractSubDict(afterKey: "/N", in: s) {
                let names = allMatches(#"/([A-Za-z0-9_#\-\.]+)\s+\d+\s+\d+\s+R"#, in: nDict)
                for candidate in names where candidate != "Off" {
                    return candidate
                }
            }
        }
        return "Yes"
    }

    // MARK: - Page Tree Operations (rotate_pages, extract_pages, delete_pages)

    static func orderedPageObjNums(in store: ObjectStore) -> (pagesRootNum: Int, pages: [Int])? {
        guard let rootRef = store.rootRef,
              let rootNum = parseFirstInt(in: rootRef),
              let rootData = store.objects[rootNum],
              let rootStr = String(bytes: rootData, encoding: .isoLatin1),
              let pagesRef = firstCapture(#"/Pages\s+(\d+)\s+\d+\s+R"#, in: rootStr),
              let pagesRootNum = Int(pagesRef) else {
            return nil
        }
        var pages: [Int] = []
        var visited: Set<Int> = []
        func walk(_ nodeNum: Int) {
            guard visited.insert(nodeNum).inserted,
                  let d = store.objects[nodeNum],
                  let s = String(bytes: d, encoding: .isoLatin1) else { return }
            let isPagesNode = s.contains("/Type/Pages") || s.contains("/Type /Pages")
            if isPagesNode {
                for kid in parseRefArray(afterKey: "/Kids", in: s) {
                    walk(kid)
                }
            } else if s.contains("/Type/Page") || s.contains("/Type /Page") {
                pages.append(nodeNum)
            }
        }
        walk(pagesRootNum)
        return (pagesRootNum, pages)
    }

    public static func rotatePages(data: Data, pages: [Int], degrees: Int) throws -> Data {
        guard degrees % 90 == 0 else {
            throw DocumentError("PDF page rotation must be a multiple of 90 degrees (got \(degrees)).")
        }
        let store = unpackObjects(from: data)
        guard let (_, pageObjs) = orderedPageObjNums(in: store), !pageObjs.isEmpty else {
            throw DocumentError("Could not resolve PDF page tree.")
        }
        var updated: [Int: Data] = [:]
        for p in pages where p >= 1 && p <= pageObjs.count {
            let objNum = pageObjs[p - 1]
            guard let d = store.objects[objNum], var s = String(bytes: d, encoding: .isoLatin1) else { continue }
            let cur = firstCapture(#"/Rotate\s+(-?\d+)"#, in: s).flatMap(Int.init) ?? 0
            let next = (((cur + degrees) % 360) + 360) % 360
            s = setOrReplaceDictEntry(s, key: "/Rotate", value: String(next))
            if let nd = s.data(using: .isoLatin1) { updated[objNum] = nd }
        }
        guard !updated.isEmpty else { return data }
        return try appendIncrementalUpdate(to: data, store: store, updatedObjects: updated)
    }

    public static func extractPages(data: Data, pages: [Int]) throws -> Data {
        let store = unpackObjects(from: data)
        guard let (pagesRootNum, pageObjs) = orderedPageObjNums(in: store), !pageObjs.isEmpty else {
            throw DocumentError("Could not resolve PDF page tree.")
        }
        let kept = pages.compactMap { p -> Int? in
            guard p >= 1 && p <= pageObjs.count else { return nil }
            return pageObjs[p - 1]
        }
        guard !kept.isEmpty else {
            throw DocumentError("No valid page numbers in \(pages) (document has \(pageObjs.count) pages).")
        }
        return try rewritePageTree(data: data, store: store, pagesRootNum: pagesRootNum, keptPageObjs: kept)
    }

    public static func deletePages(data: Data, pages: [Int]) throws -> Data {
        let store = unpackObjects(from: data)
        guard let (pagesRootNum, pageObjs) = orderedPageObjNums(in: store), !pageObjs.isEmpty else {
            throw DocumentError("Could not resolve PDF page tree.")
        }
        let dropSet = Set(pages)
        var kept: [Int] = []
        for (idx, objNum) in pageObjs.enumerated() where !dropSet.contains(idx + 1) {
            kept.append(objNum)
        }
        guard !kept.isEmpty else {
            throw DocumentError("Cannot delete every page in a PDF.")
        }
        return try rewritePageTree(data: data, store: store, pagesRootNum: pagesRootNum, keptPageObjs: kept)
    }

    private static func rewritePageTree(
        data: Data,
        store: ObjectStore,
        pagesRootNum: Int,
        keptPageObjs: [Int]
    ) throws -> Data {
        guard let rootPageData = store.objects[pagesRootNum],
              var rootPageStr = String(bytes: rootPageData, encoding: .isoLatin1) else {
            throw DocumentError("Missing /Pages root object \(pagesRootNum).")
        }
        let kidsStr = "[" + keptPageObjs.map { "\($0) 0 R" }.joined(separator: " ") + "]"
        rootPageStr = setOrReplaceDictEntry(rootPageStr, key: "/Kids", value: kidsStr)
        rootPageStr = setOrReplaceDictEntry(rootPageStr, key: "/Count", value: String(keptPageObjs.count))

        var updated: [Int: Data] = [:]
        if let d = rootPageStr.data(using: .isoLatin1) {
            updated[pagesRootNum] = d
        }
        // Ensure every kept page points /Parent to pagesRootNum (flattened cleanly) and inherits MediaBox if needed.
        let inheritedMediaBox = findInheritedMediaBox(from: pagesRootNum, store: store)
        for objNum in keptPageObjs {
            guard let pd = store.objects[objNum], var ps = String(bytes: pd, encoding: .isoLatin1) else { continue }
            if !ps.contains("/MediaBox"), let mb = inheritedMediaBox {
                ps = setOrReplaceDictEntry(ps, key: "/MediaBox", value: mb)
            }
            ps = setOrReplaceDictEntry(ps, key: "/Parent", value: "\(pagesRootNum) 0 R")
            if let d = ps.data(using: .isoLatin1) {
                updated[objNum] = d
            }
        }
        return try appendIncrementalUpdate(to: data, store: store, updatedObjects: updated)
    }

    private static func findInheritedMediaBox(from nodeNum: Int, store: ObjectStore) -> String? {
        guard let d = store.objects[nodeNum], let s = String(bytes: d, encoding: .isoLatin1) else { return nil }
        return firstCapture(#"/MediaBox\s*(\[[^\]]+\])"#, in: s)
    }

    // MARK: - Fail-Closed Pure-Swift Text Redaction

    public static func redactText(data: Data, terms: [String]) throws -> (data: Data, redactedCount: Int) {
        let needles = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !needles.isEmpty else {
            throw DocumentError("Operation 'redact_text' requires non-empty 'terms' array.")
        }
        let store = unpackObjects(from: data)
        guard let (_, pageObjs) = orderedPageObjNums(in: store), !pageObjs.isEmpty else {
            throw DocumentError("Could not resolve PDF page tree for redaction.")
        }

        // Build CMap lookup for CID-encoded PDFs (like EU Charter).
        let (cmapsByObj, mergedCMap) = extractCMaps(from: store)
        var updated: [Int: Data] = [:]
        var totalRedactions = 0

        for pageNum in pageObjs {
            guard let pd = store.objects[pageNum], let pStr = String(bytes: pd, encoding: .isoLatin1) else { continue }
            let contentObjNums = resolvePageContentStreamNums(pageStr: pStr)
            let pageFontCMaps = resolvePageFontCMaps(pageStr: pStr, store: store, cmapsByObj: cmapsByObj)

            for cNum in contentObjNums {
                guard let cd = store.objects[cNum],
                      let cStr = String(bytes: cd, encoding: .isoLatin1),
                      let payload = extractStreamPayload(from: cd) else { continue }
                let rawStream: Data
                if cStr.contains("/FlateDecode") {
                    guard let inflated = try? DeflateCodec.inflateZlib(payload, maxOutputBytes: 16 * 1024 * 1024) else {
                        continue
                    }
                    rawStream = inflated
                } else {
                    rawStream = payload
                }
                guard let contentText = String(bytes: rawStream, encoding: .isoLatin1) else { continue }
                let (redactedText, hits) = redactContentStream(
                    contentText,
                    terms: needles,
                    fontCMaps: pageFontCMaps,
                    fallbackCMap: mergedCMap
                )
                if hits > 0, let outBytes = redactedText.data(using: .isoLatin1) {
                    totalRedactions += hits
                    let newObjStr = "<< /Length \(outBytes.count) >>\nstream\n"
                    var combined = Data(newObjStr.utf8)
                    combined.append(outBytes)
                    combined.append(Data("\nendstream".utf8))
                    updated[cNum] = combined
                }
            }
        }

        let finalData: Data
        if updated.isEmpty {
            finalData = data
        } else {
            // Rewrite a clean single-revision PDF instead of an incremental update so redacted
            // content streams are physically purged from the file rather than surviving in an
            // earlier PDF revision.
            finalData = try rewriteCleanPDF(store: store, updatedObjects: updated)
        }
        return (finalData, totalRedactions)
    }

    static func resolvePageContentStreamNums(pageStr: String, store: ObjectStore? = nil) -> [Int] {
        if let arr = parseRefArray(afterKey: "/Contents", in: pageStr) as [Int]?, !arr.isEmpty {
            return arr
        }
        if let single = firstCapture(#"/Contents\s+(\d+)\s+\d+\s+R"#, in: pageStr), let n = Int(single) {
            if let store, let objData = store.objects[n],
               let objStr = String(bytes: objData, encoding: .isoLatin1)?.trimmingCharacters(in: .whitespacesAndNewlines),
               objStr.hasPrefix("[") {
                let indirectRefs = parseRefArray(in: objStr)
                if !indirectRefs.isEmpty {
                    return indirectRefs
                }
            }
            return [n]
        }
        return []
    }

    private static func parseRefArray(in arrayText: String) -> [Int] {
        guard let regex = try? NSRegularExpression(pattern: #"(\d+)\s+\d+\s+R"#) else { return [] }
        let ns = arrayText as NSString
        return regex.matches(in: arrayText, range: NSRange(location: 0, length: ns.length)).compactMap {
            Int(ns.substring(with: $0.range(at: 1)))
        }
    }

    private static func extractCMaps(from store: ObjectStore) -> ([Int: PurePDFParser.CMapTable], PurePDFParser.CMapTable) {
        var byObj: [Int: PurePDFParser.CMapTable] = [:]
        var merged = PurePDFParser.CMapTable()
        for (num, data) in store.objects {
            guard let s = String(bytes: data, encoding: .isoLatin1),
                  let payload = extractStreamPayload(from: data) else { continue }
            let raw: Data
            if s.contains("/FlateDecode") {
                guard let inf = try? DeflateCodec.inflateZlib(payload, maxOutputBytes: 4 * 1024 * 1024) else { continue }
                raw = inf
            } else {
                raw = payload
            }
            guard let txt = String(bytes: raw, encoding: .isoLatin1),
                  txt.contains("beginbfchar") || txt.contains("beginbfrange") else { continue }
            let cmap = PurePDFParser.parseToUnicodeCMap(txt)
            if !cmap.isEmpty {
                byObj[num] = cmap
                merged.merge(cmap)
            }
        }
        return (byObj, merged)
    }

    private static func resolvePageFontCMaps(
        pageStr: String,
        store: ObjectStore,
        cmapsByObj: [Int: PurePDFParser.CMapTable]
    ) -> [String: PurePDFParser.CMapTable] {
        guard !cmapsByObj.isEmpty else { return [:] }
        var resourceStr = pageStr
        if let resRef = firstCapture(#"/Resources\s+(\d+)\s+\d+\s+R"#, in: pageStr),
           let rn = Int(resRef), let rd = store.objects[rn],
           let rs = String(bytes: rd, encoding: .isoLatin1) {
            resourceStr += "\n" + rs
        }
        if let fontRef = firstCapture(#"/Font\s+(\d+)\s+\d+\s+R"#, in: resourceStr),
           let fn = Int(fontRef), let fd = store.objects[fn],
           let fs = String(bytes: fd, encoding: .isoLatin1) {
            resourceStr += "\n" + fs
        }
        var out: [String: PurePDFParser.CMapTable] = [:]
        guard let regex = try? NSRegularExpression(pattern: #"/([A-Za-z0-9_.+\-]+)\s+(\d+)\s+\d+\s+R"#) else {
            return out
        }
        let ns = resourceStr as NSString
        for m in regex.matches(in: resourceStr, range: NSRange(location: 0, length: ns.length)) {
            guard m.numberOfRanges >= 3,
                  let fontObjNum = Int(ns.substring(with: m.range(at: 2))),
                  let fontData = store.objects[fontObjNum],
                  let fontBody = String(bytes: fontData, encoding: .isoLatin1),
                  let tuStr = firstCapture(#"/ToUnicode\s+(\d+)\s+\d+\s+R"#, in: fontBody),
                  let tuNum = Int(tuStr),
                  let cmap = cmapsByObj[tuNum] else {
                continue
            }
            out[ns.substring(with: m.range(at: 1))] = cmap
        }
        return out
    }

    /// Scans BT..ET blocks and strips every text-showing line or block whose decoded text matches any redacted term.
    private static func isPDFDelimiter(_ c: Character) -> Bool {
        switch c {
        case " ", "\t", "\r", "\n", "\u{0C}", "\0", "(", ")", "<", ">", "[", "]", "{", "}", "/", "%":
            return true
        default:
            return false
        }
    }

    /// Scans BT..ET blocks (including mid-line BT/ET and multi-line TJ arrays emitted by Quartz/PDFKit/Acrobat)
    /// and strips every matching text operator or BT..ET block whose decoded text matches any redacted term.
    private static func redactContentStream(
        _ stream: String,
        terms: [String],
        fontCMaps: [String: PurePDFParser.CMapTable],
        fallbackCMap: PurePDFParser.CMapTable
    ) -> (String, Int) {
        let lowerTerms = terms.map { $0.lowercased() }
        let lowerTermsNoSpace = lowerTerms.map { $0.filter { !$0.isWhitespace } }
        func textMatches(_ s: String) -> Bool {
            let low = s.lowercased()
            let noSpace = low.filter { !$0.isWhitespace }
            for (t, tNoSp) in zip(lowerTerms, lowerTermsNoSpace) {
                if low.contains(t) || (!tNoSp.isEmpty && noSpace.contains(tNoSp)) {
                    return true
                }
            }
            return false
        }

        let chars = Array(stream)
        let n = chars.count
        var out = ""
        out.reserveCapacity(stream.count)
        var i = 0
        var lastCopy = 0
        var parenDepth = 0
        var inHex = false
        var inComment = false
        var btStart: Int? = nil
        var activeFont: String? = nil
        var hits = 0

        func matchesKeyword(_ kw: [Character], at idx: Int) -> Bool {
            let end = idx + kw.count
            guard end <= n else { return false }
            if idx > 0 && !isPDFDelimiter(chars[idx - 1]) { return false }
            if end < n && !isPDFDelimiter(chars[end]) { return false }
            for k in 0..<kw.count where chars[idx + k] != kw[k] { return false }
            return true
        }

        func redactBTBlock(_ block: String, inheritedFont: String?) -> (String, Int) {
            let blockFallback = inheritedFont.flatMap { fontCMaps[$0] } ?? fallbackCMap
            let decoded = PurePDFParser.extractTextForRedaction(
                from: block,
                fontCMaps: fontCMaps,
                fallbackCMap: blockFallback
            )
            guard textMatches(decoded) else { return (block, 0) }

            // If this BT..ET block contains multiple self-contained text-showing lines (e.g. a whole page inside
            // one BT..ET), strip only the offending text lines so untouched lines in the same block survive.
            let lines = block.components(separatedBy: "\n")
            if lines.count >= 3 {
                var blockFont = inheritedFont
                var candidateLines: [(line: String, isTextOp: Bool, matches: Bool, balanced: Bool, hasBlockControl: Bool)] = []
                var textLineCount = 0
                var matchedLineCount = 0
                for line in lines {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if let f = lastCapture(#"/([A-Za-z0-9_.+\-]+)\s+[0-9.\-]+\s+Tf\b"#, in: trimmed) {
                        blockFont = f
                    }
                    let isTextOp = trimmed.contains("Tj") || trimmed.contains("TJ") || trimmed.hasSuffix("'") || trimmed.hasSuffix("\"")
                    let balanced = hasBalancedBracketsAndParens(line)
                    let hasBlockControl = lineHasUnquotedControlToken(line)
                    var lineMatches = false
                    if isTextOp && balanced {
                        textLineCount += 1
                        let lineDecoded = decodeLineText(
                            trimmed,
                            fontCMaps: fontCMaps,
                            cmap: blockFont.flatMap { fontCMaps[$0] } ?? blockFallback
                        )
                        if textMatches(lineDecoded) {
                            lineMatches = true
                            matchedLineCount += 1
                        }
                    }
                    candidateLines.append((line, isTextOp, lineMatches, balanced, hasBlockControl))
                }
                let matchedLinesSafeToDrop = candidateLines.allSatisfy { !($0.isTextOp && $0.matches && $0.hasBlockControl) }
                if textLineCount >= 2 && matchedLineCount > 0 && matchedLinesSafeToDrop && candidateLines.allSatisfy(\.balanced) {
                    let kept = candidateLines.compactMap { ($0.isTextOp && $0.matches) ? nil : $0.line }.joined(separator: "\n")
                    let remainingDecoded = PurePDFParser.extractTextForRedaction(
                        from: kept,
                        fontCMaps: fontCMaps,
                        fallbackCMap: blockFallback
                    )
                    if !textMatches(remainingDecoded) {
                        return (kept, matchedLineCount)
                    }
                }
            }

            // Otherwise drop the entire matching BT..ET block cleanly (handles wrapped Quartz/Acrobat TJ arrays).
            return ("", 1)
        }

        let kwBT: [Character] = ["B", "T"]
        let kwET: [Character] = ["E", "T"]

        while i < n {
            let ch = chars[i]
            if inComment {
                if ch == "\n" || ch == "\r" { inComment = false }
                i += 1
                continue
            }
            if parenDepth > 0 {
                if ch == "\\" {
                    i += 2
                    continue
                }
                if ch == "(" { parenDepth += 1 }
                else if ch == ")" { parenDepth -= 1 }
                i += 1
                continue
            }
            if inHex {
                if ch == ">" { inHex = false }
                i += 1
                continue
            }
            if ch == "%" {
                inComment = true
                i += 1
                continue
            }
            if ch == "(" {
                parenDepth = 1
                i += 1
                continue
            }
            if ch == "<" {
                if i + 1 < n && chars[i + 1] == "<" {
                    i += 2
                } else {
                    inHex = true
                    i += 1
                }
                continue
            }
            if btStart == nil && matchesKeyword(kwBT, at: i) {
                let prefix = String(chars[lastCopy..<i])
                if let f = lastCapture(#"/([A-Za-z0-9_.+\-]+)\s+[0-9.\-]+\s+Tf\b"#, in: prefix) {
                    activeFont = f
                }
                out.append(prefix)
                lastCopy = i
                btStart = i
                i += 2
                continue
            }
            if let start = btStart, matchesKeyword(kwET, at: i) {
                let end = i + 2
                let block = String(chars[start..<end])
                let (replacement, blockHits) = redactBTBlock(block, inheritedFont: activeFont)
                out.append(replacement)
                hits += blockHits
                if let f = lastCapture(#"/([A-Za-z0-9_.+\-]+)\s+[0-9.\-]+\s+Tf\b"#, in: block) {
                    activeFont = f
                }
                btStart = nil
                lastCopy = end
                i = end
                continue
            }
            i += 1
        }
        if lastCopy < n {
            out.append(String(chars[lastCopy..<n]))
        }
        return (out, hits)
    }

    private static func lineHasUnquotedControlToken(_ line: String) -> Bool {
        let chars = Array(line)
        let n = chars.count
        var i = 0
        var parens = 0
        var inHex = false
        let controls: [[Character]] = [["B", "T"], ["E", "T"], ["T", "f"]]
        while i < n {
            let ch = chars[i]
            if parens > 0 {
                if ch == "\\" { i += 2; continue }
                if ch == "(" { parens += 1 }
                else if ch == ")" { parens -= 1 }
                i += 1
                continue
            }
            if inHex {
                if ch == ">" { inHex = false }
                i += 1
                continue
            }
            if ch == "%" { break }
            if ch == "(" { parens = 1; i += 1; continue }
            if ch == "<" {
                if i + 1 < n && chars[i + 1] == "<" { i += 2 } else { inHex = true; i += 1 }
                continue
            }
            for kw in controls {
                let end = i + kw.count
                if end <= n,
                   (i == 0 || isPDFDelimiter(chars[i - 1])),
                   (end == n || isPDFDelimiter(chars[end])),
                   chars[i] == kw[0] && chars[i + 1] == kw[1] {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    private static func hasBalancedBracketsAndParens(_ line: String) -> Bool {
        var parens = 0
        var brackets = 0
        var escaped = false
        for ch in line {
            if parens > 0 {
                if escaped { escaped = false; continue }
                if ch == "\\" { escaped = true; continue }
                if ch == "(" { parens += 1 }
                else if ch == ")" { parens -= 1 }
                continue
            }
            if ch == "(" { parens += 1 }
            else if ch == ")" { return false }
            else if ch == "[" { brackets += 1 }
            else if ch == "]" {
                brackets -= 1
                if brackets < 0 { return false }
            }
        }
        return parens == 0 && brackets == 0
    }

    private static func decodeLineText(
        _ line: String,
        fontCMaps: [String: PurePDFParser.CMapTable],
        cmap: PurePDFParser.CMapTable
    ) -> String {
        let wrapped = "BT\n\(line)\nET"
        return PurePDFParser.extractTextForRedaction(from: wrapped, fontCMaps: fontCMaps, fallbackCMap: cmap)
    }

    // MARK: - Incremental Update Writer (Classic xref + PDF 1.5+ /Type /XRef)

    static func appendIncrementalUpdate(
        to original: Data,
        store: ObjectStore,
        updatedObjects: [Int: Data]
    ) throws -> Data {
        guard let rootRef = store.rootRef else {
            throw DocumentError("PDF trailer is missing /Root reference.")
        }
        var out = original
        if out.last != 0x0A { out.append(0x0A) }

        var offsets: [(Int, Int)] = []
        let sortedNums = updatedObjects.keys.sorted()
        var maxNum = store.maxObjNum

        for num in sortedNums {
            guard let body = updatedObjects[num] else { continue }
            let off = out.count
            offsets.append((num, off))
            out.append(Data("\(num) 0 obj\n".utf8))
            out.append(body)
            if body.last != 0x0A { out.append(0x0A) }
            out.append(Data("endobj\n".utf8))
            if num > maxNum { maxNum = num }
        }

        if store.isXRefStream {
            // Write a PDF 1.5+ uncompressed /Type /XRef stream object
            let xrefObjNum = maxNum + 1
            let xrefOffset = out.count
            offsets.append((xrefObjNum, xrefOffset))
            offsets.sort(by: { $0.0 < $1.0 })

            // Group contiguous object numbers into /Index [start count ...]
            var indexNums: [Int] = []
            var streamBytes = Data()
            var i = 0
            while i < offsets.count {
                let startNum = offsets[i].0
                var count = 1
                while i + count < offsets.count && offsets[i + count].0 == startNum + count {
                    count += 1
                }
                indexNums.append(startNum)
                indexNums.append(count)
                for k in 0..<count {
                    let off = UInt32(offsets[i + k].1)
                    streamBytes.append(1) // type 1 = normal in-use object
                    streamBytes.append(UInt8((off >> 24) & 0xFF))
                    streamBytes.append(UInt8((off >> 16) & 0xFF))
                    streamBytes.append(UInt8((off >> 8) & 0xFF))
                    streamBytes.append(UInt8(off & 0xFF))
                    streamBytes.append(0) // generation 0
                }
                i += count
            }

            let newSize = xrefObjNum + 1
            var dict = "<< /Type /XRef /Size \(newSize) /Root \(rootRef)"
            if let inf = store.infoRef { dict += " /Info \(inf)" }
            if let idv = store.idArray { dict += " /ID \(idv)" }
            if store.lastStartXRef > 0 { dict += " /Prev \(store.lastStartXRef)" }
            dict += " /Index [" + indexNums.map(String.init).joined(separator: " ") + "]"
            dict += " /W [1 4 1] /Length \(streamBytes.count) >>"

            out.append(Data("\(xrefObjNum) 0 obj\n\(dict)\nstream\n".utf8))
            out.append(streamBytes)
            out.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        } else {
            // Classic PDF 1.4 xref table + trailer
            let xrefOffset = out.count
            var xrefText = "xref\n"
            offsets.sort(by: { $0.0 < $1.0 })
            var i = 0
            while i < offsets.count {
                let startNum = offsets[i].0
                var count = 1
                while i + count < offsets.count && offsets[i + count].0 == startNum + count {
                    count += 1
                }
                xrefText += "\(startNum) \(count)\n"
                for k in 0..<count {
                    let offStr = String(format: "%010d", offsets[i + k].1)
                    xrefText += "\(offStr) 00000 n \n"
                }
                i += count
            }
            let newSize = maxNum + 1
            var trailer = "trailer\n<< /Size \(newSize) /Root \(rootRef)"
            if let inf = store.infoRef { trailer += " /Info \(inf)" }
            if let idv = store.idArray { trailer += " /ID \(idv)" }
            if store.lastStartXRef > 0 { trailer += " /Prev \(store.lastStartXRef)" }
            trailer += " >>\nstartxref\n\(xrefOffset)\n%%EOF\n"

            out.append(Data(xrefText.utf8))
            out.append(Data(trailer.utf8))
        }

        return out
    }

    /// Rewrites a clean single-revision PDF from `store.objects` merged with `updatedObjects`,
    /// omitting obsolete `/Type /XRef`, `/Type /ObjStm`, and `/Linearized` objects so superseded
    /// content streams (such as redacted text) do not survive anywhere in the output bytes.
    private static func rewriteCleanPDF(
        store: ObjectStore,
        updatedObjects: [Int: Data]
    ) throws -> Data {
        guard let rootRef = store.rootRef else {
            throw DocumentError("PDF trailer is missing /Root reference.")
        }
        var merged = store.objects
        for (num, body) in updatedObjects {
            merged[num] = body
        }

        let sortedNums = merged.keys.sorted().filter { num in
            guard let body = merged[num],
                  let head = String(bytes: body.prefix(256), encoding: .isoLatin1) else {
                return true
            }
            if head.contains("/Type/XRef") || head.contains("/Type /XRef") { return false }
            if head.contains("/Type/ObjStm") || head.contains("/Type /ObjStm") { return false }
            if head.contains("/Linearized") { return false }
            return true
        }

        var out = Data("%PDF-1.7\n".utf8)
        out.append(contentsOf: [0x25, 0xE2, 0xE3, 0xCF, 0xD3, 0x0A])

        var offsets: [(Int, Int)] = []
        var maxNum = 0
        for num in sortedNums {
            guard let body = merged[num] else { continue }
            let off = out.count
            offsets.append((num, off))
            out.append(Data("\(num) 0 obj\n".utf8))
            out.append(body)
            if body.last != 0x0A { out.append(0x0A) }
            out.append(Data("endobj\n".utf8))
            if num > maxNum { maxNum = num }
        }

        let xrefOffset = out.count
        var xrefText = "xref\n0 1\n0000000000 65535 f \n"
        var i = 0
        while i < offsets.count {
            let startNum = offsets[i].0
            var count = 1
            while i + count < offsets.count && offsets[i + count].0 == startNum + count {
                count += 1
            }
            xrefText += "\(startNum) \(count)\n"
            for k in 0..<count {
                let offStr = String(format: "%010d", offsets[i + k].1)
                xrefText += "\(offStr) 00000 n \n"
            }
            i += count
        }

        let newSize = maxNum + 1
        var trailer = "trailer\n<< /Size \(newSize) /Root \(rootRef)"
        if let inf = store.infoRef { trailer += " /Info \(inf)" }
        if let idv = store.idArray { trailer += " /ID \(idv)" }
        trailer += " >>\nstartxref\n\(xrefOffset)\n%%EOF\n"

        out.append(Data(xrefText.utf8))
        out.append(Data(trailer.utf8))
        return out
    }

    // MARK: - Low-Level PDF Dictionary & String Helpers

    private static func extractStreamPayload(from objData: Data) -> Data? {
        let bytes = [UInt8](objData)
        let sNeedle = Array("stream".utf8)
        let eNeedle = Array("endstream".utf8)
        guard let sIdx = findBytes(sNeedle, in: bytes, from: 0) else { return nil }
        var start = sIdx + sNeedle.count
        if start + 1 < bytes.count && bytes[start] == 0x0D && bytes[start + 1] == 0x0A {
            start += 2
        } else if start < bytes.count && bytes[start] == 0x0A {
            start += 1
        } else if start < bytes.count && bytes[start] == 0x0D {
            start += 1
        } else {
            return nil
        }
        guard let eIdx = findBytes(eNeedle, in: bytes, from: start) else { return nil }
        var end = eIdx
        while end > start && (bytes[end - 1] == 0x0A || bytes[end - 1] == 0x0D) {
            end -= 1
        }
        guard end >= start else { return nil }
        return Data(bytes[start..<end])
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

    static func encodePDFString(_ value: String) -> String {
        let isPureASCII = value.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        if isPureASCII {
            var escaped = ""
            for ch in value {
                switch ch {
                case "\\": escaped += "\\\\"
                case "(": escaped += "\\("
                case ")": escaped += "\\)"
                default: escaped.append(ch)
                }
            }
            return "(\(escaped))"
        }
        // UTF-16BE with BOM for full international/diacritic support (NL, DE, FR, ES, CJK, RTL)
        var hex = "FEFF"
        for unit in value.utf16 {
            hex += String(format: "%04X", unit)
        }
        return "<\(hex)>"
    }

    static func parsePDFStringValue(afterKey key: String, in dict: String) -> String? {
        let chars = Array(dict)
        let keyChars = Array(key)
        let n = chars.count
        var i = 0
        while i + keyChars.count <= n {
            if Array(chars[i..<(i + keyChars.count)]) == keyChars {
                // Ensure key boundary (not /TU when looking for /T)
                let afterKey = i + keyChars.count
                if afterKey < n && (chars[afterKey].isLetter || chars[afterKey].isNumber || chars[afterKey] == "_") {
                    i += 1
                    continue
                }
                var j = afterKey
                while j < n && chars[j].isWhitespace { j += 1 }
                if j < n && chars[j] == "(" {
                    return readParenLiteral(chars: chars, start: j).text
                }
                if j < n && chars[j] == "<" && (j + 1 < n && chars[j + 1] != "<") {
                    return readHexLiteral(chars: chars, start: j).text
                }
            }
            i += 1
        }
        return nil
    }

    static func parsePDFNameValue(afterKey key: String, in dict: String) -> String? {
        let chars = Array(dict)
        let keyChars = Array(key)
        let n = chars.count
        var i = 0
        while i + keyChars.count <= n {
            if Array(chars[i..<(i + keyChars.count)]) == keyChars {
                let afterKey = i + keyChars.count
                if afterKey < n && (chars[afterKey].isLetter || chars[afterKey].isNumber || chars[afterKey] == "_") {
                    i += 1
                    continue
                }
                var j = afterKey
                while j < n && chars[j].isWhitespace { j += 1 }
                if j < n && chars[j] == "/" {
                    var k = j + 1
                    while k < n && !chars[k].isWhitespace && !["/", "<", ">", "[", "]", "(", ")"].contains(chars[k]) {
                        k += 1
                    }
                    if k > j + 1 { return String(chars[(j + 1)..<k]) }
                }
            }
            i += 1
        }
        return nil
    }

    private static func readParenLiteral(chars: [Character], start: Int) -> (text: String, endIndex: Int) {
        var i = start + 1
        var depth = 1
        var rawBytes: [UInt8] = []
        while i < chars.count && depth > 0 {
            let c = chars[i]
            if c == "\\" && i + 1 < chars.count {
                let next = chars[i + 1]
                if next >= "0" && next <= "7" {
                    var oct = String(next)
                    var k = i + 2
                    while k < chars.count && oct.count < 3 && chars[k] >= "0" && chars[k] <= "7" {
                        oct.append(chars[k]); k += 1
                    }
                    if let v = UInt8(oct, radix: 8) { rawBytes.append(v) }
                    i = k
                    continue
                }
                switch next {
                case "n": rawBytes.append(0x0A)
                case "r": rawBytes.append(0x0D)
                case "t": rawBytes.append(0x09)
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
            } else if let sc = c.unicodeScalars.first, sc.value <= 0xFF {
                rawBytes.append(UInt8(sc.value))
            }
            i += 1
        }
        if rawBytes.count >= 2 && rawBytes[0] == 0xFE && rawBytes[1] == 0xFF {
            var u16: [UInt16] = []
            for j in stride(from: 2, to: rawBytes.count - 1, by: 2) {
                u16.append((UInt16(rawBytes[j]) << 8) | UInt16(rawBytes[j + 1]))
            }
            return (String(decoding: u16, as: UTF16.self), i)
        }
        let s = String(bytes: rawBytes, encoding: .isoLatin1) ?? String(decoding: rawBytes, as: UTF8.self)
        return (s, i)
    }

    private static func readHexLiteral(chars: [Character], start: Int) -> (text: String, endIndex: Int) {
        var i = start + 1
        var hex = ""
        while i < chars.count && chars[i] != ">" {
            if !chars[i].isWhitespace { hex.append(chars[i]) }
            i += 1
        }
        if i < chars.count && chars[i] == ">" { i += 1 }
        if hex.count % 2 == 1 { hex.append("0") }
        var rawBytes: [UInt8] = []
        let h = Array(hex)
        for j in stride(from: 0, to: h.count, by: 2) {
            if let b = UInt8(String(h[j...(j + 1)]), radix: 16) { rawBytes.append(b) }
        }
        if rawBytes.count >= 2 && rawBytes[0] == 0xFE && rawBytes[1] == 0xFF {
            var u16: [UInt16] = []
            for j in stride(from: 2, to: rawBytes.count - 1, by: 2) {
                u16.append((UInt16(rawBytes[j]) << 8) | UInt16(rawBytes[j + 1]))
            }
            return (String(decoding: u16, as: UTF16.self), i)
        }
        let s = String(bytes: rawBytes, encoding: .isoLatin1) ?? String(decoding: rawBytes, as: UTF8.self)
        return (s, i)
    }

    private static func parseRefArray(afterKey key: String, in dict: String) -> [Int] {
        guard let rawArr = firstCapture("\(NSRegularExpression.escapedPattern(for: key))\\s*\\[([^\\]]*)\\]", in: dict) else {
            return []
        }
        return allMatches(#"(\d+)\s+\d+\s+R"#, in: rawArr).compactMap(Int.init)
    }

    private static func extractSubDict(afterKey key: String, in dict: String) -> String? {
        let chars = Array(dict)
        let keyChars = Array(key)
        let n = chars.count
        var i = 0
        while i + keyChars.count <= n {
            if Array(chars[i..<(i + keyChars.count)]) == keyChars {
                var j = i + keyChars.count
                while j < n && chars[j].isWhitespace { j += 1 }
                if j + 1 < n && chars[j] == "<" && chars[j + 1] == "<" {
                    var depth = 0
                    var k = j
                    while k + 1 < n {
                        if chars[k] == "<" && chars[k + 1] == "<" { depth += 1; k += 2; continue }
                        if chars[k] == ">" && chars[k + 1] == ">" {
                            depth -= 1
                            k += 2
                            if depth == 0 { return String(chars[j..<k]) }
                            continue
                        }
                        k += 1
                    }
                }
            }
            i += 1
        }
        return nil
    }

    /// Removes top-level dictionary entry `key` (at depth 1 inside `<< ... >>`) and returns cleaned dict.
    static func removeDictEntry(_ dict: String, key: String) -> String {
        let chars = Array(dict)
        let keyChars = Array(key)
        let n = chars.count
        var depth = 0
        var i = 0
        while i < n {
            if i + 1 < n && chars[i] == "<" && chars[i + 1] == "<" { depth += 1; i += 2; continue }
            if i + 1 < n && chars[i] == ">" && chars[i + 1] == ">" { depth -= 1; i += 2; continue }
            if depth == 1 && i + keyChars.count <= n && Array(chars[i..<(i + keyChars.count)]) == keyChars {
                let afterKey = i + keyChars.count
                if afterKey < n && (chars[afterKey].isLetter || chars[afterKey].isNumber || chars[afterKey] == "_") {
                    i += 1
                    continue
                }
                let valEnd = skipPDFValue(chars: chars, from: afterKey)
                let before = String(chars[0..<i])
                let after = valEnd < n ? String(chars[valEnd..<n]) : ""
                return before + after
            }
            i += 1
        }
        return dict
    }

    /// Sets or replaces a top-level entry `key value` inside a `<< ... >>` PDF dictionary.
    static func setOrReplaceDictEntry(_ dict: String, key: String, value: String) -> String {
        let cleaned = removeDictEntry(dict, key: key)
        guard let closeRange = cleaned.range(of: ">>", options: .backwards) else {
            return cleaned
        }
        var out = cleaned
        let sep = (closeRange.lowerBound > out.startIndex && !out[out.index(before: closeRange.lowerBound)].isWhitespace) ? " " : ""
        out.insert(contentsOf: "\(sep)\(key) \(value)", at: closeRange.lowerBound)
        return out
    }

    private static func skipPDFValue(chars: [Character], from start: Int) -> Int {
        let n = chars.count
        var i = start
        while i < n && chars[i].isWhitespace { i += 1 }
        guard i < n else { return n }
        if chars[i] == "(" {
            return readParenLiteral(chars: chars, start: i).endIndex
        }
        if i + 1 < n && chars[i] == "<" && chars[i + 1] == "<" {
            var depth = 0
            while i + 1 < n {
                if chars[i] == "<" && chars[i + 1] == "<" { depth += 1; i += 2; continue }
                if chars[i] == ">" && chars[i + 1] == ">" {
                    depth -= 1; i += 2
                    if depth == 0 { return i }
                    continue
                }
                i += 1
            }
            return n
        }
        if chars[i] == "<" {
            return readHexLiteral(chars: chars, start: i).endIndex
        }
        if chars[i] == "[" {
            var depth = 0
            while i < n {
                if chars[i] == "(" { i = readParenLiteral(chars: chars, start: i).endIndex; continue }
                if chars[i] == "[" { depth += 1 }
                else if chars[i] == "]" {
                    depth -= 1
                    i += 1
                    if depth == 0 { return i }
                    continue
                }
                i += 1
            }
            return n
        }
        // Name, boolean, number, or indirect ref `N G R`
        let tok1Start = i
        if chars[i] == "/" { i += 1 }
        while i < n && !chars[i].isWhitespace && !["/", "<", ">", "[", "]", "(", ")"].contains(chars[i]) {
            i += 1
        }
        let tok1 = String(chars[tok1Start..<i])
        if Int(tok1) != nil {
            // Check for indirect ref `N G R`
            var j = i
            while j < n && chars[j].isWhitespace { j += 1 }
            let tok2Start = j
            while j < n && chars[j].isNumber { j += 1 }
            if j > tok2Start {
                var k = j
                while k < n && chars[k].isWhitespace { k += 1 }
                if k < n && chars[k] == "R" && (k + 1 >= n || !chars[k + 1].isLetter) {
                    return k + 1
                }
            }
        }
        return i
    }

    private static func firstCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func lastCapture(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let m = matches.last, m.numberOfRanges >= 2 else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func allMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            $0.numberOfRanges >= 2 ? ns.substring(with: $0.range(at: 1)) : nil
        }
    }

    private static func parseFirstInt(in text: String) -> Int? {
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(while: { $0.isNumber })
        return Int(digits)
    }
}
