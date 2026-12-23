import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class StorageReadinessTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dal-storage-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testEvaluateReadinessBlocksOnDiskBeforeBackend() throws {
        let entry = try XCTUnwrap(LLMCatalog.all.first(where: { $0.canDownload }))
        let desc = try XCTUnwrap(entry.downloadableDescriptor(for: entry.defaultEdition))
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 64 * 1_073_741_824,
            availableMemoryBytes: 48 * 1_073_741_824,
            freeDiskBytes: 1 * 1_073_741_824, // 1GB free
            hasMetal: true,
            hasCUDA: false,
            hasVulkan: false,
            gpuMemoryBytes: 48 * 1_073_741_824,
            gpuDeviceName: "Apple Test GPU"
        )
        let fit = LLMCatalog.fit(for: entry, local: nil, capabilities: caps)
        let compat = desc.checkCompatibility(on: caps, alreadyDownloaded: false)
        let readiness = DiskSpaceCheck.evaluateReadiness(
            entry: entry,
            descriptor: desc,
            isDownloaded: false,
            fit: fit,
            compat: compat,
            capabilities: caps,
            freeDiskBytes: caps.freeDiskBytes
        )
        XCTAssertFalse(readiness.runnableHere)
        XCTAssertEqual(readiness.blockedBy, "disk")
        XCTAssertEqual(readiness.downloadBytes, desc.approximateBytes)
        XCTAssertEqual(readiness.neededBytes, desc.approximateBytes &+ DiskSpaceCheck.defaultHeadroomBytes)
        XCTAssertEqual(readiness.freeBytes, caps.freeDiskBytes)
    }

    func testEvaluateReadinessAllowsAlreadyDownloadedWhenDiskTight() throws {
        let entry = try XCTUnwrap(LLMCatalog.all.first(where: { $0.canDownload }))
        let desc = try XCTUnwrap(entry.downloadableDescriptor(for: entry.defaultEdition))
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 64 * 1_073_741_824,
            availableMemoryBytes: 48 * 1_073_741_824,
            freeDiskBytes: 500 * 1_048_576, // 500MB free, but model is already on disk
            hasMetal: true,
            hasCUDA: false,
            hasVulkan: false,
            gpuMemoryBytes: 48 * 1_073_741_824,
            gpuDeviceName: "Apple Test GPU"
        )
        let fit = LLMCatalog.fit(for: entry, local: nil, capabilities: caps)
        let compat = desc.checkCompatibility(on: caps, alreadyDownloaded: true)
        let readiness = DiskSpaceCheck.evaluateReadiness(
            entry: entry,
            descriptor: desc,
            isDownloaded: true,
            fit: fit,
            compat: compat,
            capabilities: caps,
            freeDiskBytes: caps.freeDiskBytes
        )
        XCTAssertTrue(readiness.runnableHere)
        XCTAssertNil(readiness.blockedBy)
        XCTAssertNil(readiness.neededBytes)
        XCTAssertNil(readiness.freeBytes)
    }

    func testEvaluateReadinessBlocksOnMemoryWhenTooLarge() throws {
        let entry = try XCTUnwrap(LLMCatalog.all.first(where: { $0.canDownload }))
        let desc = try XCTUnwrap(entry.downloadableDescriptor(for: entry.defaultEdition))
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 512 * 1_048_576, // 512MB RAM
            availableMemoryBytes: 256 * 1_048_576,
            freeDiskBytes: 500 * 1_073_741_824,
            hasMetal: true,
            hasCUDA: false,
            hasVulkan: false,
            gpuMemoryBytes: 256 * 1_048_576,
            gpuDeviceName: "Tiny GPU"
        )
        let fit = LLMCatalog.fit(for: entry, local: nil, capabilities: caps)
        let compat = desc.checkCompatibility(on: caps, alreadyDownloaded: false)
        let readiness = DiskSpaceCheck.evaluateReadiness(
            entry: entry,
            descriptor: desc,
            isDownloaded: false,
            fit: fit,
            compat: compat,
            capabilities: caps,
            freeDiskBytes: caps.freeDiskBytes
        )
        XCTAssertFalse(readiness.runnableHere)
        XCTAssertEqual(readiness.blockedBy, "memory")
        XCTAssertNotNil(readiness.neededBytes)
        XCTAssertEqual(readiness.freeBytes, caps.totalMemoryBytes)
    }

    func testUnifiedCapabilitiesMatchesDiskSpaceCheckFreeBytes() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let caps = DiskSpaceCheck.unifiedCapabilities(cacheRoot: dir.path, cachePath: dir.path)
        let directFree = DiskSpaceCheck.freeBytes(atPath: dir.path)
        XCTAssertNotNil(directFree)
        XCTAssertNotNil(caps.freeDiskBytes)
        if let directFree, let capsFree = caps.freeDiskBytes {
            // Two consecutive stat calls on the same volume should be within 50MB of each other.
            let diff = directFree > capsFree ? directFree - capsFree : capsFree - directFree
            XCTAssertLessThan(diff, 50 * 1_048_576)
        }
    }

    func testCachePrunerRemovesSupersededRevisionsAndStalePartialsOnly() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let fm = FileManager.default
        let repoDir = root.appendingPathComponent("desert-ant-labs/sample-model", isDirectory: true)
        let activeRev = repoDir.appendingPathComponent("rev-current", isDirectory: true)
        let oldRev = repoDir.appendingPathComponent("rev-old", isDirectory: true)
        let emptyRev = repoDir.appendingPathComponent("rev-empty", isDirectory: true)
        try fm.createDirectory(at: activeRev, withIntermediateDirectories: true)
        try fm.createDirectory(at: oldRev, withIntermediateDirectories: true)
        try fm.createDirectory(at: emptyRev, withIntermediateDirectories: true)

        let activeWeight = activeRev.appendingPathComponent("model.antk")
        let oldWeight = oldRev.appendingPathComponent("model.antk")
        let stalePartial = activeRev.appendingPathComponent("weights.antk.part")
        let freshPartial = activeRev.appendingPathComponent("live.antk.part")

        try Data(repeating: 1, count: 4096).write(to: activeWeight)
        try Data(repeating: 2, count: 2048).write(to: oldWeight)
        try Data(repeating: 3, count: 1024).write(to: stalePartial)
        try Data(repeating: 4, count: 512).write(to: freshPartial)

        // Backdate stalePartial by 1 hour so it qualifies as orphaned.
        let oldDate = Date().addingTimeInterval(-3600)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: stalePartial.path)

        let activeMap: [String: Set<String>] = ["desert-ant-labs/sample-model": ["rev-current"]]
        let dry = CachePruner.prune(cacheRoot: root.path, activeRevisionsByRepo: activeMap, dryRun: true)
        XCTAssertTrue(dry.dryRun)
        XCTAssertEqual(dry.removedCount, 0)
        XCTAssertEqual(dry.freedBytes, 2048 + 1024)
        XCTAssertEqual(Set(dry.items.map(\.kind)), [.supersededRevision, .partialDownload, .emptyDirectory])
        XCTAssertTrue(fm.fileExists(atPath: oldWeight.path))
        XCTAssertTrue(fm.fileExists(atPath: stalePartial.path))

        let live = CachePruner.prune(cacheRoot: root.path, activeRevisionsByRepo: activeMap, dryRun: false)
        XCTAssertFalse(live.dryRun)
        XCTAssertEqual(live.removedCount, 3)
        XCTAssertEqual(live.freedBytes, 2048 + 1024)

        XCTAssertTrue(fm.fileExists(atPath: activeWeight.path), "Active revision must never be pruned")
        XCTAssertTrue(fm.fileExists(atPath: freshPartial.path), "Recent in-progress partial must never be pruned")
        XCTAssertFalse(fm.fileExists(atPath: oldRev.path))
        XCTAssertFalse(fm.fileExists(atPath: emptyRev.path))
        XCTAssertFalse(fm.fileExists(atPath: stalePartial.path))
    }

    func testCachePrunerRejectsSymlinksAndNeverDeletesOutsideCacheRoot() throws {
        #if !os(Windows)
        let root = try makeTempDir()
        let outside = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let fm = FileManager.default
        let preciousFile = outside.appendingPathComponent("keep.txt")
        try Data("do-not-delete".utf8).write(to: preciousFile)

        let repoDir = root.appendingPathComponent("desert-ant-labs/sample-model", isDirectory: true)
        let activeRev = repoDir.appendingPathComponent("rev-current", isDirectory: true)
        try fm.createDirectory(at: activeRev, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: activeRev.appendingPathComponent("model.antk"))

        // Symlink posing as a superseded revision pointing outside cacheRoot.
        let symlinkRev = repoDir.appendingPathComponent("rev-symlink")
        try fm.createSymbolicLink(atPath: symlinkRev.path, withDestinationPath: outside.path)

        let activeMap: [String: Set<String>] = ["desert-ant-labs/sample-model": ["rev-current"]]
        let result = CachePruner.prune(cacheRoot: root.path, activeRevisionsByRepo: activeMap, dryRun: false)
        XCTAssertEqual(result.removedCount, 0)
        XCTAssertTrue(fm.fileExists(atPath: preciousFile.path), "Symlink target outside cacheRoot must never be deleted")
        #endif
    }
}
