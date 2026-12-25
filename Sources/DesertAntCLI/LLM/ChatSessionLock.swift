import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif

/// Single-writer ownership lock and live-holder lookup for saved chat transcripts.
///
/// Prevents two CLI processes from appending interleaved records to the same `.jsonl`
/// session file. Uses a non-blocking OS file lock on `<transcript>.session.lock` combined
/// with live `status/<pid>.json` inspection so processes with or without a lock file are
/// both detected cleanly across macOS, Linux, and Windows.
enum ChatSessionLock {
    enum AcquireResult {
        case acquired(Handle)
        case alreadyOpen(pid: Int32)
    }

    private struct LockMetadata: Codable {
        let pid: Int32
        let sessionId: String
    }

    final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        let lockPath: String
        let sessionId: String
        #if canImport(WinSDK)
        private var fileHandle: HANDLE?
        #else
        private var fd: Int32
        #endif

        #if canImport(WinSDK)
        init(fileHandle: HANDLE, lockPath: String, sessionId: String) {
            self.fileHandle = fileHandle
            self.lockPath = lockPath
            self.sessionId = sessionId
        }
        #else
        init(fd: Int32, lockPath: String, sessionId: String) {
            self.fd = fd
            self.lockPath = lockPath
            self.sessionId = sessionId
        }
        #endif

        func release() {
            lock.lock()
            defer { lock.unlock() }
            #if canImport(WinSDK)
            if let h = fileHandle, h != INVALID_HANDLE_VALUE {
                var overlapped = ChatSessionLock.lockRegion()
                _ = UnlockFileEx(h, 0, 1, 0, &overlapped)
                CloseHandle(h)
                fileHandle = nil
            }
            #else
            if fd >= 0 {
                _ = flock(fd, LOCK_UN)
                _ = close(fd)
                fd = -1
            }
            #endif
        }

        deinit {
            release()
        }
    }

    static func lockFilePath(forTranscriptPath filePath: String) -> String {
        filePath + ".session.lock"
    }

    /// Reaps stale status files and builds lookup maps of active sessions to live PIDs.
    static func activeStatusHolders(
        statusDirectory: String = ChatStatusFile.defaultDirectory()
    ) -> (bySessionId: [String: Int32], byTranscriptPath: [String: Int32]) {
        ChatStatusFile.reapStaleFiles(in: statusDirectory)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: statusDirectory) else {
            return ([:], [:])
        }
        let decoder = JSONDecoder()
        var byId: [String: Int32] = [:]
        var byPath: [String: Int32] = [:]
        for name in entries where name.hasSuffix(".json") {
            let full = (statusDirectory as NSString).appendingPathComponent(name)
            guard let data = fm.contents(atPath: full),
                  let snap = try? decoder.decode(ChatStatusFile.Snapshot.self, from: data),
                  snap.pid > 0,
                  DownloadState.isProcessAlive(Int(snap.pid)) else {
                continue
            }
            if let sid = snap.sessionId, !sid.isEmpty {
                byId[sid] = snap.pid
            }
            if let t = snap.transcript, !t.isEmpty {
                byPath[canonicalPath(t)] = snap.pid
            }
        }
        return (byId, byPath)
    }

    /// Returns the live PID currently holding a session open (via status file or `.session.lock`),
    /// or `nil` when no other live process owns the session.
    static func holderPID(
        forSessionId sessionId: String,
        filePath: String?,
        statusDirectory: String = ChatStatusFile.defaultDirectory(),
        excludingPID: Int32? = nil
    ) -> Int32? {
        let holders = activeStatusHolders(statusDirectory: statusDirectory)
        if let pid = holders.bySessionId[sessionId], pid != excludingPID {
            return pid
        }
        if let path = filePath,
           let pid = holders.byTranscriptPath[canonicalPath(path)],
           pid != excludingPID {
            return pid
        }
        if let path = filePath,
           let lockPid = probeLockHolder(forTranscriptPath: path),
           lockPid != excludingPID {
            return lockPid
        }
        return nil
    }

    /// Attempts to acquire the exclusive single-writer lock for `filePath` without blocking.
    /// Checks live status files first (to catch older CLI processes without `.session.lock`)
    /// and then acquires the OS-level lock on `<filePath>.session.lock`.
    static func acquire(
        sessionId: String,
        filePath: String,
        statusDirectory: String = ChatStatusFile.defaultDirectory(),
        currentPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> AcquireResult {
        let holders = activeStatusHolders(statusDirectory: statusDirectory)
        if let pid = holders.bySessionId[sessionId], pid != currentPID {
            return .alreadyOpen(pid: pid)
        }
        if let pid = holders.byTranscriptPath[canonicalPath(filePath)], pid != currentPID {
            return .alreadyOpen(pid: pid)
        }

        let lockPath = lockFilePath(forTranscriptPath: filePath)
        let parentDir = (lockPath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        #if canImport(WinSDK)
        let wide = lockPath.widePath
        let handle = wide.withUnsafeBufferPointer { ptr in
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
            return .alreadyOpen(pid: readLockPID(at: lockPath) ?? -1)
        }
        var overlapped = lockRegion()
        let locked = LockFileEx(
            handle,
            DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY),
            0,
            1,
            0,
            &overlapped
        )
        guard locked else {
            CloseHandle(handle)
            return .alreadyOpen(pid: readLockPID(at: lockPath) ?? -1)
        }
        writeLockMetadataWindows(handle: handle, pid: currentPID, sessionId: sessionId)
        return .acquired(Handle(fileHandle: handle, lockPath: lockPath, sessionId: sessionId))
        #else
        let fd = open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, mode_t(0o600))
        guard fd >= 0 else {
            return .alreadyOpen(pid: readLockPID(at: lockPath) ?? -1)
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            _ = close(fd)
            if err == EWOULDBLOCK || err == EAGAIN {
                return .alreadyOpen(pid: readLockPID(at: lockPath) ?? -1)
            }
            return .alreadyOpen(pid: readLockPID(at: lockPath) ?? -1)
        }
        writeLockMetadataPOSIX(fd: fd, pid: currentPID, sessionId: sessionId)
        return .acquired(Handle(fd: fd, lockPath: lockPath, sessionId: sessionId))
        #endif
    }

    #if canImport(WinSDK)
    /// A byte past the end of the file. Windows doesn't let others read a locked byte, and they have to read the PID.
    fileprivate static func lockRegion() -> OVERLAPPED {
        var region = OVERLAPPED()
        region.OffsetHigh = 1
        return region
    }
    #endif

    /// Non-blocking probe to check whether another process currently holds `<filePath>.session.lock`.
    static func probeLockHolder(forTranscriptPath filePath: String) -> Int32? {
        let lockPath = lockFilePath(forTranscriptPath: filePath)
        guard FileManager.default.fileExists(atPath: lockPath) else { return nil }
        #if canImport(WinSDK)
        let wide = lockPath.widePath
        let handle = wide.withUnsafeBufferPointer { ptr in
            CreateFileW(
                ptr.baseAddress,
                DWORD(GENERIC_READ) | DWORD(GENERIC_WRITE),
                DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE),
                nil,
                DWORD(OPEN_EXISTING),
                DWORD(FILE_ATTRIBUTE_NORMAL),
                nil
            )
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            if let pid = readLockPID(at: lockPath), pid > 0, DownloadState.isProcessAlive(Int(pid)) {
                return pid
            }
            return nil
        }
        var overlapped = lockRegion()
        let locked = LockFileEx(
            handle,
            DWORD(LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY),
            0,
            1,
            0,
            &overlapped
        )
        if locked {
            _ = UnlockFileEx(handle, 0, 1, 0, &overlapped)
            CloseHandle(handle)
            return nil
        }
        CloseHandle(handle)
        for _ in 0..<3 {
            if let pid = readLockPID(at: lockPath), pid > 0, DownloadState.isProcessAlive(Int(pid)) {
                return pid
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return -1
        #else
        let fd = open(lockPath, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            _ = close(fd)
            return nil
        }
        let err = errno
        _ = close(fd)
        guard err == EWOULDBLOCK || err == EAGAIN else { return nil }
        for _ in 0..<3 {
            if let pid = readLockPID(at: lockPath), pid > 0, DownloadState.isProcessAlive(Int(pid)) {
                return pid
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return -1
        #endif
    }

    private static func readLockPID(at lockPath: String) -> Int32? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: lockPath)),
              let meta = try? JSONDecoder().decode(LockMetadata.self, from: data),
              meta.pid > 0 else {
            return nil
        }
        return meta.pid
    }

    #if !canImport(WinSDK)
    private static func writeLockMetadataPOSIX(fd: Int32, pid: Int32, sessionId: String) {
        let meta = LockMetadata(pid: pid, sessionId: sessionId)
        guard let data = try? JSONEncoder().encode(meta) else { return }
        _ = ftruncate(fd, 0)
        _ = lseek(fd, 0, SEEK_SET)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = write(fd, base, raw.count)
        }
        var nl: UInt8 = 0x0A
        _ = write(fd, &nl, 1)
    }
    #else
    private static func writeLockMetadataWindows(handle: HANDLE, pid: Int32, sessionId: String) {
        let meta = LockMetadata(pid: pid, sessionId: sessionId)
        guard var data = try? JSONEncoder().encode(meta) else { return }
        data.append(0x0A)
        _ = SetFilePointer(handle, 0, nil, DWORD(FILE_BEGIN))
        _ = SetEndOfFile(handle)
        var written: DWORD = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = WriteFile(handle, base, DWORD(raw.count), &written, nil)
        }
    }
    #endif

    private static func canonicalPath(_ path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        #if os(macOS) || os(Windows)
        return resolved.lowercased()
        #else
        return resolved
        #endif
    }
}
