import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Coordinates model weight downloads across concurrent async tasks in one process
/// (such as parallel `da mcp` or `da serve` tool calls) and across separate CLI processes
/// sharing the same model cache directory.
enum DownloadLock {
    private actor InProcessGate {
        private var held: Set<String> = []
        private var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

        func acquire(_ key: String) async {
            if !held.contains(key) {
                held.insert(key)
                return
            }
            await withCheckedContinuation { continuation in
                waiters[key, default: []].append(continuation)
            }
        }

        func release(_ key: String) {
            if var queue = waiters[key], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    waiters.removeValue(forKey: key)
                } else {
                    waiters[key] = queue
                }
                next.resume()
            } else {
                held.remove(key)
            }
        }
    }

    private final class SyncKeyTable: @unchecked Sendable {
        private let tableLock = NSLock()
        private var keyLocks: [String: NSLock] = [:]

        func lock(for key: String) -> NSLock {
            tableLock.lock()
            defer { tableLock.unlock() }
            if let existing = keyLocks[key] {
                return existing
            }
            let created = NSLock()
            keyLocks[key] = created
            return created
        }
    }

    private final class HeldFileLock: @unchecked Sendable {
        #if os(Windows)
        private var handle: HANDLE?
        init(handle: HANDLE) {
            self.handle = handle
        }
        #else
        private var fd: Int32
        init(fd: Int32) {
            self.fd = fd
        }
        #endif

        func unlock() {
            #if os(Windows)
            guard let h = handle else { return }
            handle = nil
            var overlapped = OVERLAPPED()
            _ = UnlockFileEx(h, 0, 1, 0, &overlapped)
            _ = CloseHandle(h)
            #elseif canImport(Darwin) || canImport(Glibc)
            guard fd >= 0 else { return }
            let current = fd
            fd = -1
            _ = flock(current, LOCK_UN)
            _ = close(current)
            #endif
        }

        deinit {
            unlock()
        }
    }

    private static let asyncGate = InProcessGate()
    private static let syncGates = SyncKeyTable()

    static func sanitizeKey(_ raw: String) -> String {
        var result = ""
        result.reserveCapacity(raw.count)
        for ch in raw {
            if ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_" || ch == ".") {
                result.append(ch)
            } else {
                result.append("_")
            }
        }
        while result.hasPrefix(".") {
            result.removeFirst()
        }
        if result.isEmpty {
            return "default"
        }
        if result.count > 120 {
            return String(result.prefix(120))
        }
        return result
    }

    static func lockFilePath(for sanitizedKey: String, cacheRoot: String = CacheLocation.root) -> String {
        let locksDir = (cacheRoot as NSString).appendingPathComponent(".locks")
        try? FileManager.default.createDirectory(atPath: locksDir, withIntermediateDirectories: true)
        return (locksDir as NSString).appendingPathComponent("\(sanitizedKey).lock")
    }

    /// Acquires both the in-process async gate and the OS advisory file lock for `key`
    /// while executing `body`.
    static func withLock<T>(key: String, _ body: () async throws -> T) async rethrows -> T {
        let sanitized = sanitizeKey(key)
        await asyncGate.acquire(sanitized)
        let fileLock = await acquireFileLockAsync(sanitizedKey: sanitized)
        do {
            let value = try await body()
            fileLock?.unlock()
            await asyncGate.release(sanitized)
            return value
        } catch {
            fileLock?.unlock()
            await asyncGate.release(sanitized)
            throw error
        }
    }

    /// Synchronously acquires both an in-process per-key lock and the OS advisory file lock for `key`
    /// while executing `body`.
    static func withSyncLock<T>(key: String, _ body: () throws -> T) rethrows -> T {
        let sanitized = sanitizeKey(key)
        let mutex = syncGates.lock(for: sanitized)
        mutex.lock()
        let fileLock = acquireFileLockBlocking(sanitizedKey: sanitized)
        defer {
            fileLock?.unlock()
            mutex.unlock()
        }
        return try body()
    }

    private static func acquireFileLockAsync(sanitizedKey: String) async -> HeldFileLock? {
        let path = lockFilePath(for: sanitizedKey)
        #if os(Windows)
        guard let handle = openWindowsHandle(atPath: path) else { return nil }
        while true {
            var overlapped = OVERLAPPED()
            let flags = DWORD(LOCKFILE_EXCLUSIVE_LOCK) | DWORD(LOCKFILE_FAIL_IMMEDIATELY)
            if LockFileEx(handle, flags, 0, 1, 0, &overlapped) {
                return HeldFileLock(handle: handle)
            }
            if Task.isCancelled {
                var blockOverlapped = OVERLAPPED()
                if LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK), 0, 1, 0, &blockOverlapped) {
                    return HeldFileLock(handle: handle)
                }
                _ = CloseHandle(handle)
                return nil
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #elseif canImport(Darwin) || canImport(Glibc)
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return HeldFileLock(fd: fd)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                _ = close(fd)
                return nil
            }
            if Task.isCancelled {
                while flock(fd, LOCK_EX) != 0 {
                    if errno != EINTR {
                        _ = close(fd)
                        return nil
                    }
                }
                return HeldFileLock(fd: fd)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        #else
        return nil
        #endif
    }

    private static func acquireFileLockBlocking(sanitizedKey: String) -> HeldFileLock? {
        let path = lockFilePath(for: sanitizedKey)
        #if os(Windows)
        guard let handle = openWindowsHandle(atPath: path) else { return nil }
        var overlapped = OVERLAPPED()
        if LockFileEx(handle, DWORD(LOCKFILE_EXCLUSIVE_LOCK), 0, 1, 0, &overlapped) {
            return HeldFileLock(handle: handle)
        }
        _ = CloseHandle(handle)
        return nil
        #elseif canImport(Darwin) || canImport(Glibc)
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR {
                _ = close(fd)
                return nil
            }
        }
        return HeldFileLock(fd: fd)
        #else
        return nil
        #endif
    }

    #if os(Windows)
    private static func openWindowsHandle(atPath path: String) -> HANDLE? {
        let handle: HANDLE? = path.withCString(encodedAs: UTF16.self) { widePath in
            CreateFileW(
                widePath,
                DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ) | DWORD(FILE_SHARE_WRITE) | DWORD(FILE_SHARE_DELETE),
                nil,
                DWORD(OPEN_ALWAYS),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else { return nil }
        return handle
    }
    #endif
}
