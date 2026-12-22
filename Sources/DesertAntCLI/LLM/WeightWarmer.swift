import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Full-file weight warmer and zero-I/O RAM residency checker for memory-mapped `.antk` models.
///
/// Why this exists:
/// 1. A single-token warm-up only faults in a small fraction of a Mixture-of-Experts model.
///    Sequential chunked reading (`warmFile`) populates the OS page cache at full NVMe speed
///    in the background right after `da serve` starts listening.
/// 2. After hours idle on a tight-RAM machine (e.g. 24 GB weights on 32 GB unified memory),
///    the OS drops clean mapped file pages first. `measureResidency` uses POSIX `mincore(2)`
///    to inspect RAM residency in < 1 ms without faulting a single page from disk, so `/health`
///    and `da chat` immediately know when weights need to be paged back in.
enum WeightWarmer {
    /// Minimum fraction of sampled weight pages that must be resident in RAM to consider
    /// a loaded model "warm" (below this, incoming requests will pay disk page-in latency).
    static let warmResidencyThreshold: Double = 0.75

    /// Below this residency fraction, `--keep-warm` re-warms evicted pages while idle/after wake.
    static let keepWarmRewarmThreshold: Double = 0.85

    /// Warn at startup when a served model's weights leave less than this much raw RAM headroom
    /// for the OS, other apps, and KV cache.
    static let lowHeadroomWarningThresholdBytes: UInt64 = 10 * 1_073_741_824 // 10 GiB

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

    /// Samples up to `sampleWindows` evenly spaced page-aligned slices of `path` using `mincore(2)`
    /// to measure what fraction (`0.0 ... 1.0`) of the weight file is currently resident in RAM.
    /// Never faults pages from disk; completes in under 1 ms even for 30+ GB files.
    /// Returns `nil` on platforms without `mincore` (Windows) or if the file cannot be inspected.
    static func measureResidency(
        path: String,
        sampleWindows: Int = 64,
        windowBytes: Int = 256 * 1024
    ) -> Double? {
        #if canImport(Darwin) || canImport(Glibc)
        guard !path.isEmpty else { return nil }
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { _ = close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        let fileSize = Int64(st.st_size)
        guard fileSize > 0 else { return 1.0 }

        let pageSize = Int(sysconf(Int32(_SC_PAGESIZE)))
        guard pageSize > 0 else { return nil }

        let alignedWindow = max(pageSize, (windowBytes / pageSize) * pageSize)
        let totalPagesApprox = Int((fileSize + Int64(pageSize) - 1) / Int64(pageSize))
        guard totalPagesApprox > 0 else { return 1.0 }

        // Small files: inspect the entire file in one mapping.
        let offsets: [(offset: off_t, length: Int)]
        if fileSize <= Int64(alignedWindow * max(1, sampleWindows)) {
            let chunkLen = Int(min(fileSize, Int64(alignedWindow * max(1, sampleWindows))))
            offsets = [(0, chunkLen)]
        } else {
            let count = max(1, sampleWindows)
            let maxStart = fileSize - Int64(alignedWindow)
            var list: [(off_t, Int)] = []
            list.reserveCapacity(count)
            for i in 0..<count {
                let rawStart = count == 1 ? 0 : (maxStart * Int64(i)) / Int64(count - 1)
                let aligned = (rawStart / Int64(pageSize)) * Int64(pageSize)
                let len = Int(min(Int64(alignedWindow), fileSize - aligned))
                if len > 0 {
                    list.append((off_t(aligned), len))
                }
            }
            offsets = list
        }

        var totalSampled = 0
        var residentSampled = 0

        for (offset, length) in offsets {
            let ptr = mmap(nil, length, PROT_READ, MAP_SHARED, fd, offset)
            guard ptr != MAP_FAILED, let base = ptr else { continue }
            defer { _ = munmap(base, length) }

            let pageCount = (length + pageSize - 1) / pageSize
            guard pageCount > 0 else { continue }

            #if canImport(Darwin)
            var vec = [CChar](repeating: 0, count: pageCount)
            let rc = mincore(base, length, &vec)
            #else
            var vec = [UInt8](repeating: 0, count: pageCount)
            let rc = mincore(base, length, &vec)
            #endif
            guard rc == 0 else { continue }

            totalSampled += pageCount
            for entry in vec {
                if (entry & 1) != 0 {
                    residentSampled += 1
                }
            }
        }

        guard totalSampled > 0 else { return nil }
        return Double(residentSampled) / Double(totalSampled)
        #else
        return nil
        #endif
    }

    /// Sequentially reads the weight file into the OS page cache in 4 MiB chunks so every MoE
    /// expert and layer is resident in RAM before the first real prompt arrives.
    ///
    /// - Parameters:
    ///   - path: Path to the `.antk` weight file.
    ///   - chunkBytes: Read buffer size (default 4 MiB).
    ///   - shouldCancel: Checked between chunks; returns immediately when true.
    ///   - shouldPause: While true (e.g. a live user generation is running), sleeps briefly so
    ///     background warm-up never steals SSD or memory bandwidth from an active turn.
    ///   - onProgress: Periodically reports `(bytesWarmed, bytesTotal)`.
    /// - Returns: `true` if the full file finished warming, `false` if cancelled or unreadable.
    @discardableResult
    static func warmFile(
        at path: String,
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
        let total = UInt64(max(0, st.st_size))
        guard total > 0 else {
            onProgress?(0, 0)
            return true
        }

        #if canImport(Darwin)
        _ = fcntl(fd, F_RDAHEAD, 1)
        #elseif canImport(Glibc)
        _ = posix_fadvise(fd, 0, 0, POSIX_FADV_SEQUENTIAL)
        _ = posix_fadvise(fd, 0, 0, POSIX_FADV_WILLNEED)
        #endif

        let bufSize = max(64 * 1024, chunkBytes)
        let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 4096)
        defer { buf.deallocate() }

        var warmed: UInt64 = 0
        var lastReported: UInt64 = 0
        let reportStride: UInt64 = 64 * 1024 * 1024 // report every 64 MiB
        onProgress?(0, total)

        while warmed < total {
            if shouldCancel() { return false }
            while shouldPause() {
                if shouldCancel() { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let remaining = Int(min(UInt64(bufSize), total - warmed))
            let n = read(fd, buf, remaining)
            if n < 0 {
                if errno == EINTR { continue }
                return false
            }
            if n == 0 { break }
            warmed += UInt64(n)
            if warmed - lastReported >= reportStride || warmed >= total {
                lastReported = warmed
                onProgress?(min(warmed, total), total)
            }
        }
        return !shouldCancel()
        #else
        guard let fh = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else { return false }
        defer { try? fh.close() }
        let attrs = (try? FileManager.default.attributesOfItem(atPath: path)) ?? [:]
        let total = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        guard total > 0 else {
            onProgress?(0, 0)
            return true
        }
        var warmed: UInt64 = 0
        var lastReported: UInt64 = 0
        let reportStride: UInt64 = 64 * 1024 * 1024
        onProgress?(0, total)
        while warmed < total {
            if shouldCancel() { return false }
            while shouldPause() {
                if shouldCancel() { return false }
                Thread.sleep(forTimeInterval: 0.05)
            }
            guard let chunk = try? fh.read(upToCount: max(64 * 1024, chunkBytes)), !chunk.isEmpty else {
                break
            }
            warmed += UInt64(chunk.count)
            if warmed - lastReported >= reportStride || warmed >= total {
                lastReported = warmed
                onProgress?(min(warmed, total), total)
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
            return "\(weightStr) weights on \(ramStr) RAM (~\(freeStr) left); --keep-warm will re-warm evicted pages after idle or wake."
        }
        return "\(weightStr) weights on \(ramStr) RAM (~\(freeStr) left for OS and context); \(osName) may drop pages while idle. Pass --keep-warm to re-warm."
    }

    /// True when the system currently has less than `minReclaimableBytes` of free + inactive/available
    /// memory, so `--keep-warm` avoids fighting an active compiler build or heavy app into swap thrash.
    static func isMemoryPressureHigh(minReclaimableBytes: UInt64 = 1_073_741_824) -> Bool {
        #if canImport(Darwin)
        var pageSize: vm_size_t = 0
        guard host_page_size(mach_host_self(), &pageSize) == KERN_SUCCESS, pageSize > 0 else {
            return false
        }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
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

/// Optional background keep-warm monitor (`da serve --keep-warm`) that detects idle OS page
/// eviction and system wake events, gently re-warming mapped model weights when memory pressure
/// allows and no live inference turn is running.
final class KeepWarmMonitor: @unchecked Sendable {
    private let engine: ServeEngine
    private let checkIntervalSeconds: TimeInterval
    private let minRewarmIntervalSeconds: TimeInterval
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var lastTickAt = Date()
    private var lastRewarmAt = Date.distantPast

    init(
        engine: ServeEngine,
        checkIntervalSeconds: TimeInterval = 60.0,
        minRewarmIntervalSeconds: TimeInterval = 300.0
    ) {
        self.engine = engine
        self.checkIntervalSeconds = max(10.0, checkIntervalSeconds)
        self.minRewarmIntervalSeconds = max(30.0, minRewarmIntervalSeconds)
    }

    func start() {
        let q = DispatchQueue(label: "com.desertant.serve.keepwarm", qos: .utility)
        let t = DispatchSource.makeTimerSource(queue: q)
        let interval = checkIntervalSeconds
        t.schedule(deadline: .now() + interval, repeating: interval)
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        lock.withLock {
            lastTickAt = Date()
            timer = t
        }
        t.resume()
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
        let (isStopped, wokeFromSleep, cooldownElapsed): (Bool, Bool, Bool) = lock.withLock {
            if stopped { return (true, false, false) }
            let delta = now.timeIntervalSince(lastTickAt)
            lastTickAt = now
            let woke = delta > (checkIntervalSeconds * 2.0)
            let cooled = now.timeIntervalSince(lastRewarmAt) >= minRewarmIntervalSeconds
            return (false, woke, cooled)
        }
        guard !isStopped, !engine.isBusy else { return }
        guard wokeFromSleep || cooldownElapsed else { return }
        guard !WeightWarmer.isMemoryPressureHigh() else { return }

        if let ratio = engine.currentResidentRatio(forceRefresh: true),
           ratio < WeightWarmer.keepWarmRewarmThreshold {
            lock.withLock { lastRewarmAt = now }
            engine.startBackgroundWarmUp(reason: wokeFromSleep ? "wake" : "keep-warm")
        }
    }
}
