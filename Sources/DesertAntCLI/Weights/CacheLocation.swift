import Foundation
import LLM
import ModelStore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

// Must match core's cache path: `<platform cache>/desert-ant-models` (desert-ant-core, ModelStore.swift).

struct DownloadedLLMInfo: Sendable, Encodable, Equatable {
    let id: String
    let displayName: String
    let edition: String
    let sizeBytes: UInt64
    let path: String
}

/// Persisted user preference for where downloaded model weights are stored
/// (`~/.config/desertant/cache.json`).
enum ModelCacheConfig {
    struct Saved: Codable, Sendable, Equatable {
        /// Custom cache root directory (parent of `desert-ant-models`).
        /// `nil` records that the user explicitly chose the platform default location.
        let path: String?
    }

    static var file: URL {
        APIKey.file.deletingLastPathComponent().appendingPathComponent("cache.json")
    }

    /// Normalizes a user-supplied cache directory. Expands `~` and `%USERPROFILE%`,
    /// strips trailing slashes, and strips a trailing `desert-ant-models` component so
    /// ModelStore never nests `desert-ant-models/desert-ant-models`.
    static func normalizeCacheRoot(_ rawPath: String) -> String {
        let expanded = WorkspaceConfig.expandPath(rawPath)
        guard !expanded.isEmpty else { return "" }
        var url = URL(fileURLWithPath: expanded).standardizedFileURL
        if url.lastPathComponent == "desert-ant-models" {
            url = url.deletingLastPathComponent()
        }
        var path = url.path
        while path.count > 1 && (path.hasSuffix("/") || path.hasSuffix("\\")) {
            path.removeLast()
        }
        return path
    }

    /// Validates that `rawPath` points to a mounted, writable directory and creates it
    /// (plus its `desert-ant-models` folder) if needed. Returns the normalized cache root.
    static func validateDirectoryForStorage(_ rawPath: String) throws -> String {
        let normalized = normalizeCacheRoot(rawPath)
        guard !normalized.isEmpty else {
            throw RunError("Model folder path cannot be empty.")
        }
        if let missingMount = CacheLocation.unmountedVolumePath(for: normalized) {
            throw RunError("Volume \(missingMount) is not mounted. Connect the drive or choose another location.")
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: normalized, isDirectory: &isDir) {
            guard isDir.boolValue else {
                throw RunError("\(normalized) is a file, not a folder. Choose a folder path instead.")
            }
        } else {
            do {
                try fm.createDirectory(atPath: normalized, withIntermediateDirectories: true)
            } catch {
                throw RunError("Could not create folder \(normalized): \(error.localizedDescription)")
            }
        }
        let modelsDir = CacheLocation.modelsPath(forCacheRoot: normalized)
        var modelsIsDir: ObjCBool = false
        if fm.fileExists(atPath: modelsDir, isDirectory: &modelsIsDir) {
            guard modelsIsDir.boolValue else {
                throw RunError("\(modelsDir) is a file, not a folder.")
            }
        } else {
            do {
                try fm.createDirectory(atPath: modelsDir, withIntermediateDirectories: true)
            } catch {
                throw RunError("Could not create \(modelsDir): \(error.localizedDescription)")
            }
        }
        guard fm.isWritableFile(atPath: modelsDir) else {
            throw RunError("Cannot write to \(modelsDir). Check drive permissions or pick another folder.")
        }
        return normalized
    }

    static func load(from url: URL = file) -> Saved? {
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else {
            return nil
        }
        if let path = saved.path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            return Saved(path: normalizeCacheRoot(path))
        }
        return Saved(path: nil)
    }

    @discardableResult
    static func save(cacheRoot rawPath: String, to url: URL = file) throws -> String {
        let normalized = try validateDirectoryForStorage(rawPath)
        try write(Saved(path: normalized), to: url)
        return normalized
    }

    static func saveDefault(to url: URL = file) throws {
        try write(Saved(path: nil), to: url)
    }

    static func clear(at url: URL = file) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func write(_ saved: Saved, to url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(saved)
        try data.write(to: url, options: .atomic)
    }
}

struct StorageVolume: Sendable, Equatable, Encodable {
    let name: String
    let mountPath: String
    let cacheRoot: String
    let modelsPath: String
    let freeBytes: UInt64?
    let totalBytes: UInt64?
    let existingCacheBytes: Int64
}

enum DiskSpaceCheck {
    static let defaultHeadroomBytes: UInt64 = 512 * 1_048_576
    static let defaultSpecialistHeadroomBytes: UInt64 = 256 * 1_048_576

    static func freeBytes(atPath path: String) -> UInt64? {
        if CacheLocation.unmountedVolumePath(for: path) != nil {
            return nil
        }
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

    /// Non-purgeable free bytes (`systemFreeSize`), without macOS purgeable caches/snapshots.
    static func nonPurgeableFreeBytes(atPath path: String) -> UInt64? {
        if CacheLocation.unmountedVolumePath(for: path) != nil {
            return nil
        }
        var probe = URL(fileURLWithPath: path)
        while !FileManager.default.fileExists(atPath: probe.path) && probe.path != "/" {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            return free.uint64Value
        }
        return nil
    }

    /// Returns `LLMDeviceCapabilities` whose `freeDiskBytes` matches `DiskSpaceCheck.freeBytes`
    /// so `da models`, `da info`, `da doctor`, and `da pull` always report one consistent disk figure.
    static func unifiedCapabilities(
        cacheRoot: String? = CacheLocation.cacheRootOverride,
        cachePath: String = CacheLocation.root
    ) -> LLMDeviceCapabilities {
        let base = LLMDeviceCapabilities.current(cacheRoot: cacheRoot)
        let unifiedFree = freeBytes(atPath: cachePath) ?? base.freeDiskBytes
        return LLMDeviceCapabilities(
            totalMemoryBytes: base.totalMemoryBytes,
            availableMemoryBytes: base.availableMemoryBytes,
            freeDiskBytes: unifiedFree,
            hasMetal: base.hasMetal,
            hasCUDA: base.hasCUDA,
            hasVulkan: base.hasVulkan,
            autoSkipsVulkan: base.autoSkipsVulkan,
            vulkanSharesSystemMemory: base.vulkanSharesSystemMemory,
            gpuMemoryBytes: base.gpuMemoryBytes,
            gpuDeviceName: base.gpuDeviceName,
            isConstrainedMobileOS: base.isConstrainedMobileOS
        )
    }

    /// Structured model readiness breakdown for machine clients (`da models --json`, `da info --json`).
    struct ModelReadiness: Equatable, Sendable {
        let downloadBytes: UInt64?
        let blockedBy: String?
        let neededBytes: UInt64?
        let freeBytes: UInt64?
        let runnableHere: Bool
    }

    static func evaluateReadiness(
        entry: CuratedLLM,
        descriptor: LLMDescriptor?,
        isDownloaded: Bool,
        fit: LLMFit,
        compat: LLMCompatibility?,
        capabilities: LLMDeviceCapabilities,
        freeDiskBytes: UInt64?
    ) -> ModelReadiness {
        let downloadBytes = descriptor.map(\.approximateBytes).flatMap { $0 > 0 ? $0 : nil }
        let compatSupported = compat?.isSupported ?? true
        let resolvedFreeDisk = freeDiskBytes ?? capabilities.freeDiskBytes

        // Check hardware/memory first, then disk space, then backend availability.
        if fit.label == .tooLarge {
            let needed = descriptor?.minimumMemoryBytes ?? entry.defaultEstimatedMemoryBytes
            return ModelReadiness(
                downloadBytes: downloadBytes,
                blockedBy: "memory",
                neededBytes: needed > 0 ? needed : nil,
                freeBytes: capabilities.totalMemoryBytes > 0 ? capabilities.totalMemoryBytes : nil,
                runnableHere: false
            )
        }

        if !isDownloaded, let approx = downloadBytes, let free = resolvedFreeDisk {
            let needed = approx &+ defaultHeadroomBytes
            if free < needed {
                return ModelReadiness(
                    downloadBytes: downloadBytes,
                    blockedBy: "disk",
                    neededBytes: needed,
                    freeBytes: free,
                    runnableHere: false
                )
            }
        }

        if !compatSupported {
            let reasonLower = (compat?.reason ?? "").lowercased()
            if reasonLower.contains("free disk") || reasonLower.contains("disk space") {
                let needed = downloadBytes.map { $0 &+ defaultHeadroomBytes }
                return ModelReadiness(
                    downloadBytes: downloadBytes,
                    blockedBy: "disk",
                    neededBytes: needed,
                    freeBytes: resolvedFreeDisk,
                    runnableHere: false
                )
            }
            if reasonLower.contains("memory") || reasonLower.contains("working set") || reasonLower.contains("vram") {
                let needed = descriptor?.minimumMemoryBytes ?? entry.defaultEstimatedMemoryBytes
                let avail = reasonLower.contains("working set") || reasonLower.contains("gpu")
                    ? (capabilities.gpuMemoryBytes ?? capabilities.totalMemoryBytes)
                    : capabilities.totalMemoryBytes
                return ModelReadiness(
                    downloadBytes: downloadBytes,
                    blockedBy: "memory",
                    neededBytes: needed > 0 ? needed : nil,
                    freeBytes: avail > 0 ? avail : nil,
                    runnableHere: false
                )
            }
            return ModelReadiness(
                downloadBytes: downloadBytes,
                blockedBy: "backend",
                neededBytes: nil,
                freeBytes: nil,
                runnableHere: false
            )
        }

        if !isDownloaded && !entry.canDownload {
            return ModelReadiness(
                downloadBytes: downloadBytes,
                blockedBy: "backend",
                neededBytes: nil,
                freeBytes: nil,
                runnableHere: false
            )
        }

        return ModelReadiness(
            downloadBytes: downloadBytes,
            blockedBy: nil,
            neededBytes: nil,
            freeBytes: nil,
            runnableHere: true
        )
    }

    static func validate(
        requiredBytes: UInt64,
        headroomBytes: UInt64 = defaultHeadroomBytes,
        availableBytes: UInt64?,
        cachePath: String,
        modelName: String
    ) throws {
        if let missingMount = CacheLocation.unmountedVolumePath(for: cachePath) {
            throw RunError(
                "Configured model volume \(missingMount) is not mounted (\(cachePath)). " +
                "Connect the drive or run `\(Invocation.name) cache location` to choose another drive."
            )
        }
        guard requiredBytes > 0, let available = availableBytes else { return }
        let needed = requiredBytes &+ headroomBytes
        guard available >= needed else {
            throw RunError(
                "Not enough disk space in \(cachePath): need \(LLMMemory.formatBytes(needed)) free for \(modelName) " +
                "(\(LLMMemory.formatBytes(requiredBytes)) download + \(LLMMemory.formatBytes(headroomBytes)) headroom), " +
                "only \(LLMMemory.formatBytes(available)) available. Free up space, run `\(Invocation.name) cache location`, or set DAL_CACHE_DIR."
            )
        }
    }

    static func validateSpecialistDownload(
        modelName: String,
        approximateBytes: UInt64?,
        availableBytes: UInt64?,
        cachePath: String
    ) throws {
        if let missingMount = CacheLocation.unmountedVolumePath(for: cachePath) {
            throw RunError(
                "Configured model volume \(missingMount) is not mounted (\(cachePath)). " +
                "Connect the drive or run `\(Invocation.name) cache location` to choose another drive."
            )
        }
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
                "only \(LLMMemory.formatBytes(available)) available. Free up space, run `\(Invocation.name) cache location`, or set DAL_CACHE_DIR."
            )
        }
    }
}

enum CacheLocation {
    enum Source: String, Encodable, Equatable {
        case environment
        case saved
        case `default`
    }

    static func envOverride(env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let raw = env["DAL_CACHE_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let normalized = ModelCacheConfig.normalizeCacheRoot(raw)
        return normalized.isEmpty ? nil : normalized
    }

    static func cacheRootOverride(
        env: [String: String] = ProcessInfo.processInfo.environment,
        configURL: URL = ModelCacheConfig.file
    ) -> String? {
        if let fromEnv = envOverride(env: env) {
            return fromEnv
        }
        if let savedPath = ModelCacheConfig.load(from: configURL)?.path, !savedPath.isEmpty {
            return savedPath
        }
        return nil
    }

    static var cacheRootOverride: String? {
        cacheRootOverride(env: ProcessInfo.processInfo.environment, configURL: ModelCacheConfig.file)
    }

    static func source(
        env: [String: String] = ProcessInfo.processInfo.environment,
        configURL: URL = ModelCacheConfig.file
    ) -> Source {
        if envOverride(env: env) != nil {
            return .environment
        }
        if let savedPath = ModelCacheConfig.load(from: configURL)?.path, !savedPath.isEmpty {
            return .saved
        }
        return .default
    }

    static var source: Source {
        source(env: ProcessInfo.processInfo.environment, configURL: ModelCacheConfig.file)
    }

    static var defaultRoot: String {
        modelsPath(forCacheRoot: nil)
    }

    static func modelsPath(forCacheRoot cacheRoot: String?) -> String {
        (FoundationFileSystem(cacheRoot: cacheRoot).defaultCacheRoot() as NSString)
            .appendingPathComponent("desert-ant-models")
    }

    static var root: String {
        modelsPath(forCacheRoot: cacheRootOverride)
    }

    static func displayPath(_ path: String) -> String {
        let home = userHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + String(path.dropFirst(home.count))
        }
        #if os(Windows)
        if path.hasPrefix(home + "\\") {
            return "~" + String(path.dropFirst(home.count))
        }
        #endif
        return path
    }

    /// Returns the unmounted external volume root when `path` points inside a removable/external
    /// mount location that is not currently attached, or `nil` when mounted or local.
    static func unmountedVolumePath(for path: String = root) -> String? {
        let fm = FileManager.default
        #if os(macOS)
        if path.hasPrefix("/Volumes/") {
            let comps = URL(fileURLWithPath: path).pathComponents
            if comps.count >= 3 {
                let mount = "/Volumes/\(comps[2])"
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: mount, isDirectory: &isDir) || !isDir.boolValue {
                    return mount
                }
            }
        }
        #elseif os(Linux)
        let comps = URL(fileURLWithPath: path).pathComponents
        if comps.count >= 4 && comps[1] == "media" {
            let mount = "/media/\(comps[2])/\(comps[3])"
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: mount, isDirectory: &isDir) || !isDir.boolValue {
                return mount
            }
        } else if comps.count >= 5 && comps[1] == "run" && comps[2] == "media" {
            let mount = "/run/media/\(comps[3])/\(comps[4])"
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: mount, isDirectory: &isDir) || !isDir.boolValue {
                return mount
            }
        } else if comps.count >= 3 && comps[1] == "mnt" {
            let mount = "/mnt/\(comps[2])"
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: mount, isDirectory: &isDir) || !isDir.boolValue {
                return mount
            }
        }
        #elseif os(Windows)
        if path.count >= 3 {
            let chars = Array(path)
            if chars[0].isLetter && chars[1] == ":" && (chars[2] == "\\" || chars[2] == "/") {
                let driveRoot = "\(chars[0]):\\"
                if !fm.fileExists(atPath: driveRoot) {
                    return driveRoot
                }
            }
        }
        #endif
        return nil
    }

    /// Discovers mounted writable external or secondary volumes where downloaded models can be stored.
    static func discoverExternalVolumes() -> [StorageVolume] {
        let fm = FileManager.default
        var found: [StorageVolume] = []

        #if os(macOS)
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsReadOnlyKey,
            .volumeIsLocalKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeTotalCapacityKey,
        ]
        let urls = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        for url in urls {
            let mountPath = url.path
            guard mountPath != "/", mountPath.hasPrefix("/Volumes/") else { continue }
            let vals = try? url.resourceValues(forKeys: Set(keys))
            if vals?.volumeIsLocal == false { continue }
            if vals?.volumeIsReadOnly == true { continue }
            guard fm.isWritableFile(atPath: mountPath) else { continue }

            let name = vals?.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (name?.isEmpty == false ? name! : url.lastPathComponent)
            let freeBytes: UInt64? = vals?.volumeAvailableCapacityForImportantUsage.flatMap { $0 >= 0 ? UInt64($0) : nil }
                ?? DiskSpaceCheck.freeBytes(atPath: mountPath)
            let totalBytes: UInt64? = vals?.volumeTotalCapacity.flatMap { $0 >= 0 ? UInt64($0) : nil }
            let modelsDir = modelsPath(forCacheRoot: mountPath)
            let existingBytes = fm.fileExists(atPath: modelsDir) ? directorySizeBytes(atPath: modelsDir) : 0
            found.append(StorageVolume(
                name: label,
                mountPath: mountPath,
                cacheRoot: mountPath,
                modelsPath: modelsDir,
                freeBytes: freeBytes,
                totalBytes: totalBytes,
                existingCacheBytes: existingBytes
            ))
        }
        #elseif os(Linux)
        var rootStat = stat()
        let hasRootStat = stat("/", &rootStat) == 0
        let user = ProcessInfo.processInfo.environment["USER"] ?? NSUserName()
        let roots = [
            "/media/\(user)",
            "/run/media/\(user)",
            "/mnt",
        ]
        var seenMounts: Set<String> = []
        for parent in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: parent) else { continue }
            for item in items.sorted() where !item.hasPrefix(".") {
                let mountPath = (parent as NSString).appendingPathComponent(item)
                guard !seenMounts.contains(mountPath) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: mountPath, isDirectory: &isDir), isDir.boolValue else { continue }
                if hasRootStat {
                    var mountStat = stat()
                    guard stat(mountPath, &mountStat) == 0, mountStat.st_dev != rootStat.st_dev else { continue }
                }
                guard fm.isWritableFile(atPath: mountPath) else { continue }
                seenMounts.insert(mountPath)
                let modelsDir = modelsPath(forCacheRoot: mountPath)
                let existingBytes = fm.fileExists(atPath: modelsDir) ? directorySizeBytes(atPath: modelsDir) : 0
                let totalBytes = (try? fm.attributesOfFileSystem(forPath: mountPath))?[.systemSize] as? NSNumber
                found.append(StorageVolume(
                    name: item,
                    mountPath: mountPath,
                    cacheRoot: mountPath,
                    modelsPath: modelsDir,
                    freeBytes: DiskSpaceCheck.freeBytes(atPath: mountPath),
                    totalBytes: totalBytes?.uint64Value,
                    existingCacheBytes: existingBytes
                ))
            }
        }
        #elseif os(Windows)
        let mask = GetLogicalDrives()
        let systemDrive = (ProcessInfo.processInfo.environment["SystemDrive"] ?? "C:").uppercased()
        for bit in 0..<26 {
            guard (mask & (1 << UInt32(bit))) != 0 else { continue }
            let letter = Character(UnicodeScalar(65 + bit)!)
            let drivePrefix = "\(letter):"
            guard drivePrefix != systemDrive else { continue }
            let mountPath = "\(drivePrefix)\\"
            let driveType = mountPath.withCString(encodedAs: UTF16.self) { GetDriveTypeW($0) }
            guard driveType == UInt32(DRIVE_FIXED) || driveType == UInt32(DRIVE_REMOVABLE) else { continue }
            guard fm.isWritableFile(atPath: mountPath) else { continue }
            let modelsDir = modelsPath(forCacheRoot: mountPath)
            let existingBytes = fm.fileExists(atPath: modelsDir) ? directorySizeBytes(atPath: modelsDir) : 0
            let totalBytes = (try? fm.attributesOfFileSystem(forPath: mountPath))?[.systemSize] as? NSNumber
            found.append(StorageVolume(
                name: "Drive \(drivePrefix)",
                mountPath: mountPath,
                cacheRoot: mountPath,
                modelsPath: modelsDir,
                freeBytes: DiskSpaceCheck.freeBytes(atPath: mountPath),
                totalBytes: totalBytes?.uint64Value,
                existingCacheBytes: existingBytes
            ))
        }
        #endif

        return found.sorted { lhs, rhs in
            let lFree = lhs.freeBytes ?? 0
            let rFree = rhs.freeBytes ?? 0
            if lFree != rFree { return lFree > rFree }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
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
