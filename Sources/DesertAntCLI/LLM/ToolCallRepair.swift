import Foundation

/// Small slips in how a model writes a tool call. The call itself is clear, so dropping it would
/// only leave the client with text where it expects a call.
enum ToolCallRepair {
    /// The tool a name stands for, or nil when it's none of them. Muse Glimmer writes a namespace in
    /// front of a tool that has none, such as `bash.exec` or `functions.read`.
    static func toolName(_ name: String, allowed: Set<String>?) -> String? {
        guard let allowed else { return name }
        if allowed.contains(name) { return name }
        guard !allowed.isEmpty else { return nil }
        let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        return [parts[1], parts[0]].first(where: allowed.contains)
    }

    /// Escapes the line breaks and tabs inside JSON strings. Ministral 3 writes the text of a file as is.
    static func escapingControlCharacters(inJSON text: String) -> String {
        var out = "", inString = false, escaped = false
        for scalar in text.unicodeScalars {
            if inString, !escaped, scalar.value < 0x20 {
                out += scalar == "\n" ? "\\n" : scalar == "\t" ? "\\t" : scalar == "\r" ? "\\r" : String(format: "\\u%04x", scalar.value)
                continue
            }
            if escaped { escaped = false } else if scalar == "\\" { escaped = inString } else if scalar == "\"" { inString.toggle() }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    /// Removes trailing commas before `}` or `]` outside strings, and appends missing closing
    /// braces/brackets at the end of a truncated JSON object.
    static func repairingJSONObject(_ raw: String) -> String {
        let escapedCtrl = escapingControlCharacters(inJSON: raw)
        let noTrailing = stripTrailingCommas(in: escapedCtrl)
        if isValidJSONObject(noTrailing) { return noTrailing }
        let closed = closeUnbalancedJSON(noTrailing)
        if isValidJSONObject(closed) { return closed }
        let fixedQuotes = escapeUnescapedInnerQuotes(in: closed)
        if isValidJSONObject(fixedQuotes) { return fixedQuotes }
        let closedAfterQuotes = closeUnbalancedJSON(stripTrailingCommas(in: fixedQuotes))
        return closedAfterQuotes
    }

    /// Closes an unclosed trailing `<function=...>` or `<atem:invoke ...>` block at the end of a
    /// reply when all of its parameters already closed cleanly and no prose follows.
    static func closingTrailingXMLCall(_ text: String) -> String {
        var out = text
        if let fnOpen = out.range(of: "<function=", options: .backwards),
           out.range(of: "</function>", range: fnOpen.upperBound..<out.endIndex) == nil,
           let lastParamClose = out.range(of: "</parameter>", options: .backwards, range: fnOpen.upperBound..<out.endIndex) {
            let tail = String(out[lastParamClose.upperBound...])
            let strippedTail = tail
                .replacingOccurrences(of: "</tool_call>", with: "")
                .replacingOccurrences(of: "<|im_end|>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if strippedTail.isEmpty {
                if let toolClose = out.range(of: "</tool_call>", range: lastParamClose.upperBound..<out.endIndex) {
                    out.insert(contentsOf: "\n</function>\n", at: toolClose.lowerBound)
                } else {
                    out += "\n</function>"
                }
            }
        }
        if let atemOpen = out.range(of: "<atem:invoke", options: .backwards),
           out.range(of: "</atem:invoke>", range: atemOpen.upperBound..<out.endIndex) == nil,
           let lastParamClose = out.range(of: "</atem:parameter>", options: .backwards, range: atemOpen.upperBound..<out.endIndex) {
            let tail = String(out[lastParamClose.upperBound...])
            let strippedTail = tail
                .replacingOccurrences(of: "</atem:function_calls>", with: "")
                .replacingOccurrences(of: "<|eot|>", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if strippedTail.isEmpty {
                if let fcClose = out.range(of: "</atem:function_calls>", range: lastParamClose.upperBound..<out.endIndex) {
                    out.insert(contentsOf: "\n</atem:invoke>\n", at: fcClose.lowerBound)
                } else {
                    out += "\n</atem:invoke>"
                }
            }
        }
        return out
    }

    private static func isValidJSONObject(_ s: String) -> Bool {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return false }
        return obj is [String: Any]
    }

    private static func stripTrailingCommas(in text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var inString = false, escaped = false
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if inString {
                out.append(ch)
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                i = text.index(after: i)
                continue
            }
            if ch == "\"" {
                inString = true
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if ch == "," {
                var look = text.index(after: i)
                while look < text.endIndex, text[look].isWhitespace { look = text.index(after: look) }
                if look < text.endIndex, text[look] == "}" || text[look] == "]" {
                    i = text.index(after: i)
                    continue
                }
            }
            out.append(ch)
            i = text.index(after: i)
        }
        return out
    }

    /// Escapes quotes that appear inside JSON string values when they are not followed by a valid
    /// JSON structural delimiter (`,`, `}`, `]`, `:`, or end of input).
    private static func escapeUnescapedInnerQuotes(in text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 16)
        var inString = false, escaped = false
        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if !inString {
                if ch == "\"" { inString = true }
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if escaped {
                escaped = false
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if ch == "\\" {
                escaped = true
                out.append(ch)
                i = text.index(after: i)
                continue
            }
            if ch == "\"" {
                var look = text.index(after: i)
                while look < text.endIndex, text[look].isWhitespace { look = text.index(after: look) }
                let endsString: Bool
                if look >= text.endIndex {
                    endsString = true
                } else {
                    let next = text[look]
                    if next == ":" || next == "}" || next == "]" {
                        endsString = true
                    } else if next == "," {
                        // A comma closes the string only if followed by a key `"..."` or value start / `]` / `}`.
                        var afterComma = text.index(after: look)
                        while afterComma < text.endIndex, text[afterComma].isWhitespace { afterComma = text.index(after: afterComma) }
                        if afterComma >= text.endIndex {
                            endsString = true
                        } else {
                            let c = text[afterComma]
                            endsString = c == "\"" || c == "{" || c == "[" || c == "]" || c == "}" || c == "-" || c.isNumber || c == "t" || c == "f" || c == "n"
                        }
                    } else {
                        endsString = false
                    }
                }
                if endsString {
                    inString = false
                    out.append(ch)
                } else {
                    out += "\\\""
                }
                i = text.index(after: i)
                continue
            }
            out.append(ch)
            i = text.index(after: i)
        }
        return out
    }

    private static func closeUnbalancedJSON(_ text: String) -> String {
        var stack: [Character] = []
        var inString = false, escaped = false
        for ch in text {
            if inString {
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inString = false }
                continue
            }
            if ch == "\"" { inString = true }
            else if ch == "{" { stack.append("}") }
            else if ch == "[" { stack.append("]") }
            else if ch == "}" || ch == "]" {
                if stack.last == ch { stack.removeLast() }
            }
        }
        guard !inString, !stack.isEmpty, stack.count <= 4 else { return text }
        return text + String(stack.reversed())
    }

    /// Closes a thought that ends in a tool call. DiffusionGemma goes from thinking straight to the call.
    static func closingThoughtBeforeCall(_ text: String) -> String {
        let open = "<|tool_call>", close = "<tool_call|>"
        guard let thought = text.range(of: "<|channel>thought", options: .backwards),
              text.range(of: "<channel|>", range: thought.upperBound..<text.endIndex) == nil,
              let end = text.range(of: close, options: .backwards), end.lowerBound > thought.upperBound else { return text }
        let rest = text[end.upperBound...].replacingOccurrences(of: "<|tool_response>", with: "").replacingOccurrences(of: "<turn|>", with: "")
        guard rest.allSatisfy(\.isWhitespace) else { return text }
        // The calls at the very end, one after another. A call the model only thinks about stays a thought.
        var start = end.lowerBound
        while let call = text.range(of: open, options: .backwards, range: thought.upperBound..<start) {
            start = call.lowerBound
            guard let earlier = text.range(of: close, options: .backwards, range: thought.upperBound..<start),
                  text[earlier.upperBound..<start].allSatisfy(\.isWhitespace) else { break }
            start = earlier.lowerBound
        }
        guard start != end.lowerBound else { return text }
        return text[..<start] + "<channel|>" + text[start...]
    }
}
