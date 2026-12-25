import Foundation

/// Small helpers that work with and without Ant Stride.

/// A tool result as it goes into the conversation. Text from a file or a page must not be able to end
/// its own block, because what follows would look like it came from the user.
enum ToolBlock {
    static func text(name: String, id: String, body: String) -> String {
        "<tool_response name=\"\(name)\" id=\"\(id)\">\n\(contained(body))\n</tool_response>"
    }

    static func text(_ call: ParsedToolCall, _ body: String) -> String {
        text(name: call.name, id: call.id, body: body)
    }

    static func contained(_ body: String) -> String {
        var out = body.replacingOccurrences(of: "</tool_response", with: "<\\/tool_response")
            .replacingOccurrences(of: "\n<tool_response", with: "\n <tool_response")
        if out.hasPrefix("<tool_response") {
            out = " " + out
        }
        return out
    }
}

/// Plain file-extension classifier for workspace profiling and local file validators.
enum FileKind {
    static let codeExtensions: Set<String> = [
        "swift", "ts", "tsx", "js", "jsx", "mjs", "cjs", "py", "rs", "go", "c", "cc", "cpp",
        "h", "hpp", "m", "mm", "metal", "cu", "cuh", "comp", "java", "kt", "kts", "rb", "php",
        "cs", "zig", "sh", "bash", "zsh", "sql", "html", "css", "scss", "vue", "svelte",
    ]

    static func type(of file: String) -> String { (file as NSString).pathExtension.lowercased() }
    static func isCode(_ file: String) -> Bool { codeExtensions.contains(type(of: file)) }
    static func isText(_ file: String) -> Bool { ["md", "markdown", "txt"].contains(type(of: file)) }
    static func isWorkbook(_ file: String) -> Bool { ["xlsx", "xlsm"].contains(type(of: file)) }
}

/// Client-side thinking token counter for servers that don't enforce `max_reasoning_tokens`.
final class ThinkingLimit: @unchecked Sendable {
    private let lock = NSLock()
    let isEnabled: Bool
    private let characters: Int
    private var count = 0
    private var hasActed = false

    init(isEnabled: Bool, tokens: Int) {
        self.isEnabled = isEnabled
        characters = tokens * 36 / 7
    }

    func addThinking(_ text: String) {
        lock.withLock { count += text.count }
    }

    func markActed() {
        lock.withLock { hasActed = true }
    }

    var isReached: Bool {
        lock.withLock { isEnabled && !hasActed && count >= characters }
    }
}

/// Small formatting and argument extraction helpers for CLI UI and host snapshots.
enum CLIHarnessFormatting {
    static let checkFolderPrefix = "da-check-"

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + ", and " + items.last!
        }
    }

    static func command(in arguments: ToolJSONValue) -> String {
        guard case .object(let fields) = arguments, case .string(let command)? = fields["command"] else { return "" }
        return command
    }
}
