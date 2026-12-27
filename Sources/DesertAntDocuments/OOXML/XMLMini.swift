import Foundation

/// Lightweight, deterministic, cross-platform XML DOM & serializer for OOXML parts.
/// Avoids `FoundationXML` platform quirks so `.xlsx`, `.docx`, and `.pptx` behave identically on macOS, Linux, and Windows.
public final class XMLNode: @unchecked Sendable {
    public var name: String
    public var attributes: [(String, String)]
    public var children: [XMLChild]

    public enum XMLChild: Sendable {
        case element(XMLNode)
        case text(String)
    }

    public init(name: String, attributes: [(String, String)] = [], children: [XMLChild] = []) {
        self.name = name
        self.attributes = attributes
        self.children = children
    }

    public var localName: String {
        if let idx = name.firstIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }

    public func attribute(_ key: String) -> String? {
        if let hit = attributes.first(where: { $0.0 == key }) { return hit.1 }
        return attributes.first(where: {
            if let idx = $0.0.firstIndex(of: ":") {
                return String($0.0[$0.0.index(after: idx)...]) == key
            }
            return false
        })?.1
    }

    public func setAttribute(_ key: String, value: String) {
        if let idx = attributes.firstIndex(where: { $0.0 == key }) {
            attributes[idx] = (key, value)
        } else {
            attributes.append((key, value))
        }
    }

    public func removeAttribute(_ key: String) {
        attributes.removeAll { $0.0 == key }
    }

    public var elementChildren: [XMLNode] {
        children.compactMap {
            if case .element(let el) = $0 { return el }
            return nil
        }
    }

    public func firstChild(localName target: String) -> XMLNode? {
        elementChildren.first { $0.localName == target }
    }

    public func children(localName target: String) -> [XMLNode] {
        elementChildren.filter { $0.localName == target }
    }

    public func descendants(localName target: String) -> [XMLNode] {
        var out: [XMLNode] = []
        for child in elementChildren {
            if child.localName == target { out.append(child) }
            out.append(contentsOf: child.descendants(localName: target))
        }
        return out
    }

    public func allText() -> String {
        var buf = ""
        collectText(into: &buf)
        return buf
    }

    private func collectText(into buf: inout String) {
        for child in children {
            switch child {
            case .text(let s): buf.append(s)
            case .element(let el): el.collectText(into: &buf)
            }
        }
    }

    public func serialize(xmlDeclaration: Bool = false) -> String {
        var out = xmlDeclaration ? "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n" : ""
        write(into: &out)
        return out
    }

    private func write(into out: inout String) {
        out.append("<")
        out.append(name)
        for (k, v) in attributes {
            out.append(" ")
            out.append(k)
            out.append("=\"")
            out.append(XMLMini.escapeAttribute(v))
            out.append("\"")
        }
        if children.isEmpty {
            out.append("/>")
            return
        }
        out.append(">")
        for child in children {
            switch child {
            case .text(let s): out.append(XMLMini.escapeText(s))
            case .element(let el): el.write(into: &out)
            }
        }
        out.append("</")
        out.append(name)
        out.append(">")
    }
}

public enum XMLMini {
    public static func escapeText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x26: out.append("&amp;")
            case 0x3C: out.append("&lt;")
            case 0x3E: out.append("&gt;")
            case 0x09, 0x0A, 0x0D, 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                out.unicodeScalars.append(scalar)
            default:
                // Strip XML 1.0 illegal control characters (0x00-0x08, 0x0B, 0x0C, 0x0E-0x1F)
                break
            }
        }
        return out
    }

    public static func escapeAttribute(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x26: out.append("&amp;")
            case 0x3C: out.append("&lt;")
            case 0x3E: out.append("&gt;")
            case 0x22: out.append("&quot;")
            case 0x27: out.append("&apos;")
            case 0x09: out.append("&#x9;")
            case 0x0A: out.append("&#xA;")
            case 0x0D: out.append("&#xD;")
            case 0x20...0xD7FF, 0xE000...0xFFFD, 0x10000...0x10FFFF:
                out.unicodeScalars.append(scalar)
            default:
                break
            }
        }
        return out
    }

    public static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "&" {
                // Bounded lookahead (max 16 chars) prevents O(n^2) scanning on unescaped '&'.
                var j = text.index(after: i)
                var steps = 0
                var foundSemi: String.Index? = nil
                while j < text.endIndex && steps < 16 {
                    let c = text[j]
                    if c == ";" { foundSemi = j; break }
                    if c == "&" || c.isWhitespace { break }
                    j = text.index(after: j)
                    steps += 1
                }
                if let semi = foundSemi {
                    let entity = String(text[text.index(after: i)..<semi])
                    if let decoded = decodeEntity(entity) {
                        out.append(decoded)
                        i = text.index(after: semi)
                        continue
                    }
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }

    private static func isValidXMLScalar(_ val: UInt32) -> Bool {
        val == 0x09 || val == 0x0A || val == 0x0D
            || (val >= 0x20 && val <= 0xD7FF)
            || (val >= 0xE000 && val <= 0xFFFD)
            || (val >= 0x10000 && val <= 0x10FFFF)
    }

    private static func decodeEntity(_ entity: String) -> String? {
        switch entity {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
               let val = UInt32(entity.dropFirst(2), radix: 16),
               isValidXMLScalar(val),
               let scalar = UnicodeScalar(val) {
                return String(scalar)
            }
            if entity.hasPrefix("#"),
               let val = UInt32(entity.dropFirst(1), radix: 10),
               isValidXMLScalar(val),
               let scalar = UnicodeScalar(val) {
                return String(scalar)
            }
            return nil
        }
    }

    public static let maxNestingDepth = 512

    public static func parse(_ xml: String) throws -> XMLNode {
        let chars = Array(xml.unicodeScalars)
        var pos = 0
        let count = chars.count
        var stack: [XMLNode] = []
        var root: XMLNode? = nil

        func skipWhitespace() {
            while pos < count && (chars[pos] == " " || chars[pos] == "\t" || chars[pos] == "\n" || chars[pos] == "\r") {
                pos += 1
            }
        }

        func readName() -> String {
            let start = pos
            while pos < count {
                let s = chars[pos]
                if s == " " || s == "\t" || s == "\n" || s == "\r" || s == "=" || s == "/" || s == ">" || s == "?" {
                    break
                }
                pos += 1
            }
            return String(String.UnicodeScalarView(chars[start..<pos]))
        }

        func startsWith(_ literal: String) -> Bool {
            let lit = Array(literal.unicodeScalars)
            guard pos + lit.count <= count else { return false }
            for i in 0..<lit.count where chars[pos + i] != lit[i] { return false }
            return true
        }

        while pos < count {
            if chars[pos] == "<" {
                if startsWith("<!--") {
                    pos += 4
                    while pos < count && !startsWith("-->") { pos += 1 }
                    if startsWith("-->") { pos += 3 }
                } else if startsWith("<![CDATA[") {
                    pos += 9
                    let start = pos
                    while pos < count && !startsWith("]]>") { pos += 1 }
                    let cdata = String(String.UnicodeScalarView(chars[start..<pos]))
                    if startsWith("]]>") { pos += 3 }
                    stack.last?.children.append(.text(cdata))
                } else if startsWith("<?") {
                    pos += 2
                    while pos < count && !startsWith("?>") { pos += 1 }
                    if startsWith("?>") { pos += 2 }
                } else if startsWith("<!") {
                    pos += 2
                    var depth = 1
                    var inQuote: UnicodeScalar? = nil
                    while pos < count && depth > 0 {
                        let c = chars[pos]
                        if let q = inQuote {
                            if c == q { inQuote = nil }
                        } else if c == "\"" || c == "'" {
                            inQuote = c
                        } else if c == "<" {
                            depth += 1
                        } else if c == ">" {
                            depth -= 1
                        }
                        pos += 1
                    }
                } else if startsWith("</") {
                    pos += 2
                    let closeName = readName()
                    while pos < count && chars[pos] != ">" { pos += 1 }
                    if pos < count { pos += 1 }
                    guard let openNode = stack.last else {
                        throw DocumentError("Malformed XML: unexpected closing tag '</\(closeName)>'.")
                    }
                    if !closeName.isEmpty && openNode.name != closeName && openNode.localName != closeName {
                        throw DocumentError("Malformed XML: mismatched closing tag '</\(closeName)>' for '<\(openNode.name)>'.")
                    }
                    if stack.count > 1 {
                        _ = stack.popLast()
                    } else if stack.count == 1 {
                        root = stack.popLast()
                    }
                } else {
                    pos += 1 // skip '<'
                    let tagName = readName()
                    guard !tagName.isEmpty else {
                        throw DocumentError("Malformed XML: empty tag name.")
                    }
                    var attrs: [(String, String)] = []
                    var selfClosing = false
                    while pos < count {
                        skipWhitespace()
                        if pos >= count {
                            throw DocumentError("Malformed XML: unterminated tag '<\(tagName)'.")
                        }
                        if chars[pos] == "/" {
                            selfClosing = true
                            pos += 1
                            if pos < count && chars[pos] == ">" { pos += 1 }
                            break
                        }
                        if chars[pos] == ">" {
                            pos += 1
                            break
                        }
                        let attrName = readName()
                        guard !attrName.isEmpty else {
                            throw DocumentError("Malformed XML: unexpected character '\(chars[pos])' in tag '<\(tagName)>'.")
                        }
                        skipWhitespace()
                        guard pos < count && chars[pos] == "=" else {
                            throw DocumentError("Malformed XML: expected '=' after attribute '\(attrName)' in '<\(tagName)>'.")
                        }
                        pos += 1
                        skipWhitespace()
                        guard pos < count && (chars[pos] == "\"" || chars[pos] == "'") else {
                            throw DocumentError("Malformed XML: expected quoted value for attribute '\(attrName)' in '<\(tagName)>'.")
                        }
                        let quote = chars[pos]
                        pos += 1
                        let valStart = pos
                        while pos < count && chars[pos] != quote { pos += 1 }
                        guard pos < count else {
                            throw DocumentError("Malformed XML: unterminated attribute '\(attrName)' in '<\(tagName)>'.")
                        }
                        let attrVal = unescape(String(String.UnicodeScalarView(chars[valStart..<pos])))
                        pos += 1
                        attrs.append((attrName, attrVal))
                    }
                    let node = XMLNode(name: tagName, attributes: attrs)
                    if let parent = stack.last {
                        parent.children.append(.element(node))
                    } else if root == nil {
                        root = node
                    }
                    if !selfClosing {
                        guard stack.count < Self.maxNestingDepth else {
                            throw DocumentError("Malformed XML: nesting depth exceeds \(Self.maxNestingDepth).")
                        }
                        stack.append(node)
                    }
                }
            } else {
                let start = pos
                while pos < count && chars[pos] != "<" { pos += 1 }
                let raw = String(String.UnicodeScalarView(chars[start..<pos]))
                if let parent = stack.last, !raw.isEmpty {
                    parent.children.append(.text(unescape(raw)))
                }
            }
        }

        guard stack.isEmpty else {
            let unclosed = stack.map(\.name).joined(separator: ", ")
            throw DocumentError("Malformed XML: unclosed tag(s): \(unclosed).")
        }
        guard let parsedRoot = root else {
            throw DocumentError("Malformed XML: no root element found.")
        }
        return parsedRoot
    }
}
