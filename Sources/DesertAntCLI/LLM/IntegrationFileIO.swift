import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Shared cross-platform concurrency and atomic-file primitives for the Desert Ant CLI
/// integration files (`locks.json`, `permissions.json`, `history/index.json`, `*.jsonl`).
///
/// Follows the rules in `docs/integration/README.md`:
/// - Exclusive sibling `.lock` file opened with `O_NOFOLLOW` on POSIX, non-blocking lock attempts
///   in a short backoff loop with a 2s timeout, never unlinking the lock file while holding it.
/// - Atomic private (`0600`) temp-file write + `fsync` + `rename(2)` (or `MoveFileExW` on Windows).
/// - Unknown-field-preserving JSON object serialization so newer CLI versions and external clients
///   can share state files without overwriting each other's metadata.
enum IntegrationFileIO {
    enum IOError: Error, CustomStringConvertible {
        case lockTimeout(String)
        case lockOpenFailed(String)
        case writeFailed(String)

        var description: String {
            switch self {
            case .lockTimeout(let p): return "Timed out waiting for lock on \(p)."
            case .lockOpenFailed(let p): return "Could not open lock file \(p)."
            case .writeFailed(let p): return "Could not write \(p)."
            }
        }
    }

    static func lockFileURL(for target: URL) -> URL {
        URL(fileURLWithPath: target.path + ".lock")
    }

    /// Runs `body` while holding an exclusive advisory lock on `<target>.lock`.
    @discardableResult
    static func withFileLock<T>(
        for target: URL,
        timeoutSeconds: TimeInterval = 2.0,
        body: () throws -> T
    ) throws -> T {
        let fm = FileManager.default
        let dir = target.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if !os(Windows)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        #endif

        let lockURL = lockFileURL(for: target)
        let deadline = Date().timeIntervalSinceReferenceDate + max(0.05, timeoutSeconds)

        #if os(Windows)
        let widePath = Array(lockURL.path.utf16) + [0]
        let handle = widePath.withUnsafeBufferPointer { ptr in
            CreateFileW(
                ptr.baseAddress,
                DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil,
                DWORD(OPEN_ALWAYS),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            throw IOError.lockOpenFailed(lockURL.path)
        }
        defer { CloseHandle(handle) }

        var overlapped = OVERLAPPED()
        var acquired = false
        while true {
            if LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY), 0, 1, 0, &overlapped) {
                acquired = true
                break
            }
            if Date().timeIntervalSinceReferenceDate >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard acquired else {
            throw IOError.lockTimeout(lockURL.path)
        }
        defer {
            var unlockOverlapped = OVERLAPPED()
            _ = UnlockFileEx(handle, 0, 1, 0, &unlockOverlapped)
        }
        return try body()
        #else
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw IOError.lockOpenFailed(lockURL.path)
        }
        defer { close(fd) }

        var acquired = false
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                acquired = true
                break
            }
            let err = errno
            if err != EWOULDBLOCK && err != EINTR {
                throw IOError.lockOpenFailed(lockURL.path)
            }
            if Date().timeIntervalSinceReferenceDate >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard acquired else {
            throw IOError.lockTimeout(lockURL.path)
        }
        defer {
            _ = flock(fd, LOCK_UN)
        }
        return try body()
        #endif
    }

    /// Atomically writes `data` to `url` with `0600` permissions (dir `0700`), `O_NOFOLLOW` temp file,
    /// `fsync`, and atomic replace.
    static func writePrivateAtomic(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        #if !os(Windows)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let tmpName = ".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName)
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw IOError.writeFailed(url.path)
        }
        let ok: Bool = data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                let n = write(fd, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                offset += n
            }
            return true
        }
        if ok {
            _ = fsync(fd)
        }
        close(fd)
        guard ok else {
            unlink(tmpURL.path)
            throw IOError.writeFailed(url.path)
        }
        if rename(tmpURL.path, url.path) != 0 {
            unlink(tmpURL.path)
            throw IOError.writeFailed(url.path)
        }
        #else
        let tmpName = ".\(url.lastPathComponent).tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName)
        try data.write(to: tmpURL, options: [])
        let src = Array(tmpURL.path.utf16) + [0]
        let dst = Array(url.path.utf16) + [0]
        var moved = false
        for _ in 0..<5 {
            moved = src.withUnsafeBufferPointer { s in
                dst.withUnsafeBufferPointer { d in
                    MoveFileExW(s.baseAddress, d.baseAddress, DWORD(MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
                }
            }
            if moved { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        if !moved {
            try? fm.removeItem(at: tmpURL)
            throw IOError.writeFailed(url.path)
        }
        #endif
    }

    /// Reads up to `maxBytes` from a regular non-symlink file (`O_NOFOLLOW` on POSIX).
    /// Returns `nil` if the file is missing, is a symlink, or exceeds `maxBytes`.
    static func readBoundedNoFollow(from url: URL, maxBytes: Int) -> Data? {
        guard maxBytes > 0 else { return nil }
        #if !os(Windows)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return nil
        }
        if st.st_size > Int64(maxBytes) {
            return nil
        }
        var data = Data()
        let chunkSize = min(65_536, maxBytes)
        var buf = [UInt8](repeating: 0, count: chunkSize)
        while data.count <= maxBytes {
            let n = read(fd, &buf, min(chunkSize, maxBytes - data.count + 1))
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            data.append(contentsOf: buf[0..<n])
            if data.count > maxBytes { return nil }
        }
        return data
        #else
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size <= Int64(maxBytes) else {
            return nil
        }
        return try? Data(contentsOf: url)
        #endif
    }

    /// Reads a JSON object dictionary from `url`, returning `[:]` when the file does not exist or is not an object.
    static func readJSONObject(from url: URL) -> [String: Any] {
        guard let data = try? Data(contentsOf: url),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    /// Serializes a JSON object dictionary deterministically with pretty-printing and sorted keys,
    /// terminating with a trailing newline, and writes it atomically with `0600` permissions.
    static func writeJSONObject(_ object: [String: Any], to url: URL) throws {
        var opts: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys]
        if #available(macOS 10.15, *) {
            opts.insert(.withoutEscapingSlashes)
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: opts)
        if data.last != 0x0A {
            data.append(0x0A)
        }
        try writePrivateAtomic(data, to: url)
    }

    /// File identity token (`mtime` + `inode` + `size`) for cheap change detection before checks.
    struct FileStamp: Equatable, Sendable {
        let exists: Bool
        let inode: UInt64
        let size: UInt64
        let mtimeNs: Int64
    }

    static func fileStamp(at path: String) -> FileStamp {
        #if !os(Windows)
        var st = stat()
        guard stat(path, &st) == 0 else {
            return FileStamp(exists: false, inode: 0, size: 0, mtimeNs: 0)
        }
        #if canImport(Darwin)
        let ns = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        #else
        let ns = Int64(st.st_mtim.tv_sec) * 1_000_000_000 + Int64(st.st_mtim.tv_nsec)
        #endif
        return FileStamp(exists: true, inode: UInt64(st.st_ino), size: UInt64(max(0, st.st_size)), mtimeNs: ns)
        #else
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else {
            return FileStamp(exists: false, inode: 0, size: 0, mtimeNs: 0)
        }
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return FileStamp(exists: true, inode: 0, size: size, mtimeNs: Int64(mtime * 1_000_000_000))
        #endif
    }
}
