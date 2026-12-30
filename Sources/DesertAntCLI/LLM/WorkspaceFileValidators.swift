import DesertAntDocuments
import Foundation
import Yams

/// Local OS/subprocess file validators that stay in the open CLI (never linked into a pure library):
/// isolated `python3 -I` AST/TOML/openpyxl checks, `bash -n`, and read-only `.venv` version lookup.
enum WorkspaceFileValidators {
    static let maxProblems = 6

    static func clip(_ text: String, maxChars: Int = 180) -> String {
        let single = text.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > maxChars else { return single }
        return String(single.prefix(max(0, maxChars - 3))) + "..."
    }

    static func parseVersionPair(_ raw: String) -> (major: Int, minor: Int)? {
        guard let match = raw.firstMatch(of: #/(\d+)\.(\d+)/#),
              let major = Int(match.1),
              let minor = Int(match.2) else {
            return nil
        }
        return (major, minor)
    }

    static func hasNewerPythonSyntax(_ text: String) -> Bool {
        if text.contains(#/(?:^|\n)[ \t]*match[ \t]+[^\n]+:/#) { return true }
        if text.contains(#/\bexcept[ \t]*\*/#) { return true }
        if text.contains(#/(?:^|\n)[ \t]*(?:async[ \t]+)?with[ \t]*\(/#) { return true }
        if text.contains(#/(?:^|\n)[ \t]*(?:async[ \t]+)?(?:def|class)[ \t]+\w+[ \t]*\[/#) { return true }
        if text.contains(#/(?:^|\n)[ \t]*type[ \t]+\w+[ \t]*(?:\[[^\]]*\])?[ \t]*=/#) { return true }
        if text.contains(#/(?:^|[^A-Za-z0-9_])(?:[fF][rRuUbB]?|[rRuUbB][fF])['"]/#) { return true }
        return false
    }

    static func wordCount(_ text: String, path: String) -> Int? {
        HarnessEngine.checkFile(path: path, before: "", after: text).words
    }
    #if os(macOS)
    /// Queries `xcode-select -p` once silently so Xcode installed under any name works without dialogs.
    private static let xcodeDeveloperDir: String? = {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        proc.arguments = ["-p"]
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        let path = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return path.isEmpty ? nil : path
    }()
    #endif

    /// Runs without a permission prompt, so nothing from the workspace may run with it: `-I` keeps
    /// Python from importing files next to the one it checks. Without its command line tools, macOS
    /// answers python3 with an install dialog.
    static let python: String? = {
        #if os(Windows)
        return ["python3", "python"].lazy.compactMap { SearchPath.find($0) }.first(where: WindowsShell.isInstalledPython)
        #else
        let folders = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        guard let found = folders.map({ "\($0)/python3" }).first(where: FileManager.default.isExecutableFile(atPath:)) else { return nil }
        #if os(macOS)
        if found == "/usr/bin/python3" {
            var candidates: [String] = []
            if let devDir = xcodeDeveloperDir {
                candidates.append("\(devDir)/usr/bin/python3")
            }
            candidates.append("/Library/Developer/CommandLineTools/usr/bin/python3")
            return candidates.first(where: FileManager.default.isExecutableFile(atPath:))
        }
        #endif
        return found
        #endif
    }()

    private static let bash: String? = {
        #if os(Windows)
        return WindowsShell.bash
        #else
        return "/bin/bash"
        #endif
    }()

    /// Major.minor version of the system Python validator, queried once via `-I`.
    static let pythonVersion: (major: Int, minor: Int)? = {
        guard let python else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: python)
        proc.arguments = ["-I", "-c", "import sys; print(f'{sys.version_info[0]}.{sys.version_info[1]}')"]
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return nil }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { return nil }
        return Self.parseVersionPair(String(decoding: data, as: UTF8.self))
    }()

    static var hasTomllib: Bool {
        guard let v = pythonVersion else { return false }
        return v.major > 3 || (v.major == 3 && v.minor >= 11)
    }

    /// Reads the project's target Python version from `.venv/pyvenv.cfg` (or symlink name of
    /// `.venv/bin/python`) without ever executing anything from the workspace.
    static func projectPythonVersion(in workspaceRoot: URL?) -> (major: Int, minor: Int)? {
        guard let root = workspaceRoot else { return nil }
        let fm = FileManager.default
        for venvName in [".venv", "venv"] {
            let cfgURL = root.appendingPathComponent(venvName).appendingPathComponent("pyvenv.cfg")
            if let cfg = try? String(contentsOf: cfgURL, encoding: .utf8) {
                for line in cfg.split(whereSeparator: \.isNewline) {
                    let parts = line.split(separator: "=", maxSplits: 1)
                    guard parts.count == 2 else { continue }
                    let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                    if key == "version" || key == "version_info" {
                        if let parsed = Self.parseVersionPair(String(parts[1])) {
                            return parsed
                        }
                    }
                }
            }
            for binName in ["python3", "python"] {
                let binPath = root.appendingPathComponent(venvName).appendingPathComponent("bin").appendingPathComponent(binName).path
                if let dest = try? fm.destinationOfSymbolicLink(atPath: binPath),
                   let match = dest.firstMatch(of: #/python(\d+)\.(\d+)/#),
                   let major = Int(match.1), let minor = Int(match.2) {
                    return (major, minor)
                }
            }
        }
        return nil
    }

    static func pythonProblems(
        _ text: String,
        workspaceRoot: URL? = nil,
        validatorVersion: (major: Int, minor: Int)? = nil
    ) -> [String] {
        guard text.utf8.count <= 512_000 else { return [] }
        guard let python else { return [] }
        let ver = validatorVersion ?? pythonVersion
        let projVer = projectPythonVersion(in: workspaceRoot)
        let isValidator312OrNewer = ver.map { $0.major > 3 || ($0.major == 3 && $0.minor >= 12) } ?? false
        let validatorCoversProject: Bool = {
            guard let ver else { return false }
            if let projVer {
                return (ver.major, ver.minor) >= (projVer.major, projVer.minor)
            }
            return isValidator312OrNewer
        }()
        if !validatorCoversProject && Self.hasNewerPythonSyntax(text) {
            return []
        }
        let script = """
        import ast, sys
        try:
            ast.parse(sys.stdin.read())
        except SyntaxError as e:
            msg = e.msg or "syntax error"
            line = f" (line {e.lineno})" if e.lineno else ""
            sys.stderr.write(f"Python syntax error{line}: {msg}\\n")
            sys.exit(1)
        """
        guard let err = runStdinValidator(python, args: ["-I", "-X", "utf8", "-c", script], stdin: text) else { return [] }
        return [err]
    }

    static func tomlProblems(_ text: String) -> [String] {
        guard text.utf8.count <= 512_000 else { return [] }
        if hasTomllib, let python {
            let script = """
            import sys, tomllib
            try:
                tomllib.loads(sys.stdin.read())
            except Exception as e:
                sys.stderr.write(f"Invalid TOML: {e}\\n")
                sys.exit(1)
            """
            guard let err = runStdinValidator(python, args: ["-I", "-X", "utf8", "-c", script], stdin: text) else { return [] }
            return [err]
        }
        return HarnessEngine.checkFile(path: "file.toml", before: "", after: text).problems
    }

    static func shellProblems(_ text: String) -> [String] {
        guard text.utf8.count <= 512_000 else { return [] }
        guard let bash, let err = runStdinValidator(bash, args: ["-n"], stdin: text) else { return [] }
        return ["Shell syntax error: \(Self.clip(err))"]
    }

    private static func runStdinValidator(_ executable: String, args: [String], stdin text: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        proc.currentDirectoryURL = FileManager.default.temporaryDirectory
        let inPipe = Pipe()
        let errPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        do {
            try proc.run()
        } catch {
            return nil
        }
        // Drain stderr concurrently while writing stdin so large inputs cannot deadlock pipe buffers.
        let errHandle = errPipe.fileHandleForReading
        let errBox = LockedDataBox()
        let errDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            let chunk = (try? errHandle.readToEnd()) ?? Data()
            errBox.set(chunk)
            try? errHandle.close()
            errDone.signal()
        }
        try? inPipe.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        try? inPipe.fileHandleForWriting.close()
        let deadline = ProcessInfo.processInfo.systemUptime + 5.0
        while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
            return nil
        }
        proc.waitUntilExit()
        _ = errDone.wait(timeout: .now() + .seconds(1))
        let errData = errBox.get()
        guard proc.terminationStatus != 0 else { return nil }
        let msg = String(decoding: errData, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .last
        guard let msg, !msg.isEmpty else { return nil }
        return Self.clip(msg)
    }

    /// Runs native document validation via `DocumentExtensionRegistry` for rich documents
    /// (`.xlsx`, `.docx`, `.pptx`, `.pdf`, or installed plugins) with zero external dependencies.
    static func documentProblems(at url: URL, workspaceRoot: URL? = nil) -> [String] {
        guard FileManager.default.fileExists(atPath: url.path),
              let handler = DocumentExtensionRegistry.shared.handler(for: url, capability: .validate, workspaceRoot: workspaceRoot) else {
            return []
        }
        return handler.validate(at: url).prefix(maxProblems).map { issue in
            if let loc = issue.location, !loc.isEmpty {
                return "\(loc): \(issue.message)"
            }
            return issue.message
        }
    }

    /// Checks a changed Excel workbook for corrupt structure or newly introduced formula error
    /// values (`#REF!`, `#NAME?`, `#VALUE!`, `#DIV/0!`, `#N/A`, `#NUM!`). When headless
    /// LibreOffice (`soffice`) is installed and recalculates cleanly, its formula evaluation is
    /// authoritative (avoiding false positives from the lightweight native evaluator on complex
    /// Excel syntax). Pre-existing errors already present in `beforeBytes` are filtered out so
    /// untouched legacy workbook columns never trigger spurious repair loops.
    static func workbookProblems(at url: URL, beforeBytes: Data? = nil) -> [String] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }

        var tempBeforeURL: URL?
        if let beforeBytes, !beforeBytes.isEmpty {
            let ext = url.pathExtension.isEmpty ? "xlsx" : url.pathExtension
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("da-wb-before-\(UUID().uuidString).\(ext)")
            if (try? beforeBytes.write(to: tmp)) != nil {
                tempBeforeURL = tmp
            }
        }
        defer {
            if let tempBeforeURL { try? FileManager.default.removeItem(at: tempBeforeURL) }
        }

        var externalProblems: [String] = []
        var sofficeAuthoritative = false

        if let python {
            let script = """
            import os, pathlib, re, shutil, subprocess, sys, tempfile
            try:
                import openpyxl
            except ImportError:
                sys.exit(0)
            path = sys.argv[1]
            before_path = sys.argv[2] if len(sys.argv) > 2 and sys.argv[2] else ""
            errs = ("#REF!", "#NAME?", "#VALUE!", "#DIV/0!", "#N/A", "#NUM!", "#NULL!", "Err:")
            def unquoted_sheet_hint(formula, sheetnames):
                if not formula:
                    return ""
                stripped = re.sub(r'"(?:""|[^"])*"', '""', formula)
                for sn in sheetnames:
                    if not sn:
                        continue
                    needs_quote = (not (sn[0].isalpha() or sn[0] == "_")) or any(ch.isspace() or ch in "-+" for ch in sn)
                    if not needs_quote:
                        continue
                    pat = r"(?<![A-Za-z0-9_'.])" + re.escape(sn) + r"!"
                    if re.search(pat, stripped):
                        return f" [quote sheet name as '{sn}'!]"
                return ""
            def scan_book(p, use_soffice):
                wb = openpyxl.load_workbook(p, data_only=False)
                has_formula = False
                formulas = {}
                static_errs = {}
                static_vals = {}
                for name in wb.sheetnames:
                    ws = wb[name]
                    for row in ws.iter_rows():
                        for c in row:
                            v = c.value
                            if isinstance(v, str):
                                if v.startswith("="):
                                    has_formula = True
                                    formulas[(name, c.coordinate)] = v
                                else:
                                    v_up = v.strip().upper()
                                    if not v_up.startswith("#N/A") and any(v.startswith(e) for e in errs):
                                        static_errs[(name, c.coordinate)] = f"{name}!{c.coordinate} has error {v}"
                                        static_vals[(name, c.coordinate)] = v_up
                calc_errs = {}
                recalc_ok = False
                if has_formula and use_soffice and shutil.which("soffice"):
                    tmp = tempfile.mkdtemp(prefix="da-xlsx-")
                    profile = os.path.join(tmp, "lo-profile")
                    try:
                        r = subprocess.run(
                            ["soffice", f"-env:UserInstallation={pathlib.Path(profile).as_uri()}", "--headless", "--convert-to", "xlsx", "--outdir", tmp, p],
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=25
                        )
                        out_name = os.path.splitext(os.path.basename(p))[0] + ".xlsx"
                        out_path = os.path.join(tmp, out_name)
                        if r.returncode == 0 and os.path.exists(out_path):
                            recalc_ok = True
                            wbv = openpyxl.load_workbook(out_path, data_only=True)
                            for name in wbv.sheetnames:
                                ws = wbv[name]
                                for row in ws.iter_rows():
                                    for c in row:
                                        v = c.value
                                        if isinstance(v, str) and any(v.startswith(e) for e in errs):
                                            f = formulas.get((name, c.coordinate), "")
                                            if not f and v.strip().upper().startswith("#N/A"):
                                                continue
                                            extra = f" (formula {f})" if f else ""
                                            hint = unquoted_sheet_hint(f, wb.sheetnames)
                                            calc_errs[(name, c.coordinate)] = f"{name}!{c.coordinate} evaluates to {v}{extra}{hint}"
                    except Exception:
                        pass
                    finally:
                        shutil.rmtree(tmp, ignore_errors=True)
                elif not has_formula:
                    recalc_ok = True
                # Only fall back to static unquoted-sheet checks when LibreOffice could not recalculate.
                if not recalc_ok:
                    for (sname, coord), f in formulas.items():
                        hint = unquoted_sheet_hint(f, wb.sheetnames)
                        if hint:
                            calc_errs[(sname, coord)] = f"{sname}!{coord} has invalid sheet reference in formula {f}{hint}"
                return formulas, static_errs, static_vals, calc_errs, recalc_ok

            try:
                formulas, static_errs, static_vals, calc_errs, recalc_ok = scan_book(path, True)
            except Exception as e:
                print(f"Could not open workbook: {e}")
                sys.exit(0)
            if recalc_ok:
                print("__SOFFICE_AUTHORITATIVE__")
            all_errs = dict(static_errs)
            all_errs.update(calc_errs)
            if all_errs and before_path and os.path.exists(before_path):
                try:
                    b_formulas, b_static, b_static_vals, b_calc, b_recalc_ok = scan_book(before_path, bool(calc_errs))
                    b_err_keys = set(b_static.keys()) | set(b_calc.keys())
                    # Scope row-shift static error deduplication per sheet using exact raw error tokens
                    # so deleting/sorting rows on one sheet does not false-alarm, while new errors on
                    # another sheet are still reported.
                    b_static_sheet_tokens = {(sheet, val) for (sheet, _), val in b_static_vals.items()}
                    filtered = {}
                    for k, msg in all_errs.items():
                        # Skip cells that already had an error in the original workbook.
                        if k in b_err_keys:
                            continue
                        # Only fall back to identical-formula skipping when before_path could not be recalculated;
                        # when b_recalc_ok is True, newly broken untouched formulas (e.g. from precedent edits) MUST be caught.
                        if not b_recalc_ok and k in formulas and b_formulas.get(k) == formulas.get(k):
                            continue
                        if k not in formulas and (k[0], static_vals.get(k, "")) in b_static_sheet_tokens:
                            continue
                        filtered[k] = msg
                    all_errs = filtered
                except Exception:
                    pass
            for msg in list(all_errs.values())[:6]:
                print(msg)
            """
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: python)
            proc.arguments = ["-I", "-X", "utf8", "-c", script, url.path, tempBeforeURL?.path ?? ""]
            proc.currentDirectoryURL = FileManager.default.temporaryDirectory
            let baseEnv = ProcessInfo.processInfo.environment
            let safeKeys = [
                "PATH", "PATHEXT", "COMSPEC", "HOME", "USERPROFILE",
                "APPDATA", "LOCALAPPDATA", "TMPDIR", "TEMP", "TMP",
                "LANG", "LC_ALL", "SYSTEMROOT", "WINDIR",
            ]
            proc.environment = Dictionary(uniqueKeysWithValues: safeKeys.compactMap { k in
                baseEnv.first(where: { $0.key.uppercased() == k }).map { ($0.key, $0.value) }
            })
            let outPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            if (try? proc.run()) != nil {
                let outHandle = outPipe.fileHandleForReading
                let outBox = LockedDataBox()
                let outDone = DispatchSemaphore(value: 0)
                DispatchQueue.global(qos: .utility).async {
                    outBox.set((try? outHandle.readToEnd()) ?? Data())
                    try? outHandle.close()
                    outDone.signal()
                }
                let deadline = ProcessInfo.processInfo.systemUptime + (tempBeforeURL != nil ? 40.0 : 30.0)
                while proc.isRunning && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if proc.isRunning {
                    proc.terminate()
                    proc.waitUntilExit()
                } else {
                    proc.waitUntilExit()
                    _ = outDone.wait(timeout: .now() + .seconds(1))
                    if proc.terminationStatus == 0 {
                        let lines = String(decoding: outBox.get(), as: UTF8.self)
                            .split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }
                        for line in lines {
                            if line == "__SOFFICE_AUTHORITATIVE__" {
                                sofficeAuthoritative = true
                            } else {
                                externalProblems.append(line)
                            }
                        }
                    }
                }
            }
        }

        // Run native Swift validation for structural integrity & XML errors; only enable lightweight
        // native formula evaluation when LibreOffice did not authoritatively recalculate the workbook.
        let evaluateNativeFormulas = !sofficeAuthoritative
        var preExistingNativeKeys: Set<String> = []
        if let tempBeforeURL {
            for issue in SpreadsheetExtension().validate(at: tempBeforeURL, evaluateFormulas: evaluateNativeFormulas) {
                let key = (issue.location ?? "") + "|" + issue.code
                preExistingNativeKeys.insert(key)
            }
        }
        var combined: [String] = []
        for issue in SpreadsheetExtension().validate(at: url, evaluateFormulas: evaluateNativeFormulas) {
            let key = (issue.location ?? "") + "|" + issue.code
            if !preExistingNativeKeys.isEmpty, preExistingNativeKeys.contains(key) {
                continue
            }
            let text = (issue.location.map { !$0.isEmpty ? "\($0): \(issue.message)" : issue.message }) ?? issue.message
            if !combined.contains(text) {
                combined.append(text)
            }
        }
        for item in externalProblems where !combined.contains(item) {
            combined.append(item)
        }
        return Array(combined.prefix(maxProblems))
    }

    static func yamlProblems(_ text: String) -> [String] {
        guard text.utf8.count <= 512_000 else { return [] }
        do {
            _ = try Yams.load(yaml: text)
            return []
        } catch {
            return ["Invalid YAML: \(Self.clip(error.localizedDescription))"]
        }
    }

    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Data()
        func set(_ data: Data) { lock.withLock { value = data } }
        func get() -> Data { lock.withLock { value } }
    }

    static func problems(in text: String, path: String, workspaceRoot: URL? = nil) -> [String] {
        guard !text.isEmpty else { return [] }
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "py": return pythonProblems(text, workspaceRoot: workspaceRoot)
        case "sh", "bash": return shellProblems(text)
        case "toml": return tomlProblems(text)
        case "yml", "yaml": return yamlProblems(text)
        case "md", "markdown":
            var list = HarnessEngine.checkFile(path: path, before: "", after: text).problems
            list.append(contentsOf: AntCanvasBridge.validateMarkdownBlocks(text))
            return Array(list.prefix(maxProblems))
        default: return HarnessEngine.checkFile(path: path, before: "", after: text).problems
        }
    }

    static func newProblems(before: String, after: String, path: String, workspaceRoot: URL? = nil) -> [String] {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "py", "sh", "bash", "toml", "yml", "yaml", "md", "markdown":
            let known = Set(problems(in: before, path: path, workspaceRoot: workspaceRoot))
            return Array(problems(in: after, path: path, workspaceRoot: workspaceRoot).filter { !known.contains($0) }.prefix(maxProblems))
        default:
            return HarnessEngine.checkFile(path: path, before: before, after: after).problems
        }
    }
}
