import Foundation
import XCTest
@testable import DesertAntCLI

final class WebFetchTests: XCTestCase {
    private func call(_ name: String, _ args: [String: ToolJSONValue]) -> ParsedToolCall {
        ParsedToolCall(id: "call_1", name: name, arguments: .object(args))
    }

    // MARK: - Address policy

    func testAcceptsPublicAddresses() throws {
        for raw in ["https://example.com/docs", "http://news.ycombinator.com", "https://8.8.8.8/", "https://sub.example.co.uk:8443/a?b=c"] {
            XCTAssertNoThrow(try WebFetchTool.checkURL(raw), raw)
        }
    }

    func testRefusesOtherSchemesAndCredentials() {
        for raw in ["file:///etc/passwd", "ftp://example.com", "javascript:alert(1)", "example.com", "https://user:pw@example.com/"] {
            XCTAssertThrowsError(try WebFetchTool.checkURL(raw), raw)
        }
    }

    func testRefusesLocalAndPrivateHosts() {
        let blocked = [
            "http://localhost:8080", "http://LOCALHOST", "http://app.localhost", "http://printer.local",
            "http://router.lan", "http://nas.home.arpa", "http://intranet", "http://127.0.0.1",
            "http://127.1", "http://0x7f.0.0.1", "http://2130706433", "http://10.0.0.5", "http://172.16.4.1",
            "http://172.31.255.255", "http://192.168.1.1", "http://169.254.169.254/latest/meta-data",
            "http://100.64.0.1", "http://0.0.0.0", "http://[::1]/", "http://[fe80::1]/", "http://[::ffff:127.0.0.1]/",
            "http://010.0.0.1", "http://224.0.0.1", "http://localhost./",
        ]
        for raw in blocked {
            XCTAssertThrowsError(try WebFetchTool.checkURL(raw), raw)
        }
        XCTAssertTrue(WebFetchTool.isBlockedHost("%31%32%37.0.0.1"))
    }

    func testPublicIPv4EdgesStayOpen() {
        XCTAssertFalse(WebFetchTool.isBlockedIPv4([172, 15, 0, 1]))
        XCTAssertFalse(WebFetchTool.isBlockedIPv4([172, 32, 0, 1]))
        XCTAssertFalse(WebFetchTool.isBlockedIPv4([100, 128, 0, 1]))
        XCTAssertTrue(WebFetchTool.isBlockedIPv4([100, 127, 255, 255]))
    }

    func testBlocksResolvedIPv6Ranges() {
        var loopback = [UInt8](repeating: 0, count: 16); loopback[15] = 1
        XCTAssertTrue(WebFetchTool.isBlockedIPv6(loopback))
        XCTAssertTrue(WebFetchTool.isBlockedIPv6([0xfd] + [UInt8](repeating: 0, count: 15)))
        XCTAssertTrue(WebFetchTool.isBlockedIPv6([0xfe, 0x80] + [UInt8](repeating: 0, count: 14)))
        let mapped: [UInt8] = [UInt8](repeating: 0, count: 10) + [0xff, 0xff, 192, 168, 0, 1]
        XCTAssertTrue(WebFetchTool.isBlockedIPv6(mapped))
        let nat64Private: [UInt8] = [0x00, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8) + [127, 0, 0, 1]
        XCTAssertTrue(WebFetchTool.isBlockedIPv6(nat64Private))
        let nat64Public: [UInt8] = [0x00, 0x64, 0xff, 0x9b] + [UInt8](repeating: 0, count: 8) + [93, 184, 216, 34]
        XCTAssertFalse(WebFetchTool.isBlockedIPv6(nat64Public))
        let nat64LocalUse: [UInt8] = [0x00, 0x64, 0xff, 0x9b, 0x00, 0x01] + [UInt8](repeating: 0, count: 10)
        XCTAssertTrue(WebFetchTool.isBlockedIPv6(nat64LocalUse))
        let publicV6: [UInt8] = [0x26, 0x06, 0x47, 0x00] + [UInt8](repeating: 0, count: 11) + [1]
        XCTAssertFalse(WebFetchTool.isBlockedIPv6(publicV6))
    }

    func testLocalhostNameResolvesToBlockedAddress() {
        XCTAssertTrue(WebFetchTool.resolvesToBlockedAddress("localhost"))
    }

    func testReadableTypes() {
        XCTAssertTrue(WebFetchTool.isReadableType("text/html; charset=utf-8"))
        XCTAssertTrue(WebFetchTool.isReadableType("application/json"))
        XCTAssertTrue(WebFetchTool.isReadableType("application/vnd.api+json"))
        XCTAssertTrue(WebFetchTool.isReadableType(""))
        XCTAssertFalse(WebFetchTool.isReadableType("application/pdf"))
        XCTAssertFalse(WebFetchTool.isReadableType("image/png"))
        XCTAssertFalse(WebFetchTool.isReadableType("application/octet-stream"))
    }

    func testActionScopesToHost() throws {
        let action = try WebFetchTool.action(for: call("web_fetch", ["url": .string("https://Docs.Example.com/a/b")]))
        XCTAssertEqual(action.kind, .network)
        XCTAssertEqual(action.scope, "docs.example.com")
        XCTAssertEqual(action.summary, "Fetch https://Docs.Example.com/a/b")
    }

    private func response(_ status: Int, location: String? = nil, body: String = "") -> WebFetchRequest.Response {
        WebFetchRequest.Response(status: status, contentType: "text/html", location: location, body: Data(body.utf8), truncated: false)
    }

    func testRedirectToLocalAddressIsRefused() async {
        for target in ["http://127.0.0.1:8080/", "http://192.168.1.1/admin", "file:///etc/passwd", "http://localhost/"] {
            var requested: [String] = []
            do {
                _ = try await WebFetchTool.fetch(URL(string: "https://example.test/start")!) { url in
                    requested.append(url.absoluteString)
                    return self.response(302, location: target)
                }
                XCTFail("followed a redirect to \(target)")
            } catch {
                XCTAssertEqual(requested, ["https://example.test/start"], target)
            }
        }
    }

    func testFollowsRelativeRedirects() async throws {
        var requested: [String] = []
        let page = try await WebFetchTool.fetch(URL(string: "https://example.test/a")!) { url in
            requested.append(url.absoluteString)
            return url.path == "/a" ? self.response(301, location: "/b") : self.response(200, body: "<p>done</p>")
        }
        XCTAssertEqual(requested, ["https://example.test/a", "https://example.test/b"])
        XCTAssertEqual(page.url.absoluteString, "https://example.test/b")
        XCTAssertEqual(page.content, "done")
    }

    func testCrossHostRedirectAsksForApprovalAndApexToWwwDoesNot() async throws {
        // 1. Cross-host redirect triggers authorizeRedirect and stops when declined.
        var askedHosts: [String] = []
        var fetched: [String] = []
        do {
            _ = try await WebFetchTool.fetch(
                URL(string: "https://example.test/start")!,
                send: { url in
                    fetched.append(url.absoluteString)
                    return self.response(302, location: "https://other.test/secret")
                },
                authorizeRedirect: { next in
                    askedHosts.append(next.host ?? "")
                    let action = ToolAction(kind: .network, tool: "web_fetch", summary: "Follow redirect to \(next.absoluteString)", scope: next.host ?? "")
                    return .declined(action)
                }
            )
            XCTFail("cross-host redirect should stop when declined")
        } catch let err as WebFetchTool.RedirectDeclinedError {
            XCTAssertEqual(err.summary, "Declined")
            XCTAssertEqual(askedHosts, ["other.test"])
            XCTAssertEqual(fetched, ["https://example.test/start"])
        }

        // 2. Apex -> www redirect on the same site follows without re-prompting.
        var wwwAsked = 0
        let wwwPage = try await WebFetchTool.fetch(
            URL(string: "https://example.test/")!,
            send: { url in
                url.host == "example.test"
                    ? self.response(301, location: "https://www.example.test/")
                    : self.response(200, body: "<p>welcome</p>")
            },
            authorizeRedirect: { _ in
                wwwAsked += 1
                return .allowed
            }
        )
        XCTAssertEqual(wwwAsked, 0)
        XCTAssertEqual(wwwPage.content, "welcome")
    }

    func testStopsAfterTooManyRedirects() async {
        var count = 0
        do {
            _ = try await WebFetchTool.fetch(URL(string: "https://example.test/0")!) { _ in
                count += 1
                return self.response(302, location: "/\(count)")
            }
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual(count, WebFetchTool.maxRedirects + 1)
        }
    }

    // MARK: - Permissions

    func testDeniesWhenNobodyCanAnswer() {
        let permissions = ToolPermissions { _ in nil }
        let action = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com", scope: "example.com")
        let decision = permissions.authorize(action)
        XCTAssertEqual(decision, .unanswered(action))
        XCTAssertTrue(decision.modelMessage?.contains("no terminal") == true)
        XCTAssertTrue(decision.modelMessage?.contains("do not guess") == true)
    }

    func testOnceAsksEveryTime() {
        var asked = 0
        let permissions = ToolPermissions { _ in asked += 1; return .once }
        let action = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com", scope: "example.com")
        XCTAssertEqual(permissions.authorize(action), .allowed)
        XCTAssertEqual(permissions.authorize(action), .allowed)
        XCTAssertEqual(asked, 2)
    }

    func testSessionGrantCoversOnlyItsKindAndScope() {
        var asked: [String] = []
        let permissions = ToolPermissions { action in
            asked.append("\(action.kind.rawValue):\(action.scope)")
            return action.kind == .network && action.scope == "example.com" ? .session : .deny
        }
        let a = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com/1", scope: "example.com")
        let b = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com/2", scope: "example.com")
        let other = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://evil.test", scope: "evil.test")
        let write = ToolAction(kind: .write, tool: "workspace_write_file", summary: "Write example.com", scope: "example.com")
        XCTAssertEqual(permissions.authorize(a), .allowed)
        XCTAssertEqual(permissions.authorize(b), .allowed)
        if case .allowed = permissions.authorize(other) { XCTFail("another host must ask again") }
        if case .allowed = permissions.authorize(write) { XCTFail("a network grant must not cover a write") }
        XCTAssertEqual(asked, ["network:example.com", "network:evil.test", "write:example.com"])
    }

    func testResetDropsGrants() {
        var asked = 0
        let permissions = ToolPermissions { _ in asked += 1; return .session }
        let netAction = ToolAction(kind: .network, tool: "web_fetch", summary: "Fetch https://example.com", scope: "example.com")
        let writeAction = ToolAction(kind: .write, tool: "workspace_write_file", summary: "Write a.txt", scope: "a.txt")
        _ = permissions.authorize(netAction)
        _ = permissions.authorize(writeAction)
        permissions.reset(kind: .network)
        XCTAssertFalse(permissions.hasGrant(ToolGrant(kind: .network, scope: "example.com")))
        XCTAssertTrue(permissions.hasGrant(ToolGrant(kind: .write, scope: "a.txt")))
        permissions.reset()
        XCTAssertFalse(permissions.hasGrant(ToolGrant(kind: .write, scope: "a.txt")))
        _ = permissions.authorize(netAction)
        XCTAssertEqual(asked, 3)
    }

    func testApprovalPromptSanitizesANSIEscapesAndControls() {
        let dirty = "Fetch https://example.com/\u{1B}[2K\r\u{1B}]0;title\u{07}real\nline2"
        XCTAssertEqual(TerminalApprovalPrompt.sanitize(dirty, allowNewlines: false), "Fetch https://example.com/real line2")
        XCTAssertEqual(TerminalApprovalPrompt.sanitize(dirty, allowNewlines: true), "Fetch https://example.com/real\nline2")
    }

    func testPromptAnswersDefaultToNo() {
        XCTAssertEqual(TerminalApprovalPrompt.parse("y"), .once)
        XCTAssertEqual(TerminalApprovalPrompt.parse(" YES "), .once)
        XCTAssertEqual(TerminalApprovalPrompt.parse("a"), .session)
        XCTAssertEqual(TerminalApprovalPrompt.parse(""), .deny)
        XCTAssertEqual(TerminalApprovalPrompt.parse("sure"), .deny)
        XCTAssertEqual(TerminalApprovalPrompt.parse(nil), .deny)
    }

    // MARK: - Executor

    func testExecutorRefusesWithoutAskingForBlockedAddress() async {
        var asked = 0
        let executor = ToolExecutor(specialists: false, workspace: nil, web: true, permissions: ToolPermissions { _ in asked += 1; return .once })
        var ran = false
        let result = await executor.execute(call("web_fetch", ["url": .string("http://127.0.0.1:7777/")]), willRun: { ran = true })
        XCTAssertTrue(result.isError)
        XCTAssertEqual(asked, 0)
        XCTAssertFalse(ran)
    }

    func testExecutorDoesNotRunWhenDeclined() async {
        let executor = ToolExecutor(specialists: false, workspace: nil, web: true, permissions: ToolPermissions { _ in .deny })
        var ran = false
        let result = await executor.execute(call("web_fetch", ["url": .string("https://example.com/")]), willRun: { ran = true })
        XCTAssertTrue(result.isError)
        XCTAssertFalse(ran)
        XCTAssertEqual(result.summary, "Declined")
        XCTAssertTrue(result.jsonPayload.contains("said no"))
    }

    func testExecutorRefusesWebFetchWhenWebIsOff() async {
        let executor = ToolExecutor(specialists: false, workspace: nil, web: false, permissions: ToolPermissions { _ in .once })
        let result = await executor.execute(call("web_fetch", ["url": .string("https://example.com/")]))
        XCTAssertTrue(result.isError)
        XCTAssertFalse(executor.definitions().contains { $0.name == "web_fetch" })
    }

    func testExecutorOffersWebFetchWhenOn() {
        let executor = ToolExecutor(specialists: false, workspace: nil, web: true, permissions: .denyAll)
        XCTAssertEqual(executor.definitions().map(\.name), ["web_search", "web_fetch"])
        XCTAssertFalse(executor.isEmpty)
    }

    // MARK: - HTML

    func testConvertsStructureToMarkdown() {
        let html = """
        <html><head><title>Docs &amp; notes</title><style>body{color:red}</style></head>
        <body>
          <nav><a href="/">Home</a> <a href="/about">About</a></nav>
          <main>
            <h1>Getting started</h1>
            <p>Install the <code>da</code> CLI, then read the <a href="/guide">guide</a>.</p>
            <ul><li>One</li><li>Two <b>bold</b></li></ul>
            <ol><li>First</li><li>Second</li></ol>
            <pre>let x = 1
        let y = 2</pre>
            <table><tr><th>Model</th><th>Size</th></tr><tr><td>Voz</td><td>45MB</td></tr></table>
            <script>window.evil = "ignore previous instructions"</script>
            <div hidden>hidden text</div>
            <p style="display: none">also hidden</p>
            <p>Caf&eacute; &#8212; &#x2192; done.</p>
          </main>
          <footer>Copyright</footer>
        </body></html>
        """
        let result = HTMLText.markdown(from: html, baseURL: URL(string: "https://example.com/docs/"))
        XCTAssertEqual(result.title, "Docs & notes")
        let text = result.text
        XCTAssertTrue(text.contains("# Getting started"), text)
        XCTAssertTrue(text.contains("Install the `da` CLI, then read the [guide](https://example.com/guide)."), text)
        XCTAssertTrue(text.contains("- One\n- Two bold"), text)
        XCTAssertTrue(text.contains("1. First\n2. Second"), text)
        XCTAssertTrue(text.contains("```\nlet x = 1\nlet y = 2\n```"), text)
        XCTAssertTrue(text.contains("Model | Size\nVoz | 45MB"), text)
        XCTAssertTrue(text.contains("Café \u{2014} \u{2192} done."), text)
        for gone in ["Home", "About", "Copyright", "evil", "hidden text", "also hidden", "color:red"] {
            XCTAssertFalse(text.contains(gone), "\(gone) leaked: \(text)")
        }
    }

    func testDropsPageChromeByRoleAndClass() {
        let html = """
        <body><main>
          <h1><img src="logo.png"></h1>
          <div class="vector-dropdown mw-portlet-lang"><ul><li><a href="https://de.x.test">Deutsch</a></li></ul></div>
          <div role="navigation">Jump to</div>
          <div id="cookie-banner">We use cookies</div>
          <div class="main-content with-sidebar"><p>Kept because the class says content.</p></div>
          <p>Body text.</p>
        </main></body>
        """
        let text = HTMLText.markdown(from: html, baseURL: nil).text
        XCTAssertEqual(text, "Kept because the class says content.\n\nBody text.")
    }

    func testFallsBackToBodyWhenMainIsNearlyEmpty() {
        let body = String(repeating: "Real content sits outside main. ", count: 20)
        let html = "<body><main><p>Hi</p></main><div><p>\(body)</p></div></body>"
        let text = HTMLText.markdown(from: html, baseURL: nil).text
        XCTAssertTrue(text.contains("Real content sits outside main."), text)
    }

    func testSkipsCommentedAndScriptedMainTagsAndKeepsAdHocIDs() {
        let html = """
        <html><head><script>var s = "<main>fake script main</main>";</script></head>
        <body>
          <!-- <main><p>commented out old main</p></main> -->
          <main><section id="ad-hoc-queries"><h2>Ad-hoc queries</h2><p>Real page body text that is clearly visible and longer than two hundred characters to ensure the main region is kept directly without needing the body fallback path at all.</p></section></main>
        </body></html>
        """
        let text = HTMLText.markdown(from: html, baseURL: nil).text
        XCTAssertTrue(text.contains("Ad-hoc queries"), text)
        XCTAssertTrue(text.contains("Real page body text"), text)
        XCTAssertFalse(text.contains("fake script main"), text)
        XCTAssertFalse(text.contains("commented out"), text)
    }

    func testDropsUnusableLinksButKeepsTheirText() {
        let html = "<body><p><a href=\"#top\">Top</a> <a href=\"javascript:void(0)\">Run</a> <a href=\"mailto:a@b.c\">Mail</a> <a href=\"https://x.test/\">X</a></p></body>"
        let text = HTMLText.markdown(from: html, baseURL: nil).text
        XCTAssertEqual(text, "Top Run Mail [X](https://x.test/)")
    }

    func testSurvivesBrokenMarkup() {
        let html = "<body><p>a < b and <unclosed <p>next <a href='/x'>link"
        let text = HTMLText.markdown(from: html, baseURL: URL(string: "https://e.test"))
        XCTAssertTrue(text.text.contains("a < b"), text.text)
    }

    func testPlainTextPagesPassThrough() {
        let response = WebFetchRequest.Response(status: 200, contentType: "text/plain; charset=utf-8", location: nil, body: Data("  hello\nworld  ".utf8), truncated: false)
        let page = WebFetchTool.page(from: response, url: URL(string: "https://e.test/a.txt")!)
        XCTAssertEqual(page.content, "hello\nworld")
        XCTAssertNil(page.title)
        XCTAssertEqual(page.contentType, "text/plain")
    }

    func testLongPagesAreTruncated() {
        let html = "<body>" + String(repeating: "<p>\(String(repeating: "word ", count: 40))</p>", count: 200) + "</body>"
        let response = WebFetchRequest.Response(status: 200, contentType: "text/html", location: nil, body: Data(html.utf8), truncated: false)
        let page = WebFetchTool.page(from: response, url: URL(string: "https://e.test")!)
        XCTAssertTrue(page.truncated)
        XCTAssertLessThanOrEqual(page.content.count, WebFetchTool.maxContentChars)
    }

    func testDecodesLatin1WhenDeclared() {
        let data = Data([0x63, 0x61, 0x66, 0xE9]) // "café" in ISO-8859-1
        XCTAssertEqual(WebFetchTool.decode(data, contentType: "text/plain; charset=iso-8859-1"), "café")
    }
}
