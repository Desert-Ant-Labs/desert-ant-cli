import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

// MARK: - Structured Diagnostic Logger (stderr only)

/// Writes diagnostic lines strictly to stderr so stdio JSON-RPC framing stays clean.
final class MCPLogger: @unchecked Sendable {
    private let lock = NSLock()
    private var minLevel: MCPLogLevel
    private let sink: @Sendable (String) -> Void

    init(
        minLevel: MCPLogLevel = .warning,
        sink: @escaping @Sendable (String) -> Void = { Terminal.writeError($0) }
    ) {
        self.minLevel = minLevel
        self.sink = sink
    }

    func setLevel(_ level: MCPLogLevel) {
        lock.lock()
        minLevel = level
        lock.unlock()
    }

    func currentLevel() -> MCPLogLevel {
        lock.lock()
        defer { lock.unlock() }
        return minLevel
    }

    func log(_ level: MCPLogLevel, _ message: String) {
        lock.lock()
        let allowed = level >= minLevel
        lock.unlock()
        guard allowed else { return }
        sink("[desertant-mcp] [\(level.rawValue)] \(message)\n")
    }
}

// MARK: - Transport Abstraction

enum MCPTransportError: Error, Sendable, CustomStringConvertible {
    case messageTooLarge(Int)
    case malformedHeader(String)
    case writeFailed(Int32)

    var description: String {
        switch self {
        case .messageTooLarge(let size):
            return "Incoming MCP message exceeds limit (\(size) bytes)."
        case .malformedHeader(let detail):
            return "Malformed MCP frame header: \(detail)"
        case .writeFailed(let code):
            return "Failed to write MCP frame (errno \(code))."
        }
    }
}

/// Pluggable wire transport for `MCPServer`. Implement this protocol to host the
/// same server over stdio, Streamable HTTP, Unix sockets, or in-memory test pipes.
protocol MCPTransport: Sendable {
    /// Reads the next raw JSON-RPC message payload, or returns `nil` on clean EOF.
    func readMessage() async throws -> Data?
    /// Writes a single raw JSON-RPC message payload.
    func writeMessage(_ data: Data) async throws
}

// MARK: - Stdio Transport

/// Newline-delimited JSON-RPC transport over file descriptors with stdout isolation.
///
/// `makeIsolated()` duplicates `STDOUT_FILENO` for exclusive JSON-RPC output and
/// redirects fd 1 to `STDERR_FILENO` so stray prints from C kernels, Metal, Core ML,
/// or child processes can never corrupt the MCP stream.
///
/// Accepts both standard MCP newline-delimited JSON and LSP-style `Content-Length`
/// headers on input.
final class MCPStdioTransport: MCPTransport, @unchecked Sendable {
    static let defaultMaxMessageBytes = 32 * 1024 * 1024

    private let readFD: Int32
    private let writeFD: Int32
    private let ownsWriteFD: Bool
    private let maxMessageBytes: Int
    private let readLock = NSLock()
    private let writeLock = NSLock()
    private let readQueue = DispatchQueue(label: "desertant.mcp.stdio.read", qos: .userInitiated)
    private var buffer: [UInt8] = []
    private var reachedEOF = false

    init(
        readFD: Int32,
        writeFD: Int32,
        ownsWriteFD: Bool = false,
        maxMessageBytes: Int = MCPStdioTransport.defaultMaxMessageBytes
    ) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.ownsWriteFD = ownsWriteFD
        self.maxMessageBytes = maxMessageBytes
    }

    deinit {
        if ownsWriteFD {
            #if os(Windows)
            _ = _close(writeFD)
            #else
            _ = close(writeFD)
            #endif
        }
    }

    /// Isolates process stdout onto a private duplicated descriptor and redirects fd 1 -> fd 2.
    static func makeIsolated(maxMessageBytes: Int = defaultMaxMessageBytes) -> MCPStdioTransport {
        fflush(nil)
        #if os(Windows)
        let duped = _dup(1)
        if duped >= 0 {
            _ = _dup2(2, 1)
            return MCPStdioTransport(readFD: 0, writeFD: duped, ownsWriteFD: true, maxMessageBytes: maxMessageBytes)
        }
        return MCPStdioTransport(readFD: 0, writeFD: 1, ownsWriteFD: false, maxMessageBytes: maxMessageBytes)
        #else
        let duped = dup(STDOUT_FILENO)
        if duped >= 0 {
            _ = fcntl(duped, F_SETFD, FD_CLOEXEC)
            _ = dup2(STDERR_FILENO, STDOUT_FILENO)
            return MCPStdioTransport(readFD: STDIN_FILENO, writeFD: duped, ownsWriteFD: true, maxMessageBytes: maxMessageBytes)
        }
        return MCPStdioTransport(readFD: STDIN_FILENO, writeFD: STDOUT_FILENO, ownsWriteFD: false, maxMessageBytes: maxMessageBytes)
        #endif
    }

    func readMessage() async throws -> Data? {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                do {
                    let data = try self.readMessageSync()
                    continuation.resume(returning: data)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func writeMessage(_ data: Data) async throws {
        var payload = Array(data)
        // MCP stdio messages are newline-delimited; strip any raw CR/LF inside the frame.
        if payload.contains(0x0A) || payload.contains(0x0D) {
            payload = payload.filter { $0 != 0x0A && $0 != 0x0D }
        }
        payload.append(0x0A)
        try writeAll(payload)
    }

    // MARK: - Framing Engine

    private func readMessageSync() throws -> Data? {
        readLock.lock()
        defer { readLock.unlock() }

        while true {
            guard let line = try readLineLocked() else {
                return nil
            }
            let trimmed = trimASCIIWhitespace(line)
            if trimmed.isEmpty {
                continue
            }

            // Support optional LSP-style header blocks (`Content-Length` / `Content-Type` in any order)
            // alongside standard MCP newline-delimited JSON.
            if let firstHeader = parseHeaderLine(trimmed) {
                var contentLength: Int?
                if firstHeader.name == "content-length" {
                    guard let parsed = Int(firstHeader.value) else {
                        throw MCPTransportError.malformedHeader("Invalid Content-Length '\(firstHeader.value)'.")
                    }
                    contentLength = parsed
                }
                while let headerLine = try readLineLocked() {
                    let cleanHeader = trimASCIIWhitespace(headerLine)
                    if cleanHeader.isEmpty {
                        break
                    }
                    if let parsedHeader = parseHeaderLine(cleanHeader), parsedHeader.name == "content-length" {
                        guard let parsed = Int(parsedHeader.value) else {
                            throw MCPTransportError.malformedHeader("Invalid Content-Length '\(parsedHeader.value)'.")
                        }
                        contentLength = parsed
                    }
                }
                guard let contentLength else {
                    throw MCPTransportError.malformedHeader("Header block missing Content-Length.")
                }
                guard contentLength >= 0, contentLength <= maxMessageBytes else {
                    throw MCPTransportError.messageTooLarge(contentLength)
                }
                let body = try readExactLocked(count: contentLength)
                guard body.count == contentLength else {
                    return nil
                }
                return Data(body)
            }

            return Data(trimmed)
        }
    }

    private func readLineLocked() throws -> [UInt8]? {
        while true {
            if let nlIndex = buffer.firstIndex(of: 0x0A) {
                var line = Array(buffer[..<nlIndex])
                buffer.removeFirst(nlIndex + 1)
                if line.last == 0x0D {
                    line.removeLast()
                }
                return line
            }
            if reachedEOF {
                guard !buffer.isEmpty else { return nil }
                let rest = buffer
                buffer.removeAll(keepingCapacity: false)
                return rest
            }
            if buffer.count > maxMessageBytes {
                throw MCPTransportError.messageTooLarge(buffer.count)
            }
            fillBufferLocked()
        }
    }

    private func readExactLocked(count: Int) throws -> [UInt8] {
        while buffer.count < count && !reachedEOF {
            fillBufferLocked()
        }
        let take = min(count, buffer.count)
        let out = Array(buffer[..<take])
        buffer.removeFirst(take)
        return out
    }

    private func fillBufferLocked() {
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n: Int = chunk.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                #if os(Windows)
                return Int(_read(readFD, base, UInt32(raw.count)))
                #else
                return read(readFD, base, raw.count)
                #endif
            }
            if n > 0 {
                buffer.append(contentsOf: chunk[..<n])
                return
            } else if n == 0 {
                reachedEOF = true
                return
            } else {
                if errno == EINTR || errno == EAGAIN {
                    continue
                }
                reachedEOF = true
                return
            }
        }
    }

    private func writeAll(_ bytes: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let remaining = raw.count - offset
                let ptr = base.advanced(by: offset)
                #if os(Windows)
                let written = Int(_write(writeFD, ptr, UInt32(min(remaining, Int(Int32.max)))))
                #else
                let written = write(writeFD, ptr, remaining)
                #endif
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    throw MCPTransportError.writeFailed(errno)
                }
            }
        }
    }

    private func trimASCIIWhitespace(_ bytes: [UInt8]) -> [UInt8] {
        var start = 0
        var end = bytes.count
        while start < end && (bytes[start] == 0x20 || bytes[start] == 0x09 || bytes[start] == 0x0D) {
            start += 1
        }
        while end > start && (bytes[end - 1] == 0x20 || bytes[end - 1] == 0x09 || bytes[end - 1] == 0x0D) {
            end -= 1
        }
        return start == 0 && end == bytes.count ? bytes : Array(bytes[start..<end])
    }

    private func parseHeaderLine(_ line: [UInt8]) -> (name: String, value: String)? {
        guard let text = String(bytes: line, encoding: .utf8),
              let colon = text.firstIndex(of: ":") else {
            return nil
        }
        let name = text[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard name == "content-length" || name == "content-type" else {
            return nil
        }
        let value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return (name, value)
    }
}

// MARK: - In-Memory Test Transport

/// Deterministic transport for unit tests and embedded harnesses.
actor MCPMemoryTransport: MCPTransport {
    private var incoming: [Data]
    private var cursor = 0
    private var outgoing: [Data] = []

    init(messages: [String]) {
        self.incoming = messages.map { Data($0.utf8) }
    }

    init(dataMessages: [Data]) {
        self.incoming = dataMessages
    }

    func readMessage() async throws -> Data? {
        guard cursor < incoming.count else { return nil }
        let next = incoming[cursor]
        cursor += 1
        return next
    }

    func writeMessage(_ data: Data) async throws {
        outgoing.append(data)
    }

    func sentStrings() -> [String] {
        outgoing.compactMap { String(data: $0, encoding: .utf8) }
    }
}
