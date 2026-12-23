#if !os(Windows)
import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Reads one whole HTTP request, headers and body, from a mock server's client socket.
/// Linux resets a connection that closes with unread bytes, and the client then loses the reply.
func readMockRequest(from fd: Int32) -> String {
    var request = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
        if let headerEnd = request.range(of: Data("\r\n\r\n".utf8))?.upperBound {
            let headers = String(decoding: request[..<headerEnd], as: UTF8.self).lowercased()
            let length = headers.components(separatedBy: "\r\n")
                .first { $0.hasPrefix("content-length:") }
                .flatMap { Int($0.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) } ?? 0
            if request.count >= headerEnd + length { break }
        }
        let count = read(fd, &buffer, buffer.count)
        guard count > 0 else { break }
        request.append(contentsOf: buffer.prefix(count))
    }
    return String(decoding: request, as: UTF8.self)
}
#endif
