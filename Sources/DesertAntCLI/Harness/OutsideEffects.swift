import Foundation

/// Decides whether a command can only have changed files inside the workspace. Work is done a second
/// time only when it did, because doing it twice would send, install, or delete something twice.
///
/// Everything that isn't known to be harmless counts as an effect outside the workspace:
/// - programs that only read are fine, wherever they read;
/// - mkdir, touch, cp, mv, rm, and redirects are fine on relative paths that stay in the workspace, and in a
///   temporary folder on files that weren't there before, or that this turn made;
/// - Python is fine when the script, and every script of the workspace it imports, only imports modules
///   that can't start programs or use the network, and has no absolute paths in its text, other than to
///   such a temporary file;
/// - the tests are fine with `allowsTests`, when every Python file of the workspace passes the same check.
///   Tests that use packages, or modules that aren't in the list, don't pass it;
/// - every other program, and every other option of these, is not.
///
/// This reads the command and doesn't contain it. The user already allowed the command itself.
struct OutsideEffects {
    let root: URL
    /// The temporary folders, and the files and folders at the top of them that this turn made.
    var temporary: [String] = []
    var made: Set<String> = []
    var allowsTests = true
    /// The new ones that the command may make.
    private(set) var targets: Set<String> = []
    /// The files that the command writes, and the text of those where it can be read.
    private var written: Set<String> = []
    private var texts: [String: String] = [:]
    /// Where the command is by now, seen from the workspace. Empty at the top, and nil when nobody can tell.
    private var folder: String? = ""

    init(root: URL, temporary: [String] = [], made: Set<String> = []) {
        self.root = root
        self.temporary = temporary
        self.made = made
    }

    private static let readers: Set<String> = [
        "ls", "cat", "head", "tail", "wc", "grep", "egrep", "fgrep", "cut", "tr", "diff", "cmp", "comm", "echo", "printf", "pwd", "nl",
        "column", "paste", "md5sum", "sha256sum", "shasum", "stat", "test", "[", "true", "false", "basename", "dirname", "expr", "seq", "read",
    ]
    private static let writers: Set<String> = ["mkdir", "touch", "cp", "mv", "rm"]
    private static let modules: Set<String> = [
        "json", "re", "csv", "decimal", "datetime", "collections", "itertools", "functools", "math", "statistics", "io", "sys", "os", "pathlib",
        "string", "textwrap", "operator", "copy", "typing", "dataclasses", "enum", "fractions", "difflib", "unicodedata", "bisect", "heapq",
        "calendar", "time", "random", "tempfile", "hashlib", "traceback", "pprint", "glob", "fnmatch", "contextlib", "zoneinfo", "numbers", "__future__", "openpyxl", "ast", "inspect",
    ]
    private static let osNames: Set<String> = [
        "path", "listdir", "walk", "scandir", "getcwd", "sep", "linesep", "stat", "makedirs", "mkdir", "remove", "unlink", "rename", "replace",
    ]
    private static let keywords: Set<String> = ["do", "then", "else", "if", "elif", "while", "until", "!", "time"]
    private static let endings: Set<String> = ["done", "fi"]

    /// Why the command may have changed something outside `root`, or nil when it can't have.
    static func reason(_ command: String, root: URL) -> String? {
        var effects = OutsideEffects(root: root)
        return effects.reason(command)
    }

    mutating func reason(_ command: String) -> String? {
        #if os(Windows)
        guard WindowsShell.bash != nil else { return "a command in cmd.exe, which reads it in another way" }
        #endif
        var shell = withoutRoot(command)
        if let folder = temporary.first { shell = shell.replacing(#/\$(?:TMPDIR\b|\{TMPDIR(?::-\/tmp)?\})/#, with: folder) }
        // Only a move at the start surely happens. A later one can be skipped, or be in a part that runs on its own.
        while let move = shell.prefixMatch(of: #/\s*cd[ \t]+(['"]?)([^\s'"$;&|<>]+)\1[ \t]*(?:&&|;|\n)/#) {
            guard let path = existingFolder(String(move.2)) else { return "a move to another folder" }
            folder = path
            shell.removeSubrange(move.range)
        }
        // The text of a heredoc is no shell. A script in it is checked as a script, and other text only lands in a file.
        var sawPythonHeredoc = false
        let heredoc = #/(?m)<<-?[ \t]*(['"]?)([A-Za-z_]\w*)\1([^\n]*)\n((?s:.*?))\n?^[ \t]*\2[ \t]*$/#
        while let match = shell.firstMatch(of: heredoc) {
            let line = shell[..<match.range.lowerBound].split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
            // Reject heredoc markers hidden inside shell comments or unbalanced quotes.
            if line.contains("#")
                || line.filter({ $0 == "'" }).count % 2 != 0
                || line.filter({ $0 == "\"" }).count % 2 != 0 {
                return "shell syntax that is hard to read"
            }
            if match.1.isEmpty, match.4.contains("$(") || match.4.contains("`") { return "a command inside a text" }
            if line.contains("python") {
                sawPythonHeredoc = true
                if let reason = pythonReason(String(match.4)) { return reason }
            } else if let file = (line + match.3).firstMatch(of: #/>>?\s*(['"]?)([^\s'"<>|;&]+)\1/#) {
                // What was in the file stays part of it, because the command may run that first.
                let path = String(file.2)
                texts[path] = (text(path) ?? "") + "\n" + match.4
            }
            shell.replaceSubrange(match.range, with: String(match.3))
        }
        // Pure arithmetic expansion without command substitution or indexing evaluates to a plain number.
        while let match = shell.firstMatch(of: #/\$\(\([0-9A-Za-z_ \t+\-*\/%<>=!&|^~?:]+\)\)/#) {
            shell.replaceSubrange(match.range, with: "$x")
        }
        // A command inside another one is checked too, and what it prints is a value nobody knows yet.
        while let match = shell.firstMatch(of: #/\$\(([^()]*)\)/#) {
            guard let inner = Self.split(String(match.1)) else { return "shell syntax that is hard to read" }
            for words in inner { if let reason = reason(words: words, sawPythonHeredoc: false) { return reason } }
            shell.replaceSubrange(match.range, with: "$x")
        }
        guard let commands = Self.split(shell) else { return "shell syntax that is hard to read" }
        for words in commands { if let reason = reason(words: words, sawPythonHeredoc: sawPythonHeredoc) { return reason } }
        return nil
    }

    private mutating func reason(words all: [String], sawPythonHeredoc: Bool = false) -> String? {
        var words = ArraySlice(all), kept: [String] = []
        // Redirects can stand anywhere in a command.
        while let word = words.popFirst() {
            guard let match = word.wholeMatch(of: #/\u{1}(\d*)(>&|>>?|<)(.*)/#) else { kept.append(word); continue }
            let target = match.3.isEmpty && match.2 != ">&" ? words.popFirst() ?? "" : String(match.3)
            if match.2 == "<" || match.2 == ">&" && Int(target) != nil || target == "/dev/null" { continue }
            guard mayWrite(target) else { return "a write to \(target)" }
            written.insert(target)
        }
        while let first = kept.first {
            if Self.keywords.contains(first) || ["PYTHONDONTWRITEBYTECODE=1", "PYTHONPATH=."].contains(first) { kept.removeFirst() } else { break }
        }
        guard let program = kept.first else { return nil }
        let arguments = Array(kept.dropFirst())
        if program == "for" || Self.endings.contains(program) || Self.readers.contains(program) { return nil }
        switch program {
        case "cd":
            guard arguments.count == 1, existingFolder(arguments[0]) != nil else { return "a move to another folder" }
            folder = nil
            return nil
        case _ where Self.writers.contains(program):
            if arguments.contains(where: { $0 == "-t" || $0.hasPrefix("-t") || $0 == "--target-directory" || $0.hasPrefix("--target-directory=") }) {
                return "\(program) with target directory flag"
            }
            return changes(program, arguments.filter { !$0.hasPrefix("-") }) ? nil : "\(program) outside the workspace"
        case "sort":
            return arguments.contains { $0.hasPrefix("-o") || $0.hasPrefix("--output") } ? "sort into a file" : nil
        case "uniq":
            return arguments.filter { !$0.hasPrefix("-") }.count > 1 ? "uniq into a file" : nil
        case "find":
            let risky = ["-delete", "-exec", "-execdir", "-ok", "-okdir", "-fprint", "-fprint0", "-fprintf", "-fls"]
            return arguments.contains { risky.contains($0) } ? "find with a command" : nil
        case "sed":
            let scripts = arguments.filter { !$0.hasPrefix("-") }
            let isPlain = scripts.first.map(Self.isPlainSedScript) ?? false
            return isPlain && arguments.allSatisfy { !$0.hasPrefix("-") || ["-n", "-E", "-r", "-nE", "-En"].contains($0) } ? nil : "sed that may write"
        case "awk":
            return arguments.contains {
                $0.contains("system") || $0.contains(">") || $0.contains("|") || $0.contains("getline")
                    || $0.hasPrefix("-f") || $0.hasPrefix("--file")
                    || $0 == "-i" || $0.hasPrefix("-i") || $0.hasPrefix("--include")
                    || $0 == "-l" || $0.hasPrefix("-l") || $0.hasPrefix("--load")
                    || $0 == "-E"
            } ? "awk that may write" : nil
        case "git":
            return WorkspaceRunner.isReadOnlySafeCommand(kept) ? nil : "a Git command"
        case "python3", "python":
            return pythonReason(arguments: arguments, sawPythonHeredoc: sawPythonHeredoc)
        default:
            return "the program \(program.prefix(40))"
        }
    }

    /// Whether mkdir, touch, cp, mv, or rm only changes what it may.
    private mutating func changes(_ program: String, _ paths: [String]) -> Bool {
        guard !paths.isEmpty else { return false }
        switch program {
        case "rm":
            return paths.allSatisfy(mayRemove)
        case "mkdir", "touch": return paths.allSatisfy { mayWrite($0) }
        default:
            guard paths.count > 1, let last = paths.last else { return false }
            written.formUnion(paths)
            return (program == "cp" || paths.dropLast().allSatisfy(mayRemove)) && mayWrite(last)
        }
    }

    private static func isPlainSedScript(_ script: String) -> Bool {
        if script.wholeMatch(of: #/[0-9,$;p ]+/#) != nil { return true }
        guard script.first == "s", script.count >= 4 else { return false }
        let rest = script.dropFirst()
        let sep = rest.first!
        guard sep != "\\", !sep.isWhitespace else { return false }
        var parts = 0
        var escaped = false
        var idx = rest.index(after: rest.startIndex)
        while idx < rest.endIndex {
            let ch = rest[idx]
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == sep {
                parts += 1
                if parts == 2 {
                    let flags = rest[rest.index(after: idx)...]
                    return flags.allSatisfy { "gpI0123456789".contains($0) }
                }
            }
            idx = rest.index(after: idx)
        }
        return false
    }

    // MARK: - Python

    private mutating func pythonReason(arguments: [String], sawPythonHeredoc: Bool = false) -> String? {
        var rest = ArraySlice(arguments)
        while let first = rest.first, ["-I", "-B", "-u", "-S", "-s", "-E"].contains(first) { rest.removeFirst() }
        if ["--version", "-V"].contains(rest.first ?? "") { return nil }
        guard let first = rest.popFirst(), first != "-" else {
            return sawPythonHeredoc ? nil : "python reading standard input"
        }
        if first == "-c" {
            guard let code = rest.first else { return "python -c without code" }
            if code.contains("$x") { return "command substitution inside python -c" }
            return pythonReason(code) ?? argumentsReason(rest.dropFirst())
        }
        if first == "-m", rest.first == "unittest", allowsTests { return testsReason(rest.dropFirst()) }
        if first == "-m" { return ["json.tool", "py_compile"].contains(rest.first ?? "") ? argumentsReason(rest.dropFirst()) : "a Python module" }
        guard !first.hasPrefix("-"), inside(first) != nil || mayRemove(first), !written.contains(first) || texts[first] != nil, let source = text(first) else { return "a script that can't be read" }
        return pythonReason(source, folder: (first as NSString).deletingLastPathComponent) ?? argumentsReason(rest)
    }

    /// Tests are found by their name, so any file can be one.
    private mutating func testsReason(_ arguments: ArraySlice<String>) -> String? {
        guard folder == "", written.isEmpty, arguments.allSatisfy({ $0.wholeMatch(of: #/-[vqbf]+|discover|-[sp]|\.|[\w*]+(\.[\w*]+)*/#) != nil }) else { return "tests with other options" }
        guard let files = FileManager.default.enumerator(atPath: root.path) else { return "tests that can't be read" }
        var count = 0
        for case let file as String in files where file.hasSuffix(".py") {
            count += 1
            guard count <= 100, let source = text(file) else { return "tests that can't be read" }
            if let reason = pythonReason(source, folder: (file as NSString).deletingLastPathComponent) { return reason }
        }
        return nil
    }

    private mutating func argumentsReason(_ arguments: ArraySlice<String>) -> String? {
        arguments.allSatisfy { $0.hasPrefix("-") && !$0.contains("/") || mayWrite($0) } ? nil : "a script with a path outside the workspace"
    }

    private mutating func pythonReason(_ raw: String, folder scripts: String? = nil, seen: Set<String> = []) -> String? {
        var source = withoutRoot(raw)
        let banned = #"(?<![.\w])(?:exec|eval|compile|__import__|getattr|setattr|globals|vars|breakpoint)\b|__(?:import|builtins|subclasses|loader|globals|bases|mro)__|sys\.modules|\.expanduser|\.home\(|\.parents\b|\.parent\.parent\b|gettempdir|(?<![=!<>])=[ \t]*(?:os|sys)\b|["']\/["'][ \t]*\+|\bos\.sep\b|\binspect\.(?!getsource\b|signature\b|getdoc\b|isclass\b|isfunction\b)|from\s+inspect\b|\binspect\s+as\b"#
        var names: [String] = []
        for match in source.matches(of: #/__import__\(\s*["']([\w.]+)["']\s*\)/#).reversed() {
            guard match.1 != "os", match.1 != "sys" else { break }
            names.append(String(match.1))
            source.replaceSubrange(match.range, with: "x")
        }
        // A field with a fixed name is no way around the list, unless it could be one of os.
        for match in source.matches(of: #/\bgetattr\(\s*(\w+)\s*,\s*["']([A-Za-z]\w*)["']/#).reversed() where match.1 != "os" && match.1 != "sys" {
            guard match.2.prefixMatch(of: #/system|popen|exec|spawn|posix|fork|kill|modules/#) == nil else { break }
            source.replaceSubrange(match.range, with: "(x")
        }
        if let range = source.range(of: banned, options: .regularExpression) { return "\(source[range]) in a script" }
        for match in source.matches(of: #/["'](\/[^"'\n]*)["']/#).reversed() where top(String(match.1)) != nil {
            guard mayWrite(String(match.1)) else { return "a temporary file that was there already" }
            source.replaceSubrange(match.range, with: "'x'")
        }
        // A path such as ../close.json is fine in a folder of the workspace.
        for match in source.matches(of: #/["']((?:\.\.\/)+)([\w.-]+(?:\/[\w.-]+)*)["']/#).reversed() {
            let up = match.1.split(separator: "/").count, down = match.2.split(separator: "/")
            if down.count >= up, !down.contains(".."), inside(String(match.1 + match.2)) != nil { source.replaceSubrange(match.range, with: "'x'") }
        }
        if source.contains(#/["'](?:\/[A-Za-z]|~|[A-Za-z]:\\)|["'\/]\.\.["'\/]/#) { return "a path outside the workspace in a script" }
        #if os(Windows)
        if source.contains(#/["'](?:[A-Za-z]:|\\\\)/#) { return "a path outside the workspace in a script" }
        #endif
        for match in source.matches(of: #/\bos\.(\w+)/#) where !Self.osNames.contains(String(match.1)) { return "os.\(match.1) in a script" }

        for match in source.matches(of: #/(?:^|[\n;:])[ \t]*from[ \t]+([\w.]+)[ \t]+import[ \t]+([^\n;]+)/#) {
            names.append(String(match.1))
            if match.1 == "os", match.2.split(whereSeparator: { ", ()".contains($0) }).contains(where: { !Self.osNames.contains(String($0)) }) { return "os in a script" }
        }
        for match in source.matches(of: #/(?:^|[\n;:])[ \t]*import[ \t]+([^\n;#]+)/#) {
            for part in match.1.split(separator: ",") {
                let words = part.split(whereSeparator: \.isWhitespace).map(String.init)
                guard let name = words.first else { continue }
                if name == "os" || name == "sys", words.count > 1 { return "\(name) under another name in a script" }
                names.append(name)
            }
        }
        for name in names {
            let top = String(name.split(separator: ".").first ?? "")
            let prefix = scripts.map { $0.isEmpty ? "" : $0 + "/" } ?? ""
            let candidates = [
                prefix + top + ".py",
                top + ".py",
                prefix + top + "/__init__.py",
                top + "/__init__.py",
            ]
            // A file or package in the workspace comes before the stdlib module with the same name.
            if let hit = candidates.compactMap({ path in text(path).map { (path, $0) } }).first {
                guard !seen.contains(hit.0), seen.count < 20 else { continue }
                let nextFolder = (hit.0 as NSString).deletingLastPathComponent
                if let reason = pythonReason(hit.1, folder: nextFolder, seen: seen.union([hit.0])) { return reason }
            } else if !Self.modules.contains(top), !(allowsTests && top == "unittest") {
                return "the Python module \(top.prefix(40))"
            }
        }
        return nil
    }

    // MARK: - Helpers

    /// On Windows, `C:/Users`, `C:notes`, and `\\server` lead out of the folder, and none of them starts with a slash.
    private static func leavesOnWindows(_ path: String) -> Bool {
        #if os(Windows)
        return path.contains(":") || path.contains("\\")
        #else
        return false
        #endif
    }

    private func text(_ file: String) -> String? {
        guard folder != nil || file.hasPrefix("/") else { return nil }
        if let text = texts[file] { return text }
        guard let path = inside(file) else { return top(file) == nil ? nil : try? String(contentsOfFile: file, encoding: .utf8) }
        return try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func replacingPath(_ path: String, with other: String, in text: String) -> String {
        text.replacingOccurrences(
            of: NSRegularExpression.escapedPattern(for: path) + #"(?=$|[^A-Za-z0-9._-])"#,
            with: NSRegularExpression.escapedTemplate(for: other),
            options: .regularExpression
        )
    }

    private func withoutRoot(_ text: String) -> String {
        var out = Self.replacingPath(root.path, with: ".", in: text)
        let resolved = root.resolvingSymlinksInPath().path
        if resolved != root.path {
            out = Self.replacingPath(resolved, with: ".", in: out)
        }
        return out
    }

    /// The file or folder at the top of a temporary folder that a path leads to: the one that's new, or one of
    /// them when they all exist.
    private func top(_ path: String) -> String? {
        guard path.wholeMatch(of: #/[\w.\/+-]+/#) != nil, !path.split(separator: "/").contains("..") else { return nil }
        let tops = temporary.compactMap { folder in
            path.hasPrefix(folder + "/") ? path.dropFirst(folder.count).split(separator: "/").first.map { folder + "/" + $0 } : nil
        }
        return tops.first { made.contains($0) || targets.contains($0) || !Self.exists($0) } ?? tops.first
    }

    static func exists(_ path: String) -> Bool { (try? FileManager.default.attributesOfItem(atPath: path)) != nil }

    /// A temporary file may be new, or one that this turn made. Another program may still need any other.
    private mutating func mayWrite(_ path: String) -> Bool {
        if inside(path) != nil { return true }
        guard let top = top(path) else { return false }
        if made.contains(top) || targets.contains(top) { return true }
        guard !Self.exists(top) else { return false }
        targets.insert(top)
        return true
    }

    private func mayRemove(_ path: String) -> Bool {
        inside(path) != nil || top(path).map { made.contains($0) || targets.contains($0) } ?? false
    }

    /// The path from the top of the workspace, or nil when it leads out of it.
    private func inside(_ path: String) -> String? {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !path.contains("$"), !Self.leavesOnWindows(path) else { return nil }
        guard var parts = folder?.split(separator: "/") else { return path.split(separator: "/").contains("..") ? nil : path }
        for part in path.split(separator: "/") where part != "." {
            if part != ".." { parts.append(part) } else if parts.popLast() == nil { return nil }
        }
        let joined = parts.joined(separator: "/")
        let candidate = root.appendingPathComponent(joined)
        if Self.exists(candidate.path) {
            let canonicalRoot = root.resolvingSymlinksInPath().path
            let canonicalTarget = candidate.resolvingSymlinksInPath().path
            guard canonicalTarget == canonicalRoot || canonicalTarget.hasPrefix(canonicalRoot + "/") else {
                return nil
            }
        }
        return joined
    }

    private func existingFolder(_ path: String) -> String? {
        guard let path = inside(path) else { return nil }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory) && isDirectory.boolValue ? path : nil
    }

    /// The words of every command in a line of shell, or nil when it runs a command inside another one.
    /// A redirect gets a mark in front, so that a quoted `>` isn't mistaken for one.
    private static func split(_ shell: String) -> [[String]]? {
        var commands: [[String]] = [], words: [String] = [], word = "", hasWord = false
        func endWord() { if hasWord { words.append(word) }; word = ""; hasWord = false }
        func endCommand() { endWord(); if !words.isEmpty { commands.append(words) }; words = [] }
        let text = Array(shell.replacingOccurrences(of: "\\\n", with: " "))
        guard !text.contains("\u{1}") else { return nil }
        var i = 0
        while i < text.count {
            let c = text[i], next = i + 1 < text.count ? text[i + 1] : " "
            switch c {
            case "'":
                guard let end = text[(i + 1)...].firstIndex(of: "'") else { return nil }
                word += String(text[(i + 1)..<end]); hasWord = true; i = end
            case "\"":
                hasWord = true; i += 1
                while i < text.count, text[i] != "\"" {
                    if text[i] == "`" || text[i] == "$" && i + 1 < text.count && text[i + 1] == "(" { return nil }
                    if text[i] == "\\", i + 1 < text.count, "\"\\$`".contains(text[i + 1]) { i += 1 }
                    word.append(text[i]); i += 1
                }
                guard i < text.count else { return nil }
            case "\\": word.append(next); hasWord = true; i += 1
            case "`", "(", ")", "{", "}": return nil
            case "$" where next == "(" || next == "{": return nil
            case "#" where !hasWord:
                while i + 1 < text.count, text[i + 1] != "\n" { i += 1 }
            case "&" where next == ">": return nil
            case "\n", ";", "|", "&": endCommand()
            case ">", "<":
                var mark = "\u{1}"
                if !word.isEmpty, word.allSatisfy(\.isNumber) { mark += word; word = ""; hasWord = false } else { endWord() }
                mark.append(c)
                if c == "<", next == "<" || next == "(" { return nil }
                if c == ">", next == ">" || next == "&" { mark.append(next); i += 1 }
                if c == ">", next == "(" { return nil }
                word = mark; hasWord = true
                while i + 1 < text.count, text[i + 1] == " " { i += 1 }
            case _ where c.isWhitespace: endWord()
            default: word.append(c); hasWord = true
            }
            i += 1
        }
        endCommand()
        return commands
    }
}
