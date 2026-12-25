import XCTest
@testable import DesertAntCLI

final class WindowsShellTests: XCTestCase {
    func testFindsTheFolderOfGit() {
        XCTAssertTrue(WindowsShell.roots(ofGit: #"C:\Program Files\Git\cmd\git.exe"#).contains(#"C:\Program Files\Git"#))
        XCTAssertTrue(WindowsShell.roots(ofGit: #"D:\Tools\Git\mingw64\bin\git.exe"#).contains(#"D:\Tools\Git"#))
        XCTAssertEqual(WindowsShell.roots(ofGit: "git.exe"), [])
    }

    #if os(Windows)
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("da-win-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func run(_ command: String, in root: URL, seconds: Double = 60) throws -> ToolExecutionResult {
        let scope = try WorkspaceScope(directory: root.path, writable: true)
        let call = ParsedToolCall(id: "1", name: WorkspaceRunner.toolName, arguments: .object(["command": .string(command), "timeout_seconds": .number(seconds)]))
        return WorkspaceRunner.execute(plan: try WorkspaceRunner.plan(call: call, in: scope), in: scope)
    }

    func testRunsUnixCommands() throws {
        try XCTSkipIf(WindowsShell.bash == nil, "Git Bash is not installed")
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let result = try run("mkdir -p a && python3 - <<'EOF'\nopen('a/x.txt', 'w').write('na\u{EF}ve \u{20AC}5')\nEOF\ncat a/x.txt | wc -l && echo 'one \"two\"'", in: root)
        XCTAssertFalse(result.isError, result.jsonPayload)
        XCTAssertTrue(result.jsonPayload.contains(#"one \"two\""#), result.jsonPayload)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("a/x.txt"), encoding: .utf8), "na\u{EF}ve \u{20AC}5")
    }

    func testStopsEverythingACommandStarted() throws {
        try XCTSkipIf(WindowsShell.bash == nil, "Git Bash is not installed")
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        let start = Date()
        let result = try run("python3 -c \"import time; time.sleep(4); open('late.txt', 'w').write('x')\"; echo done", in: root, seconds: 1)
        XCTAssertTrue(result.isError)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4)
        Thread.sleep(forTimeInterval: 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("late.txt").path))
    }

    func testPathsOutOfTheFolderAreRisky() throws {
        let root = try folder(); defer { try? FileManager.default.removeItem(at: root) }
        for command in ["cp a.txt C:/data/b.txt", #"cp a.txt 'C:\data\b.txt'"#, "cp a.txt C:b.txt", "echo x > D:/x", #"cp a.txt '\\server\x'"#, "cp a.txt /c/b.txt",
                        "echo x > /tmp/x", "python3 -c \"open('C:/x.txt', 'w')\"", "del a.txt", "powershell -c x", "start notepad"] {
            XCTAssertNotNil(OutsideEffects.reason(command, root: root), command)
        }
        guard WindowsShell.bash != nil else { return }
        for command in ["cp a.txt b.txt", "mkdir -p out && echo x > out/y", "python3 -c \"open('x.txt', 'w').write('x')\"", "cat a.txt | wc -l"] {
            XCTAssertNil(OutsideEffects.reason(command, root: root), command)
        }
    }
    #endif

    func testSkipsThePythonThatOpensTheStore() {
        XCTAssertTrue(WindowsShell.isInstalledPython(#"C:\Python312\python.exe"#))
        XCTAssertFalse(WindowsShell.isInstalledPython(#"C:\Users\a\AppData\Local\Microsoft\WindowsApps\python3.exe"#))
        XCTAssertFalse(WindowsShell.isInstalledPython(#".\python.exe"#))
    }
}
