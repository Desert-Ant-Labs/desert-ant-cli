import Foundation
import ModelStore

// Must match core's cache path: `<platform cache>/desert-ant-models` (desert-ant-core, ModelStore.swift).

struct DownloadedLLMInfo: Sendable, Encodable, Equatable {
    let id: String
    let displayName: String
    let edition: String
    let sizeBytes: UInt64
    let path: String
}

enum DiskSpaceCheck {
    static let defaultHeadroomBytes: UInt64 = 512 * 1_048_576
    static let defaultSpecialistHeadroomBytes: UInt64 = 256 * 1_048_576

    static func freeBytes(atPath path: String) -> UInt64? {
        var probe = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: probe.path) && probe.path != "/" {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        #if os(macOS) || os(iOS) || os(tvOS) || os(visionOS)
        if let vals = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let cap = vals.volumeAvailableCapacityForImportantUsage, cap >= 0 {
            return UInt64(cap)
        }
        #endif
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.uint64Value
        }
        return nil
    }

    static func validate(
        requiredBytes: UInt64,
        headroomBytes: UInt64 = defaultHeadroomBytes,
        availableBytes: UInt64?,
        cachePath: String,
        modelName: String
    ) throws {
        guard requiredBytes > 0, let available = availableBytes else { return }
        let needed = requiredBytes &+ headroomBytes
        guard available >= needed else {
            throw RunError(
                "Not enough disk space in \(cachePath): need \(LLMMemory.formatBytes(needed)) free for \(modelName) " +
                "(\(LLMMemory.formatBytes(requiredBytes)) download + \(LLMMemory.formatBytes(headroomBytes)) headroom), " +
                "only \(LLMMemory.formatBytes(available)) available. Free up space or set DAL_CACHE_DIR."
            )
        }
    }

    static func validateSpecialistDownload(
        modelName: String,
        approximateBytes: UInt64?,
        availableBytes: UInt64?,
        cachePath: String
    ) throws {
        guard let available = availableBytes else { return }
        if let approx = approximateBytes, approx > 0 {
            try validate(
                requiredBytes: approx,
                headroomBytes: defaultHeadroomBytes,
                availableBytes: available,
                cachePath: cachePath,
                modelName: modelName
            )
            return
        }
        let minimum = defaultSpecialistHeadroomBytes
        guard available >= minimum else {
            throw RunError(
                "Not enough disk space in \(cachePath): need at least \(LLMMemory.formatBytes(minimum)) free to download \(modelName), " +
                "only \(LLMMemory.formatBytes(available)) available. Free up space or set DAL_CACHE_DIR."
            )
        }
    }
}

enum CacheLocation {
    static func cacheRootOverride(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let raw = env["DAL_CACHE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return NSString(string: raw).expandingTildeInPath
    }

    static var cacheRootOverride: String? {
        cacheRootOverride(env: ProcessInfo.processInfo.environment)
    }

    static var root: String {
        (FoundationFileSystem(cacheRoot: cacheRootOverride).defaultCacheRoot() as NSString)
            .appendingPathComponent("desert-ant-models")
    }

    static var freeDiskBytes: UInt64? {
        DiskSpaceCheck.freeBytes(atPath: root)
    }

    static var sizeBytes: Int64 {
        directorySizeBytes(atPath: root)
    }

    static func directorySizeBytes(atPath dir: String) -> Int64 {
        guard let e = FileManager.default.enumerator(atPath: dir) else { return 0 }
        var total: Int64 = 0
        while let name = e.nextObject() as? String {
            let full = (dir as NSString).appendingPathComponent(name)
            if let bytes = (try? FileManager.default.attributesOfItem(atPath: full))?[.size] as? Int64 {
                total += bytes
            }
        }
        return total
    }

    static var downloadedSpecialists: [String] {
        Runners.all.values.filter { $0.isDownloaded() }.map(\.id).sorted()
    }

    static var downloadedLLMs: [DownloadedLLMInfo] {
        var items: [DownloadedLLMInfo] = []
        for entry in LLMCatalog.all {
            let avail = LLMCatalog.findLocalEditions(for: entry)
            if let s = avail.silver {
                items.append(DownloadedLLMInfo(
                    id: entry.id,
                    displayName: entry.displayName,
                    edition: s.edition.rawValue,
                    sizeBytes: s.fileSizeBytes,
                    path: s.weightPath
                ))
            }
            if let std = avail.standard {
                items.append(DownloadedLLMInfo(
                    id: entry.id,
                    displayName: entry.displayName,
                    edition: std.edition.rawValue,
                    sizeBytes: std.fileSizeBytes,
                    path: std.weightPath
                ))
            }
        }
        return items
    }

    static var downloaded: [String] {
        downloadedSpecialists
    }

    static func human(_ bytes: Int64) -> String {
        if bytes >= 1_000_000_000 { return "\(bytes / 1_000_000_000)GB" }
        if bytes >= 1_000_000 { return "\(bytes / 1_000_000)MB" }
        if bytes >= 1_000 { return "\(bytes / 1_000)KB" }
        return "\(bytes)B"
    }
}
