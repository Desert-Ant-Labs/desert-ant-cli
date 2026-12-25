import Foundation

/// The shell that runs commands on Windows. Models write commands for a Unix shell, and Git for Windows brings one.
/// Without it, commands run in cmd.exe.
enum WindowsShell {
    #if os(Windows)
    /// Never the `bash.exe` in System32, which starts Linux in a virtual machine.
    static let bash: String? = {
        let env = ProcessInfo.processInfo.environment
        func variable(_ name: String) -> String? { env.first { $0.key.uppercased() == name }?.value }
        var folders = [variable("PROGRAMFILES"), variable("LOCALAPPDATA").map { $0 + "\\Programs" }, variable("PROGRAMFILES(X86)")]
            .compactMap { $0.map { $0 + "\\Git" } }
        if let git = SearchPath.find("git"), git.dropFirst().hasPrefix(":") {
            folders.insert(contentsOf: roots(ofGit: git), at: 0)
        }
        return folders.map { $0 + "\\bin\\bash.exe" }.first { FileManager.default.fileExists(atPath: $0) }
    }()

    /// Python from python.org has no `python3`.
    static let prelude: String = {
        let isReal = { (name: String) in SearchPath.find(name).map(isInstalledPython) ?? false }
        guard !isReal("python3"), isReal("python") else { return "" }
        return "python3() { python \"$@\"; }; "
    }()

    static let note = bash != nil
        ? " The computer runs Windows. Commands run in Git Bash, so use Unix commands and forward slashes in paths."
        : " The computer runs Windows. Commands run in cmd.exe, so use Windows commands, and `python` instead of `python3`."
    #else
    static let note = ""
    #endif

    /// Windows has a `python3` that only opens the Store. A path without a drive could lead into the working folder.
    static func isInstalledPython(_ path: String) -> Bool {
        path.dropFirst().hasPrefix(":") && !path.lowercased().contains("windowsapps")
    }

    /// `git.exe` is in `cmd`, `bin`, or `mingw64\\bin` of the folder that has `bin\\bash.exe`.
    static func roots(ofGit path: String) -> [String] {
        var parts = path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        var found: [String] = []
        while parts.count > 2, found.count < 3 {
            parts.removeLast()
            if found.isEmpty { parts.removeLast() }
            found.append(parts.joined(separator: "\\"))
        }
        return found
    }
}
