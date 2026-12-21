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
        private var nextWaiterID: UInt64 = 0
        private var waiters: [String: [(id: UInt64, cont: CheckedContinuation<Void, Error>)]] = [:]

        func acquire(_ key: String) async throws -> Bool {
            try Task.checkCancellation()
            if !held.contains(key) {
                held.insert(key)
                return false
            }
            nextWaiterID += 1
            let waiterID = nextWaiterID
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    waiters[key, default: []].append((id: waiterID, cont: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(key: key, id: waiterID) }
            }
            return true
        }

        private func cancelWaiter(key: String, id: UInt64) {
            guard var queue = waiters[key],
                  let idx = queue.firstIndex(where: { $0.id == id }) else {
                return
            }
            let entry = queue.remove(at: idx)
            if queue.isEmpty {
                waiters.removeValue(forKey: key)
            } else {
                waiters[key] = queue
            }
            entry.cont.resume(throwing: CancellationError())
        }

        func release(_ key: String) {
            if var queue = waiters[key], !queue.isEmpty {
                let next = queue.removeFirst()
                if queue.isEmpty {
                    waiters.removeValue(forKey: key)
                } else {
                    waiters[key] = queue
                }
                next.cont.resume(returning: ())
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

    static func withLock<T>(
        key: String,
        cacheRoot: String = CacheLocation.root,
        _ body: () async throws -> T
    ) async throws -> T {
        try await withLockStatus(key: key, cacheRoot: cacheRoot, onWaiting: nil) { _ in
            try await body()
        }
    }

    /// Acquires both the in-process and cross-process download lock for `key`, passing
    /// `didWait = true` to `body` if another task or process held the lock before us.
    /// While waiting on a cross-process lock, `onWaiting` is called periodically (~250ms)
    /// so callers can surface progress from the active downloader's state file.
    static func withLockStatus<T>(
        key: String,
        cacheRoot: String = CacheLocation.root,
        onWaiting: (@Sendable () -> Void)? = nil,
        _ body: (_ didWait: Bool) async throws -> T
    ) async throws -> T {
        let sanitized = sanitizeKey(key)
        let waitedInProcess = try await asyncGate.acquire(sanitized)
        let fileLock: HeldFileLock?
        let waitedOnFile: Bool
        do {
            (fileLock, waitedOnFile) = try await acquireFileLockAsync(
                sanitizedKey: sanitized,
                cacheRoot: cacheRoot,
                onWaiting: onWaiting
            )
        } catch {
            await asyncGate.release(sanitized)
            throw error
        }
        do {
            let value = try await body(waitedInProcess || waitedOnFile)
            fileLock?.unlock()
            await asyncGate.release(sanitized)
            return value
        } catch {
            fileLock?.unlock()
            await asyncGate.release(sanitized)
            throw error
        }
    }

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

    private static func acquireFileLockAsync(
        sanitizedKey: String,
        cacheRoot: String = CacheLocation.root,
        onWaiting: (@Sendable () -> Void)? = nil
    ) async throws -> (HeldFileLock?, Bool) {
        let path = lockFilePath(for: sanitizedKey, cacheRoot: cacheRoot)
        var didWait = false
        var waitTicks = 0
        #if os(Windows)
        guard let handle = openWindowsHandle(atPath: path) else { return (nil, false) }
        while true {
            var overlapped = OVERLAPPED()
            let flags = DWORD(LOCKFILE_EXCLUSIVE_LOCK) | DWORD(LOCKFILE_FAIL_IMMEDIATELY)
            if LockFileEx(handle, flags, 0, 1, 0, &overlapped) {
                return (HeldFileLock(handle: handle), didWait)
            }
            didWait = true
            if waitTicks % 5 == 0 { onWaiting?() }
            waitTicks += 1
            if Task.isCancelled {
                _ = CloseHandle(handle)
                throw CancellationError()
            }
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                _ = CloseHandle(handle)
                throw error
            }
        }
        #elseif canImport(Darwin) || canImport(Glibc)
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return (nil, false) }
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                return (HeldFileLock(fd: fd), didWait)
            }
            let err = errno
            if err != EWOULDBLOCK && err != EAGAIN && err != EINTR {
                _ = close(fd)
                return (nil, didWait)
            }
            didWait = true
            if waitTicks % 5 == 0 { onWaiting?() }
            waitTicks += 1
            if Task.isCancelled {
                _ = close(fd)
                throw CancellationError()
            }
            do {
                try await Task.sleep(nanoseconds: 50_000_000)
            } catch {
                _ = close(fd)
                throw error
            }
        }
        #else
        return (nil, false)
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
