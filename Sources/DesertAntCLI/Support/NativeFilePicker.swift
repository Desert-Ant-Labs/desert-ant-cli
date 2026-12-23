import Foundation

/// Cross-platform native OS folder and multi-file picker plus safe local directory listing
/// for the Working Folder navigator in Web Chat and interactive CLI `/dir` & `/file` pickers.
enum NativeFilePicker {
    private static let pickerLock = NSLock()

    struct DirectoryItem: Codable, Sendable, Equatable {
        let name: String
        let path: String
        let hasGit: Bool
        let isCurrent: Bool
    }

    struct Breadcrumb: Codable, Sendable, Equatable {
        let name: String
        let path: String
    }

    struct DirectoryListing: Codable, Sendable, Equatable {
        let currentPath: String
        let parentPath: String?
        let canConnectWritable: Bool
        let breadcrumbs: [Breadcrumb]
        let directories: [DirectoryItem]
        let truncated: Bool
    }

    static var isSupported: Bool {
        #if os(macOS)
        return FileManager.default.isExecutableFile(atPath: "/usr/bin/osascript")
        #elseif os(Windows)
        return true
        #else
        let env = ProcessInfo.processInfo.environment
        let hasDisplay = !(env["DISPLAY"] ?? "").isEmpty || !(env["WAYLAND_DISPLAY"] ?? "").isEmpty
        guard hasDisplay else { return false }
        return resolveLinuxPickerBinary("zenity") != nil || resolveLinuxPickerBinary("kdialog") != nil
        #endif
    }

    private static let pickerTimeoutSeconds: TimeInterval = 120

    private static func runWithTimeout(_ proc: Process, timeout: TimeInterval = pickerTimeoutSeconds) throws -> Bool {
        let done = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in done.signal() }
        try proc.run()
        if done.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = done.wait(timeout: .now() + 2)
            return false
        }
        return true
    }

    #if !os(macOS) && !os(Windows)
    private static func resolveLinuxPickerBinary(_ name: String) -> String? {
        let direct = "/usr/bin/\(name)"
        if FileManager.default.isExecutableFile(atPath: direct) { return direct }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in pathEnv.split(separator: ":") {
            let candidate = String(dir) + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
    #endif

    static var platformPickerLabel: String {
        #if os(macOS)
        return "Finder"
        #elseif os(Windows)
        return "Explorer"
        #else
        return "File Picker"
        #endif
    }

    /// Formats an absolute path using `~` when inside the current user's home folder.
    static func formatDisplayPath(_ rawPath: String) -> String {
        var cleaned = rawPath.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        while cleaned.count > 1 && (cleaned.hasSuffix("/") || cleaned.hasSuffix("\\")) {
            cleaned.removeLast()
        }
        guard !cleaned.isEmpty else { return cleaned }
        let home = URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        let normPicked = WorkspaceScope.normalizedPathKey(cleaned)
        let normHome = WorkspaceScope.normalizedPathKey(home)
        if normPicked == normHome {
            return "~"
        }
        if normPicked.hasPrefix(normHome + "/") {
            #if os(Windows)
            let sep = "\\"
            #else
            let sep = "/"
            #endif
            return "~" + sep + String(cleaned.dropFirst(home.count + 1))
        }
        return cleaned
    }

    /// Escapes a string literal for safe inclusion inside AppleScript double quotes.
    static func escapeAppleScriptString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    /// Opens the host OS native folder picker (macOS Finder, Linux zenity/kdialog, Windows
    /// FolderBrowserDialog). Returns `nil` when the user cancels.
    static func pickFolder(
        prompt: String = "Choose a working folder for Desert Ant",
        defaultDirectory: String? = nil
    ) throws -> String? {
        guard pickerLock.try() else {
            throw RunError("A file picker dialog is already open.")
        }
        defer { pickerLock.unlock() }

        let initialDir = resolvedExistingDirectory(defaultDirectory)
        let trimNewlines: (String) -> String = { s in
            s.trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
        }

        #if os(macOS)
        let escapedPrompt = escapeAppleScriptString(prompt)
        let defaultClause: String
        if let dir = initialDir {
            defaultClause = " default location POSIX file \"\(escapeAppleScriptString(dir))\""
        } else {
            defaultClause = ""
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = [
            "-e", "try",
            "-e", "POSIX path of (choose folder with prompt \"\(escapedPrompt)\"\(defaultClause))",
            "-e", "on error number -128",
            "-e", "return \"\"",
            "-e", "end try",
        ]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        guard try runWithTimeout(proc) else {
            throw RunError("Folder picker timed out.")
        }
        guard proc.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RunError(msg.isEmpty ? "Could not open macOS folder picker." : msg)
        }
        var picked = trimNewlines(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        while picked.count > 1 && picked.hasSuffix("/") { picked.removeLast() }
        return picked.isEmpty ? nil : picked
        #elseif os(Windows)
        // Pass prompt and initial directory via environment variables so Unicode curly quotes
        // or shell metacharacters in paths can never break out of PowerShell string literals.
        let script = """
        Add-Type -AssemblyName System.Windows.Forms
        $d = New-Object System.Windows.Forms.FolderBrowserDialog
        if ($env:DA_PICKER_PROMPT) { $d.Description = $env:DA_PICKER_PROMPT }
        if ($env:DA_PICKER_DIR) { $d.SelectedPath = $env:DA_PICKER_DIR }
        if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { Write-Output $d.SelectedPath }
        """
        let sysRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let psPath = sysRoot + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: psPath)
        proc.arguments = ["-NoProfile", "-NonInteractive", "-STA", "-Command", script]
        var env = ProcessInfo.processInfo.environment
        env["DA_PICKER_PROMPT"] = prompt
        env["DA_PICKER_DIR"] = initialDir ?? ""
        proc.environment = env
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        guard try runWithTimeout(proc) else { return nil }
        guard proc.terminationStatus == 0 else { return nil }
        let picked = trimNewlines(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
        return picked.isEmpty ? nil : picked
        #else
        guard isSupported else {
            throw RunError("No graphical folder picker found (requires a desktop session with zenity or kdialog, or type a folder path).")
        }
        var zenityArgs = ["--file-selection", "--directory", "--title=\(prompt)"]
        if let dir = initialDir {
            zenityArgs.append("--filename=\(dir.hasSuffix("/") ? dir : dir + "/")")
        }
        let kdialogStart = initialDir ?? userHomeDirectory()
        var candidates: [(String, [String])] = []
        if let z = resolveLinuxPickerBinary("zenity") { candidates.append((z, zenityArgs)) }
        if let k = resolveLinuxPickerBinary("kdialog") { candidates.append((k, ["--getexistingdirectory", kdialogStart, "--title", prompt])) }
        for (bin, args) in candidates {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = args
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            guard try runWithTimeout(proc) else { return nil }
            if proc.terminationStatus == 1 { return nil }
            if proc.terminationStatus == 0 {
                var picked = trimNewlines(String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
                while picked.count > 1 && picked.hasSuffix("/") { picked.removeLast() }
                return picked.isEmpty ? nil : picked
            }
        }
        throw RunError("No graphical folder picker found (install zenity or kdialog, or type a folder path).")
        #endif
    }

    /// Opens the host OS native file picker (supporting multi-select by default).
    /// Returns an empty array when the user cancels.
    static func pickFiles(
        prompt: String = "Choose files to attach",
        defaultDirectory: String? = nil,
        allowMultiple: Bool = true
    ) throws -> [String] {
        guard pickerLock.try() else {
            throw RunError("A file picker dialog is already open.")
        }
        defer { pickerLock.unlock() }

        let initialDir = resolvedExistingDirectory(defaultDirectory)

        #if os(macOS)
        let escapedPrompt = escapeAppleScriptString(prompt)
        let defaultClause: String
        if let dir = initialDir {
            defaultClause = " default location POSIX file \"\(escapeAppleScriptString(dir))\""
        } else {
            defaultClause = ""
        }
        let multiClause = allowMultiple ? " with multiple selections allowed" : ""
        let scriptLines: [String]
        if allowMultiple {
            scriptLines = [
                "try",
                "set chosen to choose file with prompt \"\(escapedPrompt)\"\(defaultClause)\(multiClause)",
                "set outLines to {}",
                "repeat with f in chosen",
                "set end of outLines to POSIX path of f",
                "end repeat",
                "set AppleScript's text item delimiters to linefeed",
                "return outLines as text",
                "on error number -128",
                "return \"\"",
                "end try",
            ]
        } else {
            scriptLines = [
                "try",
                "return POSIX path of (choose file with prompt \"\(escapedPrompt)\"\(defaultClause))",
                "on error number -128",
                "return \"\"",
                "end try",
            ]
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = scriptLines.flatMap { ["-e", $0] }
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        guard try runWithTimeout(proc) else {
            throw RunError("File picker timed out.")
        }
        guard proc.terminationStatus == 0 else {
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw RunError(msg.isEmpty ? "Could not open macOS file picker." : msg)
        }
        let raw = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return parsePickedPaths(raw)
        #elseif os(Windows)
        let multi = allowMultiple ? "$true" : "$false"
        let script = """
        Add-Type -AssemblyName System.Windows.Forms
        $d = New-Object System.Windows.Forms.OpenFileDialog
        if ($env:DA_PICKER_PROMPT) { $d.Title = $env:DA_PICKER_PROMPT }
        $d.Multiselect = \(multi)
        if ($env:DA_PICKER_DIR) { $d.InitialDirectory = $env:DA_PICKER_DIR }
        if ($d.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { $d.FileNames | ForEach-Object { Write-Output $_ } }
        """
        let sysRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? "C:\\Windows"
        let psPath = sysRoot + "\\System32\\WindowsPowerShell\\v1.0\\powershell.exe"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: psPath)
        proc.arguments = ["-NoProfile", "-NonInteractive", "-STA", "-Command", script]
        var env = ProcessInfo.processInfo.environment
        env["DA_PICKER_PROMPT"] = prompt
        env["DA_PICKER_DIR"] = initialDir ?? ""
        proc.environment = env
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        guard try runWithTimeout(proc) else { return [] }
        guard proc.terminationStatus == 0 else { return [] }
        let raw = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return parsePickedPaths(raw)
        #else
        guard isSupported else {
            throw RunError("No graphical file picker found (requires a desktop session with zenity or kdialog, or pass a file path).")
        }
        var zenityArgs = ["--file-selection", "--title=\(prompt)", "--separator=\n"]
        if allowMultiple { zenityArgs.append("--multiple") }
        if let dir = initialDir {
            zenityArgs.append("--filename=\(dir.hasSuffix("/") ? dir : dir + "/")")
        }
        var kdialogArgs = ["--getopenfilename", initialDir ?? userHomeDirectory(), "--title", prompt]
        if allowMultiple {
            kdialogArgs.append("--multiple")
            kdialogArgs.append("--separate-output")
        }
        var candidates: [(String, [String])] = []
        if let z = resolveLinuxPickerBinary("zenity") { candidates.append((z, zenityArgs)) }
        if let k = resolveLinuxPickerBinary("kdialog") { candidates.append((k, kdialogArgs)) }
        for (bin, args) in candidates {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: bin)
            proc.arguments = args
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = FileHandle.nullDevice
            guard try runWithTimeout(proc) else { return [] }
            if proc.terminationStatus == 1 { return [] }
            if proc.terminationStatus == 0 {
                let raw = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                return parsePickedPaths(raw)
            }
        }
        throw RunError("No graphical file picker found (install zenity or kdialog, or pass a file path).")
        #endif
    }

    static func parsePickedPaths(_ raw: String) -> [String] {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\r\n")) }
            .filter { !$0.isEmpty }
    }

    /// Splits shell-quoted or backslash-escaped paths dropped or typed into a terminal prompt
    /// (for example `/Users/alex/My\ Photos/a.png '/tmp/doc 2.md'`).
    static func splitShellPaths(_ raw: String) -> [String] {
        var results: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaping = false

        for ch in raw {
            if escaping {
                current.append(ch)
                escaping = false
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                } else {
                    current.append(ch)
                }
                continue
            }
            if inDouble {
                if ch == "\"" {
                    inDouble = false
                } else if ch == "\\" {
                    escaping = true
                } else {
                    current.append(ch)
                }
                continue
            }
            if ch == "\\" {
                escaping = true
            } else if ch == "'" {
                inSingle = true
            } else if ch == "\"" {
                inDouble = true
            } else if ch.isWhitespace {
                if !current.isEmpty {
                    results.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if escaping {
            current.append("\\")
        }
        if !current.isEmpty {
            results.append(current)
        }
        return results
    }

    /// Lists visible subdirectories at `rawPath` for the built-in Working Folder browser.
    /// Never exposes hidden folders, secret folders, or file contents.
    static func listDirectories(
        at rawPath: String?,
        currentWorkspace: WorkspaceScope? = nil,
        limit: Int = 200
    ) throws -> DirectoryListing {
        let fm = FileManager.default
        let targetRaw = (rawPath?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? currentWorkspace?.rootURL.path
            ?? userHomeDirectory()
        let expanded = WorkspaceConfig.expandPath(targetRaw)
        let candidate = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue else {
            throw RunError("Folder not found: \(targetRaw)")
        }
        let canonical = candidate.resolvingSymlinksInPath().standardizedFileURL
        let currentKey = currentWorkspace.map { WorkspaceScope.normalizedPathKey($0.rootURL.path) }

        let parentURL = canonical.deletingLastPathComponent().standardizedFileURL
        let parentDisplay: String? = (parentURL.path != canonical.path)
            ? formatDisplayPath(parentURL.path)
            : nil

        let home = URL(fileURLWithPath: userHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        let normCanon = WorkspaceScope.normalizedPathKey(canonical.path)
        let normHome = WorkspaceScope.normalizedPathKey(home)
        let base = normCanon.hasSuffix("/") ? normCanon : normCanon + "/"
        let canConnectWritable = !(normCanon == normHome || WorkspaceScope.isFilesystemRoot(canonical.path) || normHome.hasPrefix(base))

        let keys: [URLResourceKey] = [.isDirectoryKey, .isHiddenKey, .isSymbolicLinkKey]
        let children = (try? fm.contentsOfDirectory(
            at: canonical,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )) ?? []

        var dirs: [DirectoryItem] = []
        dirs.reserveCapacity(min(children.count, limit))
        for child in children {
            let name = child.lastPathComponent
            if name.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent(name) {
                continue
            }
            let vals = try? child.resourceValues(forKeys: Set(keys))
            guard vals?.isDirectory == true else { continue }
            let resolved = child.resolvingSymlinksInPath().standardizedFileURL
            // Guard against symlinks pointing into hidden or secret folders (for example ~/.ssh).
            let resolvedParts = resolved.pathComponents.filter { $0 != "/" && !$0.isEmpty }
            if resolvedParts.contains(where: { $0.hasPrefix(".") || WorkspaceScope.isDeniedPathComponent($0) }) {
                continue
            }
            let hasGit = fm.fileExists(atPath: resolved.appendingPathComponent(".git").path)
            let isCurrent = currentKey.map { WorkspaceScope.normalizedPathKey(resolved.path) == $0 } ?? false
            dirs.append(DirectoryItem(
                name: name,
                path: formatDisplayPath(resolved.path),
                hasGit: hasGit,
                isCurrent: isCurrent
            ))
        }
        dirs.sort { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let truncated = dirs.count > limit
        if truncated {
            dirs = Array(dirs.prefix(limit))
        }

        let breadcrumbs = buildBreadcrumbs(for: canonical, homePath: home)
        return DirectoryListing(
            currentPath: formatDisplayPath(canonical.path),
            parentPath: parentDisplay,
            canConnectWritable: canConnectWritable,
            breadcrumbs: breadcrumbs,
            directories: dirs,
            truncated: truncated
        )
    }

    private static func buildBreadcrumbs(for canonical: URL, homePath: String) -> [Breadcrumb] {
        let normCanon = WorkspaceScope.normalizedPathKey(canonical.path)
        let normHome = WorkspaceScope.normalizedPathKey(homePath)
        if normCanon == normHome {
            return [Breadcrumb(name: "~", path: "~")]
        }
        if normCanon.hasPrefix(normHome + "/") {
            let rel = String(canonical.path.dropFirst(homePath.count + 1))
            let parts = rel.split(whereSeparator: { $0 == "/" || $0 == "\\" }).map(String.init)
            var crumbs = [Breadcrumb(name: "~", path: "~")]
            var acc = "~"
            for part in parts {
                acc += "/" + part
                crumbs.append(Breadcrumb(name: part, path: acc))
            }
            return crumbs
        }
        let comps = canonical.pathComponents
        var crumbs: [Breadcrumb] = []
        var acc = ""
        for comp in comps {
            if comp == "/" {
                acc = "/"
                crumbs.append(Breadcrumb(name: "/", path: "/"))
            } else {
                acc = acc == "/" ? "/" + comp : (acc.isEmpty ? comp : acc + "/" + comp)
                crumbs.append(Breadcrumb(name: comp, path: acc))
            }
        }
        return crumbs
    }

    private static func resolvedExistingDirectory(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let expanded = WorkspaceConfig.expandPath(raw)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return URL(fileURLWithPath: expanded, isDirectory: true).resolvingSymlinksInPath().path
    }
}
