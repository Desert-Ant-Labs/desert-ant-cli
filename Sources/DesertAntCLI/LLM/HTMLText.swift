import Foundation

/// Turns an HTML page into Markdown a small model can read: headings, paragraphs, lists,
/// links, tables, and code. Scripts, styles, navigation, forms, and hidden elements are dropped.
/// A page with a `<main>`, or a single `<article>`, is read from there.
enum HTMLText {
    struct Result: Equatable {
        let title: String?
        let text: String
    }

    static func markdown(from html: String, baseURL: URL?) -> Result {
        let bytes = Array(html.utf8)
        let title = extractTitle(bytes)
        let body = region(named: "body", in: bytes) ?? bytes.indices
        var text = convert(bytes, range: mainRegion(bytes) ?? body, baseURL: baseURL)
        // A main region with almost nothing in it means the page keeps its text elsewhere.
        if text.count < 200 {
            let whole = convert(bytes, range: body, baseURL: baseURL)
            if whole.count > text.count { text = whole }
        }
        return Result(title: title, text: text)
    }

    private static func convert(_ bytes: [UInt8], range: Range<Int>, baseURL: URL?) -> String {
        var writer = Writer(bytes: bytes, baseURL: baseURL)
        writer.run(range)
        return writer.finish()
    }

    // MARK: - Regions

    static func extractTitle(_ bytes: [UInt8]) -> String? {
        guard let open = findTag("title", in: bytes, from: 0),
              let gt = bytes[open...].firstIndex(of: UInt8(ascii: ">")),
              let close = findCI(Array("</title".utf8), in: bytes, from: gt) else { return nil }
        let raw = String(decoding: bytes[(gt + 1)..<close], as: UTF8.self)
        let title = collapseWhitespace(decodeEntities(raw))
        return title.isEmpty ? nil : title
    }

    private static func mainRegion(_ bytes: [UInt8]) -> Range<Int>? {
        if let main = region(named: "main", in: bytes) { return main }
        guard let first = findTag("article", in: bytes, from: 0) else { return nil }
        if findTag("article", in: bytes, from: first + 8) != nil { return nil }
        return region(named: "article", in: bytes)
    }

    /// From the first `<name` to the last `</name`, or to the end when it never closes.
    private static func region(named name: String, in bytes: [UInt8]) -> Range<Int>? {
        guard let start = findTag(name, in: bytes, from: 0) else { return nil }
        let closer = Array("</\(name)".utf8)
        var end = bytes.count
        var cursor = start
        while let next = findCI(closer, in: bytes, from: cursor) {
            end = next
            cursor = next + closer.count
        }
        return start..<end
    }

    /// The index of `<name` followed by whitespace, `/`, or `>`, skipping HTML comments and
    /// `<script>` / `<style>` raw text blocks so commented or scripted tags do not shadow real ones.
    static func findTag(_ name: String, in bytes: [UInt8], from: Int) -> Int? {
        let target = Array(name.utf8).map(lower)
        let scriptTag = Array("script".utf8)
        let styleTag = Array("style".utf8)
        let commentEnd = Array("-->".utf8)
        var i = max(0, from)
        while i < bytes.count {
            guard bytes[i] == UInt8(ascii: "<") else {
                i += 1
                continue
            }
            let next = i + 1
            guard next < bytes.count else { return nil }
            // Skip HTML comments <!-- ... -->
            if next + 2 < bytes.count,
               bytes[next] == UInt8(ascii: "!"),
               bytes[next + 1] == UInt8(ascii: "-"),
               bytes[next + 2] == UInt8(ascii: "-") {
                if let end = findCI(commentEnd, in: bytes, from: next + 3) {
                    i = end + 3
                    continue
                }
                return nil
            }
            var j = next
            let nameStart = j
            while j < bytes.count, !isTagEnd(bytes[j]) { j += 1 }
            let len = j - nameStart
            if len == target.count {
                var matched = true
                for k in 0..<len where lower(bytes[nameStart + k]) != target[k] {
                    matched = false
                    break
                }
                if matched && (j >= bytes.count || isTagEnd(bytes[j])) {
                    return i
                }
            }
            // Skip raw text inside <script> and <style> when not searching for them.
            if len == scriptTag.count && target != scriptTag {
                var isScript = true
                for k in 0..<len where lower(bytes[nameStart + k]) != scriptTag[k] { isScript = false; break }
                if isScript, let close = findCI(Array("</script".utf8), in: bytes, from: j) {
                    i = close + 8
                    continue
                }
            } else if len == styleTag.count && target != styleTag {
                var isStyle = true
                for k in 0..<len where lower(bytes[nameStart + k]) != styleTag[k] { isStyle = false; break }
                if isStyle, let close = findCI(Array("</style".utf8), in: bytes, from: j) {
                    i = close + 7
                    continue
                }
            }
            i = max(i + 1, j)
        }
        return nil
    }

    /// Case-insensitive search for an ASCII needle.
    static func findCI(_ needle: [UInt8], in bytes: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, from >= 0, bytes.count >= needle.count else { return nil }
        let lowered = needle.map(lower)
        var i = from
        let last = bytes.count - needle.count
        while i <= last {
            if lower(bytes[i]) == lowered[0] {
                var j = 1
                while j < lowered.count && lower(bytes[i + j]) == lowered[j] { j += 1 }
                if j == lowered.count { return i }
            }
            i += 1
        }
        return nil
    }

    static func lower(_ b: UInt8) -> UInt8 {
        (b >= 65 && b <= 90) ? b | 0x20 : b
    }

    static func isTagEnd(_ b: UInt8) -> Bool {
        b == UInt8(ascii: ">") || b == UInt8(ascii: "/") || isSpace(b)
    }

    static func isSpace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    // MARK: - Text

    static func collapseWhitespace(_ s: String) -> String {
        s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    private static let namedEntities: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ",
        "mdash": "\u{2014}", "ndash": "\u{2013}", "hellip": "\u{2026}", "middot": "\u{00B7}", "bull": "\u{2022}",
        "lsquo": "\u{2018}", "rsquo": "\u{2019}", "ldquo": "\u{201C}", "rdquo": "\u{201D}",
        "laquo": "\u{00AB}", "raquo": "\u{00BB}", "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}",
        "deg": "\u{00B0}", "times": "\u{00D7}", "euro": "\u{20AC}", "pound": "\u{00A3}", "yen": "\u{00A5}",
        "eacute": "\u{00E9}", "egrave": "\u{00E8}", "aacute": "\u{00E1}", "agrave": "\u{00E0}",
        "ouml": "\u{00F6}", "uuml": "\u{00FC}", "auml": "\u{00E4}", "szlig": "\u{00DF}", "ccedil": "\u{00E7}",
        "zwj": "", "zwnj": "", "shy": "",
    ]

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        var out = ""
        out.reserveCapacity(s.count)
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            guard c == "&",
                  let semi = s[i...].prefix(12).firstIndex(of: ";") else {
                out.append(c)
                i = s.index(after: i)
                continue
            }
            let body = s[s.index(after: i)..<semi]
            var replacement: String?
            if body.hasPrefix("#x") || body.hasPrefix("#X") {
                if let v = UInt32(body.dropFirst(2), radix: 16), let u = Unicode.Scalar(v) { replacement = String(Character(u)) }
            } else if body.hasPrefix("#") {
                if let v = UInt32(body.dropFirst()), let u = Unicode.Scalar(v) { replacement = String(Character(u)) }
            } else {
                replacement = namedEntities[String(body)]
            }
            if let replacement {
                out += replacement
                i = s.index(after: semi)
            } else {
                out.append(c)
                i = s.index(after: i)
            }
        }
        return out
    }

    // MARK: - Writer

    private static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr",
    ]
    /// Elements whose content is raw text up to their closing tag.
    private static let rawTextElements: Set<String> = [
        "script", "style", "noscript", "template", "textarea", "title", "iframe",
    ]
    /// Elements dropped with everything inside them.
    private static let droppedElements: Set<String> = [
        "head", "nav", "footer", "aside", "form", "svg", "math", "select", "button", "canvas", "object", "dialog",
    ]
    /// Roles that mark page chrome rather than content.
    private static let chromeRoles: Set<String> = [
        "navigation", "banner", "contentinfo", "complementary", "search", "menu", "menubar", "dialog", "alertdialog", "tablist",
    ]
    /// Class and id words that mark page chrome, as Readability reads them. A word from
    /// `contentWords` on the same element keeps it.
    private static let chromeWords: Set<String> = [
        "menu", "nav", "navbar", "navigation", "sidebar", "dropdown", "breadcrumb", "breadcrumbs", "footer",
        "cookie", "cookies", "consent", "gdpr", "banner", "social", "share", "sharing", "sponsor", "sponsored",
        "advert", "ads", "popup", "modal", "related", "comments", "pagination", "pager", "toc", "skip",
    ]
    private static let contentWords: Set<String> = ["content", "article", "main", "body", "post", "entry", "story"]
    private static let structuralElements: Set<String> = ["html", "body", "main", "article"]
    private static let blockElements: Set<String> = [
        "p", "div", "section", "article", "main", "header", "blockquote", "figure", "figcaption",
        "table", "thead", "tbody", "ul", "ol", "dl", "dt", "dd", "details", "summary", "address", "hr",
    ]

    private struct Writer {
        let bytes: [UInt8]
        let baseURL: URL?
        var out = ""
        var pendingBreak = 0
        var pendingSpace = false
        var pendingPrefix: String?
        var preDepth = 0
        var dropped: (name: String, depth: Int)?
        var link: (start: Int, href: String?)?
        var lists: [(ordered: Bool, count: Int)] = []
        var cellIndex = 0

        init(bytes: [UInt8], baseURL: URL?) {
            self.bytes = bytes
            self.baseURL = baseURL
        }

        mutating func run(_ range: Range<Int>) {
            var i = range.lowerBound
            var textStart = i
            while i < range.upperBound {
                guard bytes[i] == UInt8(ascii: "<") else {
                    i += 1
                    continue
                }
                if textStart < i { text(textStart..<i) }
                i = tag(at: i, limit: range.upperBound)
                textStart = i
            }
            if textStart < range.upperBound { text(textStart..<range.upperBound) }
        }

        /// Handles the markup starting at `<` and returns the index after it.
        mutating func tag(at start: Int, limit: Int) -> Int {
            let next = start + 1
            guard next < limit else { return limit }
            let b = bytes[next]

            if b == UInt8(ascii: "!") {
                if next + 2 < limit, bytes[next + 1] == UInt8(ascii: "-"), bytes[next + 2] == UInt8(ascii: "-") {
                    let end = HTMLText.findCI(Array("-->".utf8), in: bytes, from: next + 3)
                    return min(limit, (end ?? limit - 3) + 3)
                }
                return skipPast(">", from: next, limit: limit)
            }
            if b == UInt8(ascii: "?") {
                return skipPast(">", from: next, limit: limit)
            }

            let closing = b == UInt8(ascii: "/")
            var j = closing ? next + 1 : next
            guard j < limit, isLetter(bytes[j]) else {
                // A bare "<" in text, such as "a < b".
                if dropped == nil { emit("<") }
                return next
            }
            let nameStart = j
            while j < limit, !HTMLText.isTagEnd(bytes[j]) { j += 1 }
            let name = String(decoding: bytes[nameStart..<j].map(HTMLText.lower), as: UTF8.self)
            let (attrs, selfClosing, end) = attributes(from: j, limit: limit)

            if closing {
                close(name)
                return end
            }
            if HTMLText.rawTextElements.contains(name) {
                let closer = Array("</\(name)".utf8)
                guard let close = HTMLText.findCI(closer, in: bytes, from: end) else { return limit }
                return min(limit, skipPast(">", from: close, limit: limit))
            }
            open(name, attrs: attrs, selfClosing: selfClosing)
            return end
        }

        mutating func open(_ name: String, attrs: [String: String], selfClosing: Bool) {
            let isVoid = HTMLText.voidElements.contains(name) || selfClosing
            if var d = dropped {
                if d.name == name && !isVoid { d.depth += 1; dropped = d }
                return
            }
            if !isVoid && (HTMLText.droppedElements.contains(name) || isHidden(attrs) || isChrome(name, attrs)) {
                dropped = (name, 1)
                return
            }

            switch name {
            case "br":
                breakLine(1)
            case "h1", "h2", "h3", "h4", "h5", "h6":
                breakLine(2)
                pendingPrefix = String(repeating: "#", count: Int(String(name.dropFirst())) ?? 2) + " "
            case "li":
                breakLine(1)
                let depth = max(0, lists.count - 1)
                var marker = "- "
                if var top = lists.last, top.ordered {
                    top.count += 1
                    lists[lists.count - 1] = top
                    marker = "\(top.count). "
                }
                pendingPrefix = String(repeating: "  ", count: depth) + marker
            case "ul", "ol":
                if lists.isEmpty { breakLine(2) } else { breakLine(1) }
                lists.append((name == "ol", 0))
            case "tr":
                breakLine(1)
                cellIndex = 0
            case "td", "th":
                if cellIndex > 0 { pendingPrefix = " | " }
                cellIndex += 1
            case "pre":
                breakLine(2)
                flush()
                out += "```\n"
                preDepth += 1
            case "code":
                if preDepth == 0 {
                    flush()
                    out += "`"
                }
            case "a":
                closeLink()
                flush()
                link = (out.utf8.count, resolve(attrs["href"]))
            default:
                if HTMLText.blockElements.contains(name) { breakLine(2) }
            }
        }

        mutating func close(_ name: String) {
            if var d = dropped {
                if d.name == name {
                    d.depth -= 1
                    dropped = d.depth == 0 ? nil : d
                }
                return
            }
            switch name {
            case "h1", "h2", "h3", "h4", "h5", "h6":
                pendingPrefix = nil
                breakLine(2)
            case "ul", "ol":
                if !lists.isEmpty { lists.removeLast() }
                breakLine(lists.isEmpty ? 2 : 1)
            case "li", "tr":
                breakLine(1)
            case "pre":
                guard preDepth > 0 else { return }
                preDepth -= 1
                if !out.hasSuffix("\n") { out += "\n" }
                out += "```"
                breakLine(2)
            case "code":
                if preDepth == 0 { out += "`" }
            case "a":
                closeLink()
            default:
                if HTMLText.blockElements.contains(name) { breakLine(2) }
            }
        }

        /// Wraps the text written since `<a>` as a Markdown link, when it is one line with a usable address.
        mutating func closeLink() {
            guard let current = link else { return }
            link = nil
            guard let href = current.href, current.start <= out.utf8.count else { return }
            let startIndex = out.utf8.index(out.utf8.startIndex, offsetBy: current.start)
            let written = out[startIndex...]
            let label = written.trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty, !label.contains("\n"), !label.contains("]") else { return }
            let leading = written.prefix { $0 == " " }
            out.replaceSubrange(startIndex..., with: "\(leading)[\(label)](\(href))")
        }

        mutating func text(_ range: Range<Int>) {
            guard dropped == nil else { return }
            let raw = String(decoding: bytes[range], as: UTF8.self)
            emit(HTMLText.decodeEntities(raw))
        }

        mutating func emit(_ s: String) {
            if preDepth > 0 {
                flush()
                out += s
                return
            }
            for c in s {
                if c.isWhitespace {
                    pendingSpace = true
                } else {
                    flush()
                    out.append(c)
                }
            }
        }

        mutating func breakLine(_ n: Int) {
            pendingBreak = max(pendingBreak, n)
            pendingSpace = false
        }

        /// Writes the breaks, space, and prefix waiting in front of the next character.
        mutating func flush() {
            if pendingBreak > 0 {
                if !out.isEmpty {
                    while out.hasSuffix(" ") { out.removeLast() }
                    let have = out.reversed().prefix { $0 == "\n" }.count
                    if have < pendingBreak { out += String(repeating: "\n", count: pendingBreak - have) }
                }
                pendingBreak = 0
                pendingSpace = false
            }
            if let prefix = pendingPrefix {
                out += prefix
                pendingPrefix = nil
                pendingSpace = false
            } else if pendingSpace {
                if !out.isEmpty && !out.hasSuffix(" ") && !out.hasSuffix("\n") { out += " " }
                pendingSpace = false
            }
        }

        mutating func finish() -> String {
            closeLink()
            let lines = out.split(separator: "\n", omittingEmptySubsequences: false)
                .map { $0.hasSuffix(" ") ? String($0.reversed().drop { $0 == " " }.reversed()) : String($0) }
            var result: [String] = []
            var blank = 0
            for line in lines where !Self.isBareMarker(line) {
                if line.isEmpty {
                    blank += 1
                    if blank > 1 { continue }
                } else {
                    blank = 0
                }
                result.append(line)
            }
            return result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // MARK: Helpers

        /// A heading, list, or table marker left with no text after it, such as "#" or "- ".
        static func isBareMarker(_ line: String) -> Bool {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return false }
            if t.allSatisfy({ $0 == "#" }) || t == "-" || t == "|" { return true }
            if t.hasSuffix("."), t.dropLast().allSatisfy(\.isNumber), t.count > 1 { return true }
            return false
        }

        func isLetter(_ b: UInt8) -> Bool {
            (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
        }

        func skipPast(_ char: Character, from: Int, limit: Int) -> Int {
            let target = char.asciiValue!
            var k = from
            while k < limit, bytes[k] != target { k += 1 }
            return min(limit, k + 1)
        }

        /// Reads attributes up to the tag's `>`, honoring quotes.
        func attributes(from start: Int, limit: Int) -> ([String: String], Bool, Int) {
            var attrs: [String: String] = [:]
            var k = start
            var selfClosing = false
            while k < limit {
                let b = bytes[k]
                if b == UInt8(ascii: ">") { return (attrs, selfClosing, k + 1) }
                if HTMLText.isSpace(b) { k += 1; continue }
                if b == UInt8(ascii: "/") { selfClosing = true; k += 1; continue }
                selfClosing = false
                let nameStart = k
                while k < limit, !HTMLText.isSpace(bytes[k]), bytes[k] != UInt8(ascii: "="), bytes[k] != UInt8(ascii: ">"), bytes[k] != UInt8(ascii: "/") { k += 1 }
                let name = String(decoding: bytes[nameStart..<k].map(HTMLText.lower), as: UTF8.self)
                while k < limit, HTMLText.isSpace(bytes[k]) { k += 1 }
                var value = ""
                if k < limit, bytes[k] == UInt8(ascii: "=") {
                    k += 1
                    while k < limit, HTMLText.isSpace(bytes[k]) { k += 1 }
                    if k < limit, bytes[k] == UInt8(ascii: "\"") || bytes[k] == UInt8(ascii: "'") {
                        let quote = bytes[k]
                        let valueStart = k + 1
                        k = valueStart
                        while k < limit, bytes[k] != quote { k += 1 }
                        value = String(decoding: bytes[valueStart..<min(k, limit)], as: UTF8.self)
                        k = min(limit, k + 1)
                    } else {
                        let valueStart = k
                        while k < limit, !HTMLText.isSpace(bytes[k]), bytes[k] != UInt8(ascii: ">") { k += 1 }
                        value = String(decoding: bytes[valueStart..<k], as: UTF8.self)
                    }
                }
                if !name.isEmpty { attrs[name] = HTMLText.decodeEntities(value) }
            }
            return (attrs, selfClosing, limit)
        }

        /// Navigation, menus, banners, and the like, by role or by class and id words.
        func isChrome(_ name: String, _ attrs: [String: String]) -> Bool {
            if HTMLText.structuralElements.contains(name) { return false }
            if let role = attrs["role"]?.lowercased(), HTMLText.chromeRoles.contains(role) { return true }
            let words = ((attrs["class"] ?? "") + " " + (attrs["id"] ?? ""))
                .lowercased()
                .split(whereSeparator: { !$0.isLetter })
                .map(String.init)
            guard !words.isEmpty else { return false }
            let wordSet = Set(words)
            if !wordSet.isDisjoint(with: HTMLText.contentWords) { return false }
            return !wordSet.isDisjoint(with: HTMLText.chromeWords)
        }

        func isHidden(_ attrs: [String: String]) -> Bool {
            if attrs["hidden"] != nil { return true }
            if attrs["aria-hidden"]?.lowercased() == "true" { return true }
            if let style = attrs["style"]?.lowercased().replacingOccurrences(of: " ", with: "") {
                if style.contains("display:none") || style.contains("visibility:hidden") { return true }
            }
            return false
        }

        /// An absolute http or https address for a link, or nil for anchors, scripts, and mail links.
        func resolve(_ href: String?) -> String? {
            guard let href = href?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !href.isEmpty, !href.hasPrefix("#"),
                  let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return nil }
            return url.absoluteString
        }
    }
}
