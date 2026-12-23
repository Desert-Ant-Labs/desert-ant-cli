import Foundation
import LLM

/// Identifies and safely reclaims stale cache space (orphaned partial downloads and
/// superseded older model revisions) without touching active weights or saved chat history.
enum CachePruner {
    enum Kind: String, Codable, Equatable, Sendable {
        case partialDownload = "partial_download"
        case supersededRevision = "superseded_revision"
        case emptyDirectory = "empty_directory"
    }

    struct Item: Codable, Equatable, Sendable {
        let kind: Kind
        let path: String
        let bytes: UInt64
        let reason: String
    }

    struct ScanReport: Codable, Equatable, Sendable {
        let cachePath: String
        let reclaimableBytes: UInt64
        let items: [Item]
    }

    struct PruneResult: Codable, Equatable, Sendable {
        let dryRun: Bool
        let cachePath: String
        let freedBytes: UInt64
        let removedCount: Int
        let items: [Item]
    }

    /// Scans `cacheRoot` for reclaimable storage:
    /// 1. Orphaned temporary/partial download files (`*.part`, `*.download`, `*.tmp`) whose
    ///    mtime is older than `stalePartialAgeSeconds` (default 10 minutes) and no active
    ///    download process is writing them.
    /// 2. Superseded model revision directories under `desert-ant-labs/<repo>/<rev>` when
    ///    a different active catalog revision is already downloaded (or empty revision dirs).
    static func scan(
        cacheRoot: String = CacheLocation.root,
        activeRevisionsByRepo: [String: Set<String>]? = nil,
        stalePartialAgeSeconds: TimeInterval = 600,
        now: Date = Date()
    ) -> ScanReport {
        let fm = FileManager.default
        guard fm.fileExists(atPath: cacheRoot) else {
            return ScanReport(cachePath: cacheRoot, reclaimableBytes: 0, items: [])
        }
        let canonicalRoot = URL(fileURLWithPath: cacheRoot).resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = canonicalRoot.hasSuffix("/") ? canonicalRoot : canonicalRoot + "/"
        func isSafelyContained(_ path: String) -> Bool {
            let url = URL(fileURLWithPath: path)
            if let vals = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]), vals.isSymbolicLink == true {
                return false
            }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
            return resolved.hasPrefix(rootPrefix)
        }

        let catalogRevisions = activeRevisionsByRepo ?? currentCatalogRevisionsByRepo()
        var items: [Item] = []
        var coveredDirs: Set<String> = []

        // 1. Check `desert-ant-labs/<repo>/<revision>` for superseded or empty revision folders.
        let orgDir = (cacheRoot as NSString).appendingPathComponent("desert-ant-labs")
        if isSafelyContained(orgDir), let repos = try? fm.contentsOfDirectory(atPath: orgDir) {
            for repo in repos.sorted() {
                let repoKey = "desert-ant-labs/\(repo)".lowercased()
                let repoDir = (orgDir as NSString).appendingPathComponent(repo)
                guard isSafelyContained(repoDir) else { continue }
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: repoDir, isDirectory: &isDir), isDir.boolValue else { continue }
                guard let revs = try? fm.contentsOfDirectory(atPath: repoDir) else { continue }
                let activeSet = catalogRevisions[repoKey] ?? []

                let hasActiveDownloaded = activeSet.contains { rev in
                    let revDir = (repoDir as NSString).appendingPathComponent(rev)
                    return isSafelyContained(revDir) && directoryContainsWeightFile(revDir)
                }

                for rev in revs.sorted() where !rev.hasPrefix(".") {
                    let revDir = (repoDir as NSString).appendingPathComponent(rev)
                    guard isSafelyContained(revDir) else { continue }
                    var revIsDir: ObjCBool = false
                    guard fm.fileExists(atPath: revDir, isDirectory: &revIsDir), revIsDir.boolValue else { continue }
                    if activeSet.contains(rev) { continue }

                    let dirSize = UInt64(max(0, CacheLocation.directorySizeBytes(atPath: revDir)))
                    if dirSize == 0 && !directoryContainsNonHiddenFiles(revDir) {
                        items.append(Item(
                            kind: .emptyDirectory,
                            path: revDir,
                            bytes: 0,
                            reason: "Empty older revision directory (\(repo)/\(rev))"
                        ))
                        coveredDirs.insert(WorkspaceScope.normalizedPathKey(revDir))
                    } else if hasActiveDownloaded {
                        items.append(Item(
                            kind: .supersededRevision,
                            path: revDir,
                            bytes: dirSize,
                            reason: "Superseded revision \(repo)/\(rev) (newer revision already cached)"
                        ))
                        coveredDirs.insert(WorkspaceScope.normalizedPathKey(revDir))
                    }
                }
            }
        }

        // 2. Scan for orphaned partial downloads anywhere under cacheRoot (excluding already-covered dirs).
        // Skip partial files while any tracked download process is alive on this machine.
        let hasLiveDownload = hasActiveDownloadProcess()
        if !hasLiveDownload, let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: cacheRoot),
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsPackageDescendants]
        ) {
            let partialExts: Set<String> = ["part", "download", "tmp"]
            for case let fileURL as URL in enumerator {
                let path = fileURL.path
                let normPath = WorkspaceScope.normalizedPathKey(path)
                if coveredDirs.contains(where: { normPath == $0 || normPath.hasPrefix($0 + "/") }) {
                    continue
                }
                let ext = fileURL.pathExtension.lowercased()
                guard partialExts.contains(ext) else { continue }
                guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]),
                      vals.isRegularFile == true,
                      vals.isSymbolicLink != true,
                      isSafelyContained(path) else { continue }
                guard let mtime = vals.contentModificationDate,
                      now.timeIntervalSince(mtime) >= stalePartialAgeSeconds else {
                    continue
                }
                let bytes = UInt64(max(0, vals.fileSize ?? 0))
                items.append(Item(
                    kind: .partialDownload,
                    path: path,
                    bytes: bytes,
                    reason: "Interrupted download (\(fileURL.lastPathComponent))"
                ))
            }
        }

        items.sort {
            if $0.bytes != $1.bytes { return $0.bytes > $1.bytes }
            return $0.path < $1.path
        }
        let total = items.reduce(UInt64(0)) { $0 &+ $1.bytes }
        return ScanReport(cachePath: cacheRoot, reclaimableBytes: total, items: items)
    }

    static func prune(
        cacheRoot: String = CacheLocation.root,
        activeRevisionsByRepo: [String: Set<String>]? = nil,
        stalePartialAgeSeconds: TimeInterval = 600,
        dryRun: Bool = true
    ) -> PruneResult {
        let report = scan(
            cacheRoot: cacheRoot,
            activeRevisionsByRepo: activeRevisionsByRepo,
            stalePartialAgeSeconds: stalePartialAgeSeconds
        )
        if dryRun {
            return PruneResult(
                dryRun: true,
                cachePath: report.cachePath,
                freedBytes: report.reclaimableBytes,
                removedCount: 0,
                items: report.items
            )
        }
        let fm = FileManager.default
        var removed: [Item] = []
        var freed: UInt64 = 0
        for item in report.items {
            if (try? fm.removeItem(atPath: item.path)) != nil {
                removed.append(item)
                freed &+= item.bytes
            }
        }
        return PruneResult(
            dryRun: false,
            cachePath: report.cachePath,
            freedBytes: freed,
            removedCount: removed.count,
            items: removed
        )
    }

    private static func hasActiveDownloadProcess(directory: String = DownloadState.defaultDirectory()) -> Bool {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: directory) else { return false }
        let dec = JSONDecoder()
        for name in entries where name.hasSuffix(".json") {
            let full = (directory as NSString).appendingPathComponent(name)
            guard let data = IntegrationFileIO.readBoundedNoFollow(from: URL(fileURLWithPath: full), maxBytes: 64 * 1024),
                  let rec = try? dec.decode(DownloadState.Record.self, from: data) else {
                continue
            }
            if (rec.state == .downloading || rec.state == .verifying),
               rec.pid > 0,
               DownloadState.isProcessAlive(rec.pid) {
                return true
            }
        }
        return false
    }

    private static func currentCatalogRevisionsByRepo() -> [String: Set<String>] {
        var map: [String: Set<String>] = [:]
        for entry in LLMCatalog.all {
            for pref in [LLMEditionPreference.silver, LLMEditionPreference.standard] {
                if let desc = entry.descriptor(for: pref),
                   let repo = desc.repo, !repo.isEmpty,
                   let rev = desc.revision, !rev.isEmpty {
                    map[repo.lowercased(), default: []].insert(rev)
                }
            }
        }
        for model in Manifest.shared.models {
            if let repo = model.weights.repo, !repo.isEmpty,
               let rev = model.weights.revision, !rev.isEmpty {
                map[repo.lowercased(), default: []].insert(rev)
            }
        }
        return map
    }

    private static func directoryContainsWeightFile(_ dir: String) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: dir) else { return false }
        for case let rel as String in enumerator {
            let lower = rel.lowercased()
            if lower.hasSuffix(".antk") || lower.hasSuffix(".mlmodelc") || lower.hasSuffix(".onnx") || lower.hasSuffix(".safetensors") {
                return true
            }
        }
        return false
    }

    private static func directoryContainsNonHiddenFiles(_ dir: String) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: dir) else { return false }
        for case let rel as String in enumerator {
            let name = (rel as NSString).lastPathComponent
            if name.hasPrefix(".") { continue }
            let full = (dir as NSString).appendingPathComponent(rel)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                return true
            }
        }
        return false
    }
}
