import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Deterministic one-time background weight warmer, memory-headroom warning helper,
/// and optional `--keep-warm` session toucher for `da serve`.
enum WeightWarmer {
    /// Warn at startup when a served model's weights leave less than this much raw RAM headroom
    /// for the OS, other apps, and KV cache.
    static let lowHeadroomWarningThresholdBytes: UInt64 = 10 * 1_073_741_824 // 10 GiB

    /// Reserve at least this much RAM for the OS and Metal working set during background file warm-up
    /// so sequential pre-reading never pushes a tight-RAM machine into swap.
    static let backgroundWarmReserveBytes: UInt64 = 6 * 1_073_741_824 // 6 GiB

    struct Progress: Sendable, Equatable {
        let modelID: String
        let displayName: String
        let bytesWarmed: UInt64
        let bytesTotal: UInt64
        let startedAt: Date
        let reason: String

        var percent: Int {
            guard bytesTotal > 0 else { return 100 }
            let pct = Int((Double(bytesWarmed) / Double(bytesTotal) * 100.0).rounded(.down))
            return max(0, min(100, pct))
        }
    }

    /// Computes how many bytes of a weight file are safe to sequentially pre-read in the background
    /// without pushing the host into swap. Returns the full file size when headroom is ample.
    static func safeBackgroundWarmBytes(
        fileSizeBytes: UInt64,
        physicalMemoryBytes: UInt64 = LLMMemory.physicalMemoryBytes
    ) -> UInt64 {
        guard fileSizeBytes > 0 else { return 0 }
        guard physicalMemoryBytes > 0 else { return fileSizeBytes }
        guard physicalMemoryBytes > backgroundWarmReserveBytes else {
            return min(fileSizeBytes, physicalMemoryBytes / 2)
        }
        return min(fileSizeBytes, physicalMemoryBytes - backgroundWarmReserveBytes)
    }

    /// Sequentially reads up to `maxBytes` (default full file) of the weight file into the OS page
    /// cache in 4 MiB chunks so MoE experts and layers are resident before the first prompt arrives.
    ///
    /// - Parameters:
    ///   - path: Path to the `.antk` weight file.
    ///   - maxBytes: Optional cap on bytes to read (prevents swap thrash on tight-RAM hosts).
    ///   - chunkBytes: Read buffer size (default 4 MiB).
    ///   - shouldCancel: Checked between chunks; returns immediately when true.
    ///   - shouldPause: While true (a live user generation is running), yields immediately so
    ///     background warm-up never steals SSD or memory bandwidth from an active turn.
    ///   - onProgress: Periodically reports `(bytesWarmed, bytesTotal)`.
    /// - Returns: `true` if warm-up reached its target bytes, `false` if cancelled or unreadable.
    @discardableResult
    static func warmFile(
        at path: String,
        maxBytes: UInt64? = nil,
        chunkBytes: Int = 4 * 1024 * 1024,
        shouldCancel: () -> Bool = { false },
        shouldPause: () -> Bool = { false },
        onProgress: ((_ bytesWarmed: UInt64, _ bytesTotal: UInt64) -> Void)? = nil
    ) -> Bool {
        guard !path.isEmpty else { return false }

        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return false }
        let fileSize = UInt64(max(0, st.st_size))
        let target = maxBytes.map { min(fileSize, $0) } ?? fileSize
        guard target > 0 else {
            onProgress?(0, 0)
            return true
        }

        #if canImport(Darwin)
        _ = fcntl(fd, F_RDAHEAD, 1)
        let prevIOPolicy = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        defer {
            if prevIOPolicy >= 0 {
                _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, prevIOPolicy)
            }
        }
        #elseif canImport(Glibc)
        _ = posix_fadvise(fd, 0, off_t(clamping: target), POSIX_FADV_SEQUENTIAL)
        #endif

        let bufSize = max(64 * 1024, chunkBytes)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buf.deallocate() }

        var warmed: UInt64 = 0
        var lastReported: UInt64 = 0
        let reportStride: UInt64 = 64 * 1024 * 1024 // report every 64 MiB
        onProgress?(0, target)

        while warmed < target {
            if shouldCancel() { return false }
            while shouldPause() {
                if shouldCancel() { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let remaining = Int(min(UInt64(bufSize), target - warmed))
            let n = read(fd, buf, remaining)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { break }
            warmed += UInt64(n)
            if warmed - lastReported >= reportStride || warmed >= target {
                lastReported = warmed
                onProgress?(min(warmed, target), target)
            }
        }
        return !shouldCancel()
        #else
        let resolvedURL = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let fh = try? FileHandle(forReadingFrom: resolvedURL) else { return false }
        defer { try? fh.close() }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: resolvedURL.path)) ?? [:]
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let target = maxBytes.map { min(fileSize, $0) } ?? fileSize
        guard target > 0 else {
            onProgress?(0, 0)
            return true
        }
        var warmed: UInt64 = 0
        var lastReported: UInt64 = 0
        let reportStride: UInt64 = 64 * 1024 * 1024
        onProgress?(0, target)
        while warmed < target {
            if shouldCancel() { return false }
            while shouldPause() {
                if shouldCancel() { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let toRead = Int(min(UInt64(max(64 * 1024, chunkBytes)), target - warmed))
            guard let chunk = try? fh.read(upToCount: toRead), !chunk.isEmpty else {
                break
            }
            warmed += UInt64(chunk.count)
            if warmed - lastReported >= reportStride || warmed >= target {
                lastReported = warmed
                onProgress?(min(warmed, target), target)
            }
        }
        return !shouldCancel()
        #endif
    }

    /// Returns a concise startup warning when the served model's weights leave little RAM headroom
    /// for the OS, other apps, and KV cache (making idle page eviction likely).
    static func memoryHeadroomWarning(
        fileSizeBytes: UInt64,
        physicalMemoryBytes: UInt64 = LLMMemory.physicalMemoryBytes,
        keepWarm: Bool
    ) -> String? {
        guard fileSizeBytes > 0, physicalMemoryBytes > 0 else { return nil }
        let headroom = physicalMemoryBytes > fileSizeBytes ? (physicalMemoryBytes - fileSizeBytes) : 0
        guard headroom < lowHeadroomWarningThresholdBytes else { return nil }

        let weightStr = LLMMemory.formatBytes(fileSizeBytes)
        let ramStr = LLMMemory.formatBytes(physicalMemoryBytes)
        let freeStr = LLMMemory.formatBytes(headroom)
        #if os(macOS)
        let osName = "macOS"
        #else
        let osName = "the OS"
        #endif

        if keepWarm {
            return "\(weightStr) weights on \(ramStr) RAM (~\(freeStr) left); --keep-warm touches the model after idle or wake."
        }
        return "\(weightStr) weights on \(ramStr) RAM (~\(freeStr) left for OS and context); \(osName) may drop pages while idle. Pass --keep-warm to keep it warm."
    }

    /// True when the system currently has less than `minReclaimableBytes` of free + inactive/available
    /// memory, so `--keep-warm` avoids fighting an active build or heavy app into swap thrash.
    static func isMemoryPressureHigh(minReclaimableBytes: UInt64 = 1_073_741_824) -> Bool {
        #if canImport(Darwin)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        var pageSize: vm_size_t = 0
        guard host_page_size(host, &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return false
        }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return false }
        let reclaimablePages = UInt64(stats.free_count) + UInt64(stats.inactive_count) + UInt64(stats.speculative_count)
        let reclaimableBytes = reclaimablePages * UInt64(pageSize)
        return reclaimableBytes < minReclaimableBytes
        #elseif os(Linux)
        guard let meminfo = try? String(contentsOfFile: "/proc/meminfo", encoding: .utf8) else {
            return false
        }
        for line in meminfo.split(separator: "\n") where line.hasPrefix("MemAvailable:") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if fields.count >= 2, let kib = UInt64(fields[1]) {
                return (kib * 1024) < minReclaimableBytes
            }
        }
        return false
        #else
        return false
        #endif
    }
}

/// Optional background keep-warm monitor (`da serve --keep-warm`) that runs a lightweight
/// 1-token forward touch after system wake or 30 minutes idle when memory pressure allows,
/// keeping active Metal/GPU buffers warm without re-reading tens of gigabytes of file cache.
final class KeepWarmMonitor: @unchecked Sendable {
    private let engine: ServeEngine
    private let checkIntervalSeconds: TimeInterval
    private let idleTouchIntervalSeconds: TimeInterval
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var lastTickAt = Date()
    private var lastTouchAt = Date()

    init(
        engine: ServeEngine,
        checkIntervalSeconds: TimeInterval = 60.0,
        idleTouchIntervalSeconds: TimeInterval = 1800.0
    ) {
        self.engine = engine
        self.checkIntervalSeconds = max(10.0, checkIntervalSeconds)
        self.idleTouchIntervalSeconds = max(60.0, idleTouchIntervalSeconds)
    }

    func start() {
        let created: DispatchSourceTimer? = lock.withLock {
            guard !stopped, timer == nil else { return nil }
            let q = DispatchQueue(label: "com.desertant.serve.keepwarm", qos: .utility)
            let t = DispatchSource.makeTimerSource(queue: q)
            let interval = checkIntervalSeconds
            t.schedule(deadline: .now() + interval, repeating: interval)
            t.setEventHandler { [weak self] in
                self?.tick()
            }
            let now = Date()
            lastTickAt = now
            lastTouchAt = now
            timer = t
            return t
        }
        created?.resume()
    }

    func stop() {
        let t: DispatchSourceTimer? = lock.withLock {
            stopped = true
            let cur = timer
            timer = nil
            return cur
        }
        t?.cancel()
    }

    private func tick() {
        let now = Date()
        let (isStopped, wokeFromSleep, idleElapsed): (Bool, Bool, Bool) = lock.withLock {
            if stopped { return (true, false, false) }
            let delta = now.timeIntervalSince(lastTickAt)
            lastTickAt = now
            let woke = delta > (checkIntervalSeconds * 2.0)
            let idle = now.timeIntervalSince(lastTouchAt) >= idleTouchIntervalSeconds
            return (false, woke, idle)
        }
        guard !isStopped, !engine.isBusy else { return }
        guard wokeFromSleep || idleElapsed else { return }
        guard !WeightWarmer.isMemoryPressureHigh() else { return }

        if engine.keepWarmTouch(minIdleSeconds: wokeFromSleep ? 0 : idleTouchIntervalSeconds) {
            lock.withLock { lastTouchAt = Date() }
        }
    }
}
