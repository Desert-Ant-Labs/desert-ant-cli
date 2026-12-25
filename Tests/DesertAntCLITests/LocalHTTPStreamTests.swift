import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import DesertAntCLI

final class LocalHTTPStreamTests: XCTestCase {
    private func parse(_ text: String, step: Int) throws -> (status: Int?, body: String, complete: Bool) {
        var parser = LocalHTTPStream.Parser(), body = Data()
        let bytes = Array(text.utf8)
        for start in stride(from: 0, to: bytes.count, by: step) { body += try parser.add(bytes[start..<min(start + step, bytes.count)]) }
        if !parser.isComplete { body += try parser.end() }
        return (parser.status, String(decoding: body, as: UTF8.self), parser.isComplete)
    }

    func testReadsEveryKindOfBody() throws {
        for step in [1, 2, 7, 1_000] {
            for (text, status, body) in [
                ("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\ndata: {}\n\ndata: [DONE]\n\n", 200, "data: {}\n\ndata: [DONE]\n\n"),
                ("HTTP/1.1 400 Bad Request\r\nContent-Length: 3\r\n\r\nno!", 400, "no!"),
                ("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\ntransfer-encoding: Chunked\r\n\r\n5\r\nhello\r\n6;x=1\r\n caf\u{E9}\r\n0\r\n\r\n", 200, "hello caf\u{E9}"),
            ] {
                let result = try parse(text, step: step)
                XCTAssertEqual(result.status, status)
                XCTAssertEqual(result.body, body)
                XCTAssertTrue(result.complete)
            }
        }
    }

    func testAnAnswerThatStopsHalfwayIsAnError() {
        for text in ["", "HTTP/1.1 200 OK\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhalf", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel", "hello\r\n\r\n"] {
            XCTAssertThrowsError(try parse(text, step: 3), text)
        }
    }

    /// A server that answers one request, and waits before the last part.
    private func serve(_ parts: [String], pause: Double, received: @escaping @Sendable (String) -> Void) throws -> UInt16 {
        try ServeSocket.startup()
        for port in UInt16.random(in: 20_000...50_000)... {
            guard let fd = try? ServeSocket.openListening(host: "127.0.0.1", port: port) else { continue }
            Thread.detachNewThread {
                defer { ServeSocket.close(fd) }
                guard let client = ServeSocket.acceptClient(fd) else { return }
                defer { ServeSocket.close(client) }
                var buffer = [UInt8](repeating: 0, count: 65_536), text = ""
                while !text.hasSuffix("END") {
                    let count = ServeSocket.recvBytes(client, into: &buffer)
                    guard count > 0 else { return }
                    text += String(decoding: buffer[..<count], as: UTF8.self)
                }
                received(text)
                for (index, part) in parts.enumerated() {
                    if index > 0 { Thread.sleep(forTimeInterval: pause) }
                    let bytes = Array(part.utf8)
                    _ = bytes.withUnsafeBytes { ServeSocket.sendBytes(client, base: $0.baseAddress!, count: $0.count) }
                }
            }
            return port
        }
        throw RunError("no port")
    }

    private func request(_ port: UInt16) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/chat?a=b%20c")!)
        request.httpMethod = "POST"
        request.httpBody = Data((String(repeating: "x", count: 300_000) + "END").utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func testPostsAndStreams() throws {
        let seen = Seen()
        let port = try serve(["HTTP/1.1 200 OK\r\nConnection: close\r\n\r\none ", "two ", "three"], pause: 0.1) { seen.add($0) }
        var status = 0, parts: [String] = []
        try LocalHTTPStream.run(request(port), isCancelled: { false }, onStatus: { status = $0 }, onData: { parts.append(String(decoding: $0, as: UTF8.self)) })
        XCTAssertEqual(status, 200)
        XCTAssertEqual(parts.joined(), "one two three")
        XCTAssertGreaterThan(parts.count, 1, "The answer came in one piece")
        XCTAssertTrue(seen.text.hasPrefix("POST /v1/chat?a=b%20c HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"), String(seen.text.prefix(200)))
        XCTAssertTrue(seen.text.contains("Content-Length: 300003\r\n"))
    }

    func testCancelStopsWaiting() throws {
        let port = try serve(["HTTP/1.1 200 OK\r\n\r\none ", "two"], pause: 5) { _ in }
        let start = Date()
        var body = Data()
        try LocalHTTPStream.run(request(port), isCancelled: { Date().timeIntervalSince(start) > 0.5 }, onStatus: { _ in }, onData: { body += $0 })
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(String(decoding: body, as: UTF8.self), "one ")
    }

    func testNoServerIsAnError() {
        XCTAssertThrowsError(try LocalHTTPStream.run(request(1), isCancelled: { false }, onStatus: { _ in }, onData: { _ in }))
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ""
        var text: String { lock.withLock { value } }
        func add(_ text: String) { lock.withLock { value += text } }
    }
}
