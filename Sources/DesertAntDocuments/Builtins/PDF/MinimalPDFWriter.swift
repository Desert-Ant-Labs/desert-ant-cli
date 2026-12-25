import Foundation

/// Cross-platform pure-Swift minimal vector PDF writer (WinAnsi-encoded Type1 Helvetica).
enum MinimalPDFWriter {
    static func build(lines: [String], title: String) -> Data {
        let linesPerPage = 44
        var chunks: [[String]] = []
        var cur: [String] = []
        for rawBlock in lines {
            let splitLines = rawBlock
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .components(separatedBy: "\n")
            for raw in splitLines {
                if raw.count <= 86 {
                    cur.append(raw)
                } else {
                    var rem = raw[...]
                    while rem.count > 86 {
                        let cut = rem.index(rem.startIndex, offsetBy: 86)
                        cur.append(String(rem[..<cut]))
                        rem = rem[cut...]
                    }
                    if !rem.isEmpty { cur.append(String(rem)) }
                }
                while cur.count >= linesPerPage {
                    chunks.append(Array(cur.prefix(linesPerPage)))
                    cur.removeFirst(linesPerPage)
                }
            }
        }
        if !cur.isEmpty || chunks.isEmpty { chunks.append(cur) }

        var pdf = Data("%PDF-1.4\n".utf8)
        var offsets: [Int] = [0]

        func appendObj(_ num: Int, _ body: String) {
            offsets.append(pdf.count)
            pdf.append(Data("\(num) 0 obj\n\(body)\nendobj\n".utf8))
        }

        let fontObj = 3
        let firstPageObj = 4
        var pageObjNums: [Int] = []
        for i in 0..<chunks.count {
            pageObjNums.append(firstPageObj + i * 2)
        }
        let kids = pageObjNums.map { "\($0) 0 R" }.joined(separator: " ")

        appendObj(1, "<< /Type /Catalog /Pages 2 0 R >>")
        appendObj(2, "<< /Type /Pages /Kids [\(kids)] /Count \(chunks.count) >>")
        appendObj(fontObj, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")

        for (idx, pageLines) in chunks.enumerated() {
            let pageNum = firstPageObj + idx * 2
            let contentNum = pageNum + 1
            var stream = "BT\n/F1 11 Tf\n54 740 Td\n15 TL\n"
            for (li, line) in pageLines.enumerated() {
                let esc = escapeWinAnsiPDFString(line)
                if li == 0 {
                    stream += "(\(esc)) Tj\n"
                } else {
                    stream += "T* (\(esc)) Tj\n"
                }
            }
            stream += "ET\n"
            let streamBytes = Data(stream.utf8)
            appendObj(pageNum, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 \(fontObj) 0 R >> >> /Contents \(contentNum) 0 R >>")
            offsets.append(pdf.count)
            pdf.append(Data("\(contentNum) 0 obj\n<< /Length \(streamBytes.count) >>\nstream\n".utf8))
            pdf.append(streamBytes)
            pdf.append(Data("endstream\nendobj\n".utf8))
        }

        let infoObj = firstPageObj + chunks.count * 2
        let escTitle = escapeWinAnsiPDFString(title)
        appendObj(infoObj, "<< /Title (\(escTitle)) /Producer (DesertAntDocuments) >>")

        let xrefOffset = pdf.count
        pdf.append(Data("xref\n0 \(offsets.count)\n0000000000 65535 f \n".utf8))
        for off in offsets.dropFirst() {
            let s = String(off)
            let padded = String(repeating: "0", count: max(0, 10 - s.count)) + s
            pdf.append(Data("\(padded) 00000 n \n".utf8))
        }
        pdf.append(Data("trailer\n<< /Size \(offsets.count) /Root 1 0 R /Info \(infoObj) 0 R >>\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        return pdf
    }

    /// Encodes a Swift string into a PDF literal string using WinAnsi (Windows-1252) octal escapes
    /// for non-ASCII characters so European/currency text renders cleanly instead of UTF-8 mojibake.
    private static func escapeWinAnsiPDFString(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0x5C { out += "\\\\" }
            else if v == 0x28 { out += "\\(" }
            else if v == 0x29 { out += "\\)" }
            else if v >= 0x20 && v <= 0x7E { out.unicodeScalars.append(scalar) }
            else if let byte = winAnsiByte(for: v) {
                let oct = String(byte, radix: 8)
                out += "\\" + String(repeating: "0", count: max(0, 3 - oct.count)) + oct
            } else if v == 0x09 {
                out += "    "
            } else {
                out += "?"
            }
        }
        return out
    }

    private static func winAnsiByte(for unicode: UInt32) -> UInt8? {
        if unicode >= 0xA0 && unicode <= 0xFF { return UInt8(unicode) }
        switch unicode {
        case 0x20AC: return 0x80 // Euro
        case 0x2018: return 0x91
        case 0x2019: return 0x92
        case 0x201C: return 0x93
        case 0x201D: return 0x94
        case 0x2022: return 0x95
        case 0x2013: return 0x96
        case 0x2014: return 0x97
        case 0x2122: return 0x99
        case 0x2026: return 0x85
        default: return nil
        }
    }
}
