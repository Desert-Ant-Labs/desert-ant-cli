import Foundation
import XCTest
@testable import DesertAntCLI

final class ServeSecurityTests: XCTestCase {
    private let extra: Set<String> = ["mybox.tail1234.ts.net"]

    private func verdict(_ method: String, _ path: String, host: String?, origin: String? = nil) -> ServeRequestGuard.Verdict {
        var headers: [String: String] = [:]
        if let host { headers["host"] = host }
        if let origin { headers["origin"] = origin }
        return ServeRequestGuard.check(method: method, path: path, headers: headers, extraAllowedHosts: extra)
    }

    func testCrossSiteBrowserRequestsCannotReachWorkspaceOrUploads() {
        // A page on another site posting to the local server.
        XCTAssertNotEqual(verdict("POST", "/v1/workspace", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/workspace/workspace_write_file", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/uploads", host: "localhost:8080", origin: "http://localhost:3000"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/specialists/eye", host: "127.0.0.1:8080", origin: "null"), .allow)
        XCTAssertNotEqual(verdict("GET", "/v1/workspace", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("GET", "/v1/benchmark/targets", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/web/search", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/web/search/key", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/web/search/oauth/start", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
        XCTAssertNotEqual(verdict("GET", "/v1/web/search/status", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
    }

    func testOAuthCallbackAllowsTopLevelNavigateOnly() {
        // Top-level browser redirect from Tavily sets Sec-Fetch-Site: cross-site, Sec-Fetch-Mode: navigate, Sec-Fetch-Dest: document.
        let navHeaders = [
            "host": "127.0.0.1:8080",
            "sec-fetch-site": "cross-site",
            "sec-fetch-mode": "navigate",
            "sec-fetch-dest": "document",
        ]
        XCTAssertEqual(ServeRequestGuard.check(method: "GET", path: "/v1/web/search/oauth/callback", headers: navHeaders, extraAllowedHosts: extra), .allow)

        // Cross-site iframe navigation must be blocked.
        let iframeHeaders = [
            "host": "127.0.0.1:8080",
            "sec-fetch-site": "cross-site",
            "sec-fetch-mode": "navigate",
            "sec-fetch-dest": "iframe",
        ]
        XCTAssertNotEqual(ServeRequestGuard.check(method: "GET", path: "/v1/web/search/oauth/callback", headers: iframeHeaders, extraAllowedHosts: extra), .allow)

        // Cross-origin JS fetch()/XHR must stay blocked even on the callback path.
        let corsHeaders = [
            "host": "127.0.0.1:8080",
            "origin": "https://evil.example",
            "sec-fetch-site": "cross-site",
            "sec-fetch-mode": "cors",
        ]
        XCTAssertNotEqual(ServeRequestGuard.check(method: "GET", path: "/v1/web/search/oauth/callback", headers: corsHeaders, extraAllowedHosts: extra), .allow)

        // DNS rebinding stays blocked on the callback path too.
        let rebindHeaders = [
            "host": "evil.example:8080",
            "sec-fetch-site": "cross-site",
            "sec-fetch-mode": "navigate",
            "sec-fetch-dest": "document",
        ]
        XCTAssertNotEqual(ServeRequestGuard.check(method: "GET", path: "/v1/web/search/oauth/callback", headers: rebindHeaders, extraAllowedHosts: extra), .allow)
    }

    func testDNSRebindingIsBlockedOnEveryRoute() {
        XCTAssertNotEqual(verdict("POST", "/v1/workspace", host: "evil.example:8080", origin: "http://evil.example:8080"), .allow)
        XCTAssertNotEqual(verdict("POST", "/v1/chat/completions", host: "127.0.0.1.nip.io:8080"), .allow)
        XCTAssertNotEqual(verdict("GET", "/", host: "attacker.test"), .allow)
        XCTAssertNotEqual(verdict("GET", "/health", host: nil), .allow)
    }

    func testSameOriginUIAndNonBrowserClientsStillWork() {
        XCTAssertEqual(verdict("POST", "/v1/workspace", host: "127.0.0.1:8080", origin: "http://127.0.0.1:8080"), .allow)
        XCTAssertEqual(verdict("POST", "/v1/uploads", host: "localhost:8081", origin: "http://localhost:8081"), .allow)
        XCTAssertEqual(verdict("POST", "/v1/workspace/workspace_read_file", host: "[::1]:8080", origin: "http://[::1]:8080"), .allow)
        XCTAssertEqual(verdict("POST", "/v1/specialists/voz", host: "127.0.0.1:8080"), .allow)
        XCTAssertEqual(verdict("GET", "/", host: "100.101.102.103:8080"), .allow)
        XCTAssertEqual(verdict("POST", "/v1/workspace", host: "mybox.tail1234.ts.net", origin: "https://mybox.tail1234.ts.net"), .allow)
        // Inference stays open to cross-origin browser apps, as with other OpenAI-compatible servers.
        XCTAssertEqual(verdict("POST", "/v1/chat/completions", host: "127.0.0.1:8080", origin: "https://some-chat-ui.example"), .allow)
        XCTAssertEqual(verdict("OPTIONS", "/v1/workspace", host: "127.0.0.1:8080", origin: "https://evil.example"), .allow)
    }

    func testAuthorityParsing() {
        XCTAssertEqual(ServeRequestGuard.parseAuthority("127.0.0.1:8080")?.port, 8080)
        XCTAssertEqual(ServeRequestGuard.parseAuthority("[::1]:9")?.name, "::1")
        XCTAssertEqual(ServeRequestGuard.parseAuthority("LocalHost.")?.name, "localhost")
        XCTAssertNil(ServeRequestGuard.parseAuthority("a:b:c"))
        XCTAssertNil(ServeRequestGuard.parseAuthority("host:99999"))
        XCTAssertFalse(ServeRequestGuard.isAllowedHost("1.2.3.4.5", extra: []))
        XCTAssertFalse(ServeRequestGuard.isAllowedHost("999.1.1.1", extra: []))
    }
}

final class ServeUploadSecurityTests: XCTestCase {
    func testUploadedHTMLIsNeverServedAsAPage() throws {
        let page = Data("<script>fetch('/v1/workspace')</script>".utf8)
        let info = try ServeUI.saveUpload(data: page, contentType: "text/html", originalName: "notes.html")
        defer { try? FileManager.default.removeItem(atPath: info.path) }
        XCTAssertTrue(info.filename.hasSuffix(".html"))
        let asset = try XCTUnwrap(ServeUI.loadUpload(named: info.filename))
        XCTAssertFalse(asset.contentType.contains("html"))
        XCTAssertTrue(asset.contentType.hasPrefix("text/plain"))
    }
}

final class SpecialistScopeTests: XCTestCase {
    func testEveryPathArgumentIsCheckedNotOnlyPath() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("scope-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("RIFF".utf8).write(to: root.appendingPathComponent("talk.wav"))
        let ws = try WorkspaceScope(directory: root.path, writable: false)
        let uploads = ServeUI.uploadsDirectory()
        let secret = "/etc/hosts"
        func violation(_ args: ToolJSONValue, _ tool: String = "voz") -> String? {
            SpecialistToolRegistry.scopeViolation(
                call: ParsedToolCall(id: "t", name: tool, arguments: args),
                workspace: ws,
                uploadsDir: uploads
            )
        }
        XCTAssertNil(violation(.object(["path": .string("talk.wav")])))
        XCTAssertNotNil(violation(.object(["path": .string(secret)])))
        // A secret under any key, or as a bare string, is caught, not only under a string "path" key.
        XCTAssertNotNil(violation(.object(["file": .string(secret)])))
        XCTAssertNotNil(violation(.object(["input": .string(secret)])))
        XCTAssertNotNil(violation(.object(["path": .string(""), "anything": .string(secret)])))
        XCTAssertNotNil(violation(.string(secret)))
        // Writes need a writable working folder.
        XCTAssertNotNil(violation(.object(["path": .string("talk.wav"), "output": .string("/tmp/owned.srt"), "force": .bool(true)])))
        XCTAssertNotNil(violation(.object(["path": .string("talk.wav"), "output": .string("out.srt")])))
        XCTAssertNotNil(violation(.object(["path": .string("talk.wav"), "transcript": .string(secret)]), "who"))
    }

    func testTranscriptFromStdinIsRefused() async {
        let res = await SpecialistToolRegistry.execute(
            call: ParsedToolCall(id: "t", name: "who", arguments: .object(["path": .string("/nonexistent.wav"), "transcript": .string("-")]))
        )
        XCTAssertTrue(res.isError)
        XCTAssertTrue(res.jsonPayload.contains("stdin"))
    }
}

final class WorkspaceHardeningTests: XCTestCase {
    func testMoreSecretsAreBlockedAndHiddenFilesAreReadOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ws-hard-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let secrets = [".envrc", "credentials.json", ".git-credentials", "AuthKey_ABC123.p8", "id_dsa", ".pgpass", "service-account.json", "release.keystore"]
        for name in secrets {
            try "s".write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try "ok".write(to: root.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        let ws = try WorkspaceScope(directory: root.path, writable: true)
        for name in secrets {
            XCTAssertThrowsError(try ws.readFile(path: name), name)
        }
        XCTAssertNoThrow(try ws.readFile(path: "notes.md"))
        XCTAssertThrowsError(try ws.writeFile(path: ".zshrc", content: "x"))
        XCTAssertThrowsError(try ws.writeFile(path: ".vscode/tasks.json", content: "{}"))
        XCTAssertThrowsError(try ws.writeFile(path: "proj/.git/hooks/pre-commit", content: "x"))
        XCTAssertNoThrow(try ws.writeFile(path: "drafts/summary.md", content: "x"))
    }

    func testHomeFolderCannotBeWritable() {
        let home = userHomeDirectory()
        XCTAssertThrowsError(try WorkspaceScope(directory: home, writable: true))
        XCTAssertThrowsError(try WorkspaceScope(directory: "/", writable: true))
        XCTAssertNoThrow(try WorkspaceScope(directory: home, writable: false))
    }
}

#if !os(Windows)
#if canImport(Glibc)
// Glibc imports SOCK_STREAM as an enum case, not an Int32.
private let streamSocketType = Int32(SOCK_STREAM.rawValue)
#else
private let streamSocketType = SOCK_STREAM
#endif

final class ServeDisconnectTests: XCTestCase {
    func testPeerClosedIsDetectedWithoutConsumingData() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, streamSocketType, 0, &fds), 0)
        XCTAssertFalse(ServeSocket.peerHasClosed(fds[0]))
        var byte: UInt8 = 7
        _ = write(fds[1], &byte, 1)
        XCTAssertFalse(ServeSocket.peerHasClosed(fds[0]))
        _ = close(fds[1])
        // Unread data is still pending, so the peer counts as closed only after it is drained.
        var sink: UInt8 = 0
        _ = read(fds[0], &sink, 1)
        XCTAssertTrue(ServeSocket.peerHasClosed(fds[0]))
        _ = close(fds[0])
    }

    func testKeepAliveCheckStopsAfterDisconnect() {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, streamSocketType, 0, &fds), 0)
        let check = ServeSocket.keepAliveCheck(fds[0], interval: 4)
        XCTAssertTrue((0..<8).allSatisfy { _ in check() })
        _ = close(fds[1])
        let results = (0..<4).map { _ in check() }
        XCTAssertEqual(results, [true, true, true, false])
        _ = close(fds[0])
    }
}
#endif
