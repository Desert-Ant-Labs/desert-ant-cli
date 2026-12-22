import Foundation
import XCTest
@testable import DesertAntCLI

final class WebSearchTests: XCTestCase {
    private func call(_ args: [String: ToolJSONValue]) -> ParsedToolCall {
        ParsedToolCall(id: "call_ws_1", name: WebSearchTool.name, arguments: .object(args))
    }

    private func tempAuthFile() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-tavily-tests-\(UUID().uuidString)", isDirectory: true)
        return dir.appendingPathComponent("tavily-auth.json")
    }

    // MARK: - PKCE & SHA-256

    func testSHA256MatchesNISTAndRFC7636Vectors() {
        func hex(_ data: Data) -> String {
            data.map { String(format: "%02x", $0) }.joined()
        }
        // Empty string
        XCTAssertEqual(
            hex(PKCECrypto.sha256(Data())),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        // "abc"
        XCTAssertEqual(
            hex(PKCECrypto.sha256(Data("abc".utf8))),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        // RFC 7636 Appendix B test vector
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        XCTAssertEqual(
            PKCECrypto.codeChallenge(for: verifier),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    // MARK: - Arguments & Approval Action

    func testValidatesAndClampsSearchArguments() throws {
        let parsed = try WebSearchTool.parseArgs(from: call([
            "query": .string("  swift concurrency  "),
            "max_results": .number(50),
            "topic": .string("NEWS"),
            "time_range": .string("week"),
        ]))
        XCTAssertEqual(parsed.query, "swift concurrency")
        XCTAssertEqual(parsed.maxResults, 10)
        XCTAssertEqual(parsed.topic, "news")
        XCTAssertEqual(parsed.timeRange, "week")

        let floatParsed = try WebSearchTool.parseArgs(from: call([
            "query": .string("swift"),
            "max_results": .number(5.9),
        ]))
        XCTAssertEqual(floatParsed.maxResults, 5)

        let minClamped = try WebSearchTool.validateArgs(query: "test", maxResults: -3, topic: "bogus", timeRange: "decade")
        XCTAssertEqual(minClamped.maxResults, 1)
        XCTAssertNil(minClamped.topic)
        XCTAssertNil(minClamped.timeRange)

        XCTAssertThrowsError(try WebSearchTool.validateArgs(query: "   "))
        XCTAssertThrowsError(try WebSearchTool.parseArgs(from: call([:])))
    }

    func testActionScopesToTavilyHost() throws {
        let action = try WebSearchTool.action(for: call(["query": .string("Desert Ant Labs")]))
        XCTAssertEqual(action.kind, .network)
        XCTAssertEqual(action.tool, "web_search")
        XCTAssertEqual(action.scope, "web search (Tavily)")
        XCTAssertEqual(action.summary, "Search web for \"Desert Ant Labs\"")
    }

    // MARK: - MCP SSE & JSON Parsing

    func testParsesTavilySSEResponse() throws {
        let innerJSON = #"{"query":"swift","answer":"Swift is a language.","results":[{"url":"https://swift.org","title":"Swift.org","score":0.95234,"content":"Open source programming language."}]}"#
        let escaped = String(data: try JSONEncoder().encode(innerJSON), encoding: .utf8)!
        let sse = "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\(escaped)}]}}\r\n\r\n"

        let out = try WebSearchTool.parseMCPResponse(data: Data(sse.utf8), query: "swift", authMode: .keyless)
        XCTAssertEqual(out.query, "swift")
        XCTAssertEqual(out.provider, "tavily")
        XCTAssertEqual(out.authMode, "keyless")
        XCTAssertEqual(out.answer, "Swift is a language.")
        XCTAssertEqual(out.results.count, 1)
        XCTAssertEqual(out.results[0].title, "Swift.org")
        XCTAssertEqual(out.results[0].url, "https://swift.org")
        XCTAssertEqual(out.results[0].score, 0.952)
        XCTAssertFalse(out.truncated)
    }

    func testDetectsKeylessRateLimitAndAuthErrorsWithRedaction() {
        let rateLimitSSE = #"event: message\#n"#.replacingOccurrences(of: "\\#n", with: "\n")
            + #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"error\":\"Search failed\",\"status\":429,\"detail\":{\"error\":\"Rate limit exceeded\"}}"}]}}"#
        do {
            _ = try WebSearchTool.parseMCPResponse(data: Data(rateLimitSSE.utf8), query: "q", authMode: .keyless)
            XCTFail("expected rate limit error")
        } catch let err as WebSearchTool.SearchError {
            XCTAssertTrue(err.rateLimited)
            XCTAssertTrue(err.message.contains("da web login"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Real Tavily keyless monthly cap payload (HTTP 200, isError false, `code` + `message`, no `error`/`results`).
        let capJSON = #"{"jsonrpc":"2.0","id":1,"result":{"isError":false,"content":[{"type":"text","text":"{\"code\":\"monthly_cap_reached_bonus_eligible\",\"message\":\"You reached the monthly keyless Tavily limit.\"}"}]}}"#
        do {
            _ = try WebSearchTool.parseMCPResponse(data: Data(capJSON.utf8), query: "q", authMode: .keyless)
            XCTFail("expected rate limit error for monthly_cap_reached")
        } catch let err as WebSearchTool.SearchError {
            XCTAssertTrue(err.rateLimited)
            XCTAssertTrue(err.message.contains("da web login"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let secret = "tvly-super-secret-token-99999"
        let authErrJSON = #"{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"Failed with token tvly-super-secret-token-99999"}}"#
        do {
            _ = try WebSearchTool.parseMCPResponse(
                data: Data(authErrJSON.utf8),
                query: "q",
                authMode: .savedKey,
                secretToRedact: secret
            )
            XCTFail("expected error")
        } catch let err as WebSearchTool.SearchError {
            XCTAssertFalse(err.message.contains(secret))
            XCTAssertTrue(err.message.contains("[redacted]"))
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testSearchSendsKeylessHeaderOrBearerToken() async throws {
        var capturedHeaders: [String: String] = [:]
        let okSSE = #"event: message"# + "\n" + #"data: {"jsonrpc":"2.0","id":1,"result":{"content":[{"type":"text","text":"{\"query\":\"hi\",\"results\":[]}"}]}}"#

        // 1. Keyless mode sends X-Tavily-Access-Mode: keyless and no Authorization header.
        _ = try await WebSearchTool.search(
            try WebSearchTool.validateArgs(query: "hi"),
            auth: TavilyAuth.Resolved(mode: .keyless, bearerToken: nil, stored: nil),
            send: { _, headers, _ in
                capturedHeaders = headers
                return WebSearchHTTP.Response(status: 200, contentType: "text/event-stream", body: Data(okSSE.utf8), truncated: false)
            }
        )
        XCTAssertEqual(capturedHeaders["X-Tavily-Access-Mode"], "keyless")
        XCTAssertNil(capturedHeaders["Authorization"])

        // 2. Authenticated mode sends Authorization: Bearer <token> and no keyless header.
        _ = try await WebSearchTool.search(
            try WebSearchTool.validateArgs(query: "hi"),
            auth: TavilyAuth.Resolved(mode: .savedKey, bearerToken: "tvly-test-12345678", stored: nil),
            send: { _, headers, _ in
                capturedHeaders = headers
                return WebSearchHTTP.Response(status: 200, contentType: "text/event-stream", body: Data(okSSE.utf8), truncated: false)
            }
        )
        XCTAssertEqual(capturedHeaders["Authorization"], "Bearer tvly-test-12345678")
        XCTAssertNil(capturedHeaders["X-Tavily-Access-Mode"])
    }

    // MARK: - Credentials Storage, Precedence, Permissions & OAuth Refresh

    func testAPIKeyValidationAndFilePermissions() throws {
        let authFile = tempAuthFile()
        defer { try? FileManager.default.removeItem(at: authFile.deletingLastPathComponent()) }

        XCTAssertTrue(TavilyAuth.looksValidAPIKey("tvly-dev-abcdef123456"))
        XCTAssertFalse(TavilyAuth.looksValidAPIKey("sk-not-tavily-key"))
        XCTAssertFalse(TavilyAuth.looksValidAPIKey("tvly-short"))
        XCTAssertFalse(TavilyAuth.looksValidAPIKey("tvly-has space 12345"))

        XCTAssertThrowsError(try TavilyAuth.saveAPIKey("not-a-key", at: authFile))

        let secret = "tvly-dev-1234567890abcdef"
        try TavilyAuth.saveAPIKey(secret, at: authFile)

        #if !os(Windows)
        let attrs = try FileManager.default.attributesOfItem(atPath: authFile.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        #endif

        // Status never exposes the plaintext key.
        let status = TavilyAuth.status(env: [:], fileURL: authFile)
        XCTAssertEqual(status.mode, .savedKey)
        XCTAssertTrue(status.configured)
        XCTAssertEqual(status.maskedKey, "tvly-dev-...")
        let encoded = String(decoding: try JSONEncoder().encode(status), as: UTF8.self)
        XCTAssertFalse(encoded.contains(secret))

        // Environment variable takes precedence over saved key.
        let envStatus = TavilyAuth.status(env: ["TAVILY_API_KEY": "tvly-env-9876543210"], fileURL: authFile)
        XCTAssertEqual(envStatus.mode, .environmentKey)
        XCTAssertEqual(envStatus.maskedKey, "tvly-env-...")

        XCTAssertTrue(try TavilyAuth.remove(at: authFile))
        XCTAssertEqual(TavilyAuth.status(env: [:], fileURL: authFile).mode, .keyless)
    }

    func testPlainTextResultMentioningRateLimitDoesNotFalseError() throws {
        let okText = #"{"jsonrpc":"2.0","id":1,"result":{"isError":false,"content":[{"type":"text","text":"How to handle HTTP 429 rate limit and 401 unauthorized responses in Swift."}]}}"#
        let out = try WebSearchTool.parseMCPResponse(data: Data(okText.utf8), query: "rate limit", authMode: .keyless)
        XCTAssertEqual(out.answer, "How to handle HTTP 429 rate limit and 401 unauthorized responses in Swift.")
    }

    func testSlashInputRedactsTavilyAPIKey() {
        XCTAssertEqual(TavilyAuth.redactSlashInput("/web key tvly-dev-secret123456"), "/web key [redacted]")
        XCTAssertEqual(TavilyAuth.redactSlashInput("/web key clear"), "/web key clear")
        XCTAssertEqual(TavilyAuth.redactSlashInput("/web on"), "/web on")
    }

    func testOAuthAutoRefreshesSingleFlightWhenNearExpiry() async throws {
        let authFile = tempAuthFile()
        defer { try? FileManager.default.removeItem(at: authFile.deletingLastPathComponent()) }

        try TavilyAuth.saveOAuth(
            accessToken: "old-access",
            refreshToken: "refresh-1",
            expiresIn: 10, // expires within 60s window
            clientId: "client-1",
            at: authFile
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func inc() { lock.withLock { count += 1 } }
        }
        let counter = Counter()
        let refresher: @Sendable (TavilyAuth.StoredCredentials) async throws -> TavilyAuth.StoredCredentials = { stored in
            counter.inc()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return TavilyAuth.StoredCredentials(
                mode: "oauth",
                apiKey: nil,
                accessToken: "new-access",
                refreshToken: "refresh-2",
                expiresAt: Date().timeIntervalSince1970 + 3600,
                clientId: stored.clientId
            )
        }

        async let r1 = TavilyAuth.resolveFresh(env: [:], fileURL: authFile, refresher: refresher)
        async let r2 = TavilyAuth.resolveFresh(env: [:], fileURL: authFile, refresher: refresher)
        let (res1, res2) = await (r1, r2)

        XCTAssertEqual(counter.count, 1)
        XCTAssertEqual(res1.mode, .oauth)
        XCTAssertEqual(res1.bearerToken, "new-access")
        XCTAssertEqual(res2.bearerToken, "new-access")
        XCTAssertEqual(TavilyAuth.loadStored(at: authFile)?.accessToken, "new-access")
    }

    func testOAuthPendingStoreIsSingleUse() {
        let store = TavilyOAuth.PendingStore()
        let flow = TavilyOAuth.PendingFlow(
            state: "state-abc",
            codeVerifier: "ver-123",
            clientId: "cli-1",
            redirectURI: "http://127.0.0.1:8080/v1/web/search/oauth/callback",
            authURL: URL(string: "https://mcp.tavily.com/authorize?state=state-abc")!,
            createdAt: Date()
        )
        store.save(flow)
        XCTAssertNotNil(store.consume(state: "state-abc"))
        // Replay must fail.
        XCTAssertNil(store.consume(state: "state-abc"))
    }

    // MARK: - Executor & Status Integration

    func testExecutorDeclinesWebSearchWhenUserSaysNo() async {
        let executor = ToolExecutor(specialists: false, workspace: nil, web: true, permissions: ToolPermissions { _ in .deny })
        var ran = false
        let res = await executor.execute(call(["query": .string("latest swift release")]), willRun: { ran = true })
        XCTAssertTrue(res.isError)
        XCTAssertFalse(ran)
        XCTAssertEqual(res.summary, "Declined")
    }

    func testStatusSummaryFormatsWebSearch() {
        let summary = ChatStatusFile.formatToolSummary(name: "web_search", arguments: .object(["query": .string("Tavily API")]))
        XCTAssertEqual(summary, "Searching web for Tavily API")
    }
}
