import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Posts a request to a server on this computer and reads the answer as it comes in. On Linux, `URLSession` keeps a
/// core busy for as long as an answer takes.
enum LocalHTTPStream {
    static func canSend(_ request: URLRequest) -> Bool {
        #if canImport(Darwin)
        return false
        #else
        return address(of: request) != nil
        #endif
    }

    private static func address(of request: URLRequest) -> (host: String, port: UInt16)? {
        guard let url = request.url, url.scheme?.lowercased() == "http", let host = url.host, ["127.0.0.1", "localhost"].contains(host),
              let port = UInt16(exactly: url.port ?? 80) else { return nil }
        return (host, port)
    }

    /// Returns when the answer is complete, or when `isCancelled` returns true.
    static func run(
        _ request: URLRequest,
        isCancelled: () -> Bool,
        onStatus: (Int) -> Void,
        onData: (Data) -> Void
    ) throws {
        guard let address = address(of: request), let url = request.url else { throw RunError("The server is not on this computer.") }
        let fd = try connect(port: address.port)
        defer { ServeSocket.close(fd) }

        let body = request.httpBody ?? Data()
        let path = url.path(percentEncoded: true) + (url.query(percentEncoded: true).map { "?" + $0 } ?? "")
        var head = "\(request.httpMethod ?? "GET") \(path) HTTP/1.1\r\nHost: \(address.host):\(address.port)\r\n"
        for (name, value) in request.allHTTPHeaderFields ?? [:] { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        try send(Data(head.utf8) + body, to: fd)

        var parser = Parser(), buffer = [UInt8](repeating: 0, count: 65_536), waited = 0.0
        while !parser.isComplete, !isCancelled() {
            guard isReadable(fd, milliseconds: 40) else {
                waited += 0.04
                if waited > request.timeoutInterval { throw RunError("The request timed out.") }
                continue
            }
            waited = 0
            let count = ServeSocket.recvBytes(fd, into: &buffer)
            if count < 0 { throw RunError("The network connection was lost.") }
            let hadStatus = parser.status != nil
            let data = try count == 0 ? parser.end() : parser.add(buffer[..<count])
            if !hadStatus, let status = parser.status { onStatus(status) }
            if !data.isEmpty { onData(data) }
        }
    }

    /// The headers and the body of one answer, with or without chunks.
    struct Parser {
        private(set) var status: Int?
        private(set) var isComplete = false
        private var pending: [UInt8] = []
        private var isChunked = false
        /// What is left of the body, or of the chunk. Nil for a body that ends when the server closes the connection.
        private var left: Int?

        mutating func add(_ bytes: some Sequence<UInt8>) throws -> Data {
            guard !isComplete else { return Data() }
            pending += bytes
            while status == nil {
                guard let end = pending.firstRange(of: Array("\r\n\r\n".utf8)) else { return Data() }
                let lines = String(decoding: pending[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                pending.removeSubrange(..<end.upperBound)
                let words = lines[0].split(separator: " ")
                guard words.count > 1, words[0].hasPrefix("HTTP/"), let code = Int(words[1]) else { throw RunError("The server sent an answer that is not HTTP.") }
                if (100..<200).contains(code) { continue }
                status = code
                for line in lines.dropFirst() {
                    let field = line.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                    guard field.count == 2 else { continue }
                    if field[0] == "transfer-encoding", field[1].contains("chunked") { isChunked = true }
                    if field[0] == "content-length" {
                        guard let length = Int(field[1]), length >= 0 else {
                            throw RunError("The server sent an answer that is not HTTP.")
                        }
                        left = length
                    }
                }
                if isChunked { left = nil }
            }
            return try isChunked ? chunks() : plain()
        }

        mutating func end() throws -> Data {
            guard status != nil, isComplete || (!isChunked && left == nil) else { throw RunError("The network connection was lost.") }
            isComplete = true
            return Data()
        }

        private mutating func plain() -> Data {
            let part = Data(pending.prefix(left ?? pending.count))
            pending.removeAll()
            left = left.map { $0 - part.count }
            isComplete = left == 0
            return part
        }

        private mutating func chunks() throws -> Data {
            var body = Data()
            while true {
                if let size = left {
                    // A line break follows each chunk.
                    guard size <= Int.max - 2 else { throw RunError("The server sent an answer that is not HTTP.") }
                    guard pending.count >= size + 2 else { return body }
                    body += pending[..<size]
                    pending.removeSubrange(..<(size + 2))
                    left = nil
                }
                guard let end = pending.firstRange(of: Array("\r\n".utf8)) else { return body }
                let line = String(decoding: pending[..<end.lowerBound], as: UTF8.self)
                guard let size = Int(line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else {
                    throw RunError("The server sent an answer that is not HTTP.")
                }
                pending.removeSubrange(..<end.upperBound)
                if size == 0 {
                    isComplete = true
                    return body
                }
                left = size
            }
        }
    }

    // MARK: - Sockets

    private static func connect(port: UInt16) throws -> ServeSocket.Handle {
        try ServeSocket.startup()
        var address = sockaddr_in()
        address.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: [127, 0, 0, 1]) }
        #if os(Windows)
        address.sin_family = ADDRESS_FAMILY(AF_INET)
        let fd = WinSDK.socket(AF_INET, SOCK_STREAM, 0)
        guard fd != INVALID_SOCKET else { throw RunError("Could not open socket: \(ServeSocket.lastErrorDescription()).") }
        _ = SetHandleInformation(HANDLE(bitPattern: UInt(fd)), DWORD(HANDLE_FLAG_INHERIT), 0)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: SOCKADDR.self, capacity: 1) { WinSDK.connect(fd, $0, Int32(MemoryLayout<sockaddr_in>.size)) }
        }
        #else
        address.sin_family = sa_family_t(AF_INET)
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw RunError("Could not open socket: \(ServeSocket.lastErrorDescription()).") }
        // A command that the chat runs must not keep the connection open.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Glibc)
                Glibc.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #else
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                #endif
            }
        }
        #endif
        guard result == 0 else {
            let reason = ServeSocket.lastErrorDescription()
            ServeSocket.close(fd)
            throw RunError("Could not connect to the server: \(reason).")
        }
        return fd
    }

    private static func send(_ data: Data, to fd: ServeSocket.Handle) throws {
        try data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let count = ServeSocket.sendBytes(fd, base: raw.baseAddress! + sent, count: raw.count - sent)
                guard count > 0 else { throw RunError("The network connection was lost.") }
                sent += count
            }
        }
    }

    private static func isReadable(_ fd: ServeSocket.Handle, milliseconds: Int32) -> Bool {
        #if os(Windows)
        var item = WSAPOLLFD(fd: fd, events: Int16(POLLRDNORM), revents: 0)
        return WSAPoll(&item, 1, milliseconds) != 0
        #else
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&item, 1, milliseconds) > 0
        #endif
    }
}
