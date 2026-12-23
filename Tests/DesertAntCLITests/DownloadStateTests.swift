import Foundation
import LLM
import XCTest
@testable import DesertAntCLI

final class DownloadStateTests: XCTestCase {
    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-download-state-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        super.tearDown()
    }

    func testCacheBaseDirectoryRespectsDesertAntCacheEnv() {
        let custom = tempDir.appendingPathComponent("custom-cache").path
        let env = ["DESERTANT_CACHE": custom]
        XCTAssertEqual(DownloadState.defaultDirectory(env: env), (custom as NSString).appendingPathComponent("downloads"))
        XCTAssertEqual(ChatSessionStore.defaultDirectory(env: env), (custom as NSString).appendingPathComponent("sessions"))
        XCTAssertEqual(ServeDiscovery.defaultRegistryDirectory(env: env), (custom as NSString).appendingPathComponent("servers"))

        // Without env var, downloads sits beside sessions under ~/.cache/desert-ant.
        let defaultDownloads = DownloadState.defaultDirectory(env: [:])
        let defaultSessions = ChatSessionStore.defaultDirectory(env: [:])
        XCTAssertEqual(
            URL(fileURLWithPath: defaultDownloads).deletingLastPathComponent().path,
            URL(fileURLWithPath: defaultSessions).deletingLastPathComponent().path
        )
        XCTAssertTrue(defaultDownloads.hasSuffix("/downloads"))
    }

    func testTrackerWritesSchemaThrottlesProgressAndLeavesTerminalFile() throws {
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        final class FakeClock: @unchecked Sendable {
            private let lock = NSLock()
            var date = Date(timeIntervalSince1970: 1_797_883_800) // 2026-12-21T20:10:00Z
            func advance(_ seconds: TimeInterval) { lock.withLock { date = date.addingTimeInterval(seconds) } }
            func now() -> Date { lock.withLock { date } }
        }
        let clock = FakeClock()

        let tracker = DownloadState.Tracker(
            model: "qwen3.5-4b",
            edition: "silver",
            displayName: "Qwen3.5 4B",
            totalBytes: 2_300_000_000,
            directory: downloadsDir,
            pid: 4242,
            throttleInterval: 0.5,
            nowProvider: { clock.now() }
        )
        tracker.start()

        let path = DownloadState.filePath(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir)
        XCTAssertTrue(path.hasSuffix("/qwen3.5-4b-silver.json"))

        let initial = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(initial.model, "qwen3.5-4b")
        XCTAssertEqual(initial.edition, "silver")
        XCTAssertEqual(initial.displayName, "Qwen3.5 4B")
        XCTAssertEqual(initial.state, .downloading)
        XCTAssertEqual(initial.completedBytes, 0)
        XCTAssertEqual(initial.totalBytes, 2_300_000_000)
        XCTAssertEqual(initial.pid, 4242)
        XCTAssertNil(initial.error)

        // Update within 500 ms window is throttled.
        clock.advance(0.2)
        tracker.update(completedBytes: 100_000_000, totalBytes: 2_300_000_000)
        let throttled = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(throttled.completedBytes, 0)

        // Update after >= 500 ms writes atomically.
        clock.advance(0.4)
        tracker.update(completedBytes: 1_234_567_890, totalBytes: 2_300_000_000)
        let mid = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(mid.state, .downloading)
        XCTAssertEqual(mid.completedBytes, 1_234_567_890)
        XCTAssertEqual(mid.totalBytes, 2_300_000_000)

        // Reaching totalBytes immediately transitions to verifying even within 500 ms.
        clock.advance(0.1)
        tracker.update(completedBytes: 2_300_000_000, totalBytes: 2_300_000_000)
        let verifying = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(verifying.state, .verifying)

        // Terminal done writes immediately and stays on disk.
        clock.advance(0.1)
        tracker.finishDone(finalBytes: 2_300_000_000)
        let done = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(done.completedBytes, 2_300_000_000)
        XCTAssertNil(done.error)

        // Late updates after terminal state cannot overwrite done.
        clock.advance(1.0)
        tracker.finishFailed("late error")
        tracker.finishCancelled()
        let stillDone = try XCTUnwrap(DownloadState.read(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(stillDone.state, .done)
        XCTAssertNil(stillDone.error)
    }

    func testTrackerWritesFailedWithErrorAndCancelledCleanly() throws {
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        let failed = DownloadState.Tracker(
            model: "gemma-4-e2b",
            edition: "standard",
            displayName: "Gemma 4 E2B",
            totalBytes: 1_000,
            directory: downloadsDir
        )
        failed.start()
        failed.finishFailed("HTTP 404")
        let failRec = try XCTUnwrap(DownloadState.read(model: "gemma-4-e2b", edition: "standard", directory: downloadsDir))
        XCTAssertEqual(failRec.state, .failed)
        XCTAssertEqual(failRec.error, "HTTP 404")

        // Next download of the same model replaces the previous file cleanly.
        let cancelled = DownloadState.Tracker(
            model: "gemma-4-e2b",
            edition: "standard",
            displayName: "Gemma 4 E2B",
            totalBytes: 1_000,
            directory: downloadsDir
        )
        cancelled.start()
        cancelled.finishCancelled()
        let cancelRec = try XCTUnwrap(DownloadState.read(model: "gemma-4-e2b", edition: "standard", directory: downloadsDir))
        XCTAssertEqual(cancelRec.state, .cancelled)
        XCTAssertNil(cancelRec.error)
    }

    func testRunTrackedWritesCancelledWhenTaskIsCancelled() async throws {
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        let tracker = DownloadState.Tracker(
            model: "gemma-4-e2b",
            edition: "silver",
            displayName: "Gemma 4 E2B",
            totalBytes: 5_000_000,
            directory: downloadsDir
        )
        tracker.start()

        let task = Task {
            try await DownloadState.runTracked(tracker: tracker) {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                return "never"
            }
        }
        try await Task.sleep(nanoseconds: 60_000_000)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected DownloadCancelledError")
        } catch is DownloadCancelledError {
            // Expected
        }

        let rec = try XCTUnwrap(DownloadState.read(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(rec.state, .cancelled)
    }

    func testActiveExternalDownloadRespectsProcessLivenessAndSurfacesInCatalog() {
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        let myPid = Int(ProcessInfo.processInfo.processIdentifier)

        let alive = DownloadState.Record(
            model: "gemma-4-e2b",
            edition: "silver",
            displayName: "Gemma 4 E2B",
            state: .downloading,
            completedBytes: 250_000_000,
            totalBytes: 1_000_000_000,
            pid: myPid,
            startedAt: DownloadState.formatISO8601(),
            updatedAt: DownloadState.formatISO8601(),
            error: nil
        )
        XCTAssertTrue(DownloadState.write(alive, directory: downloadsDir))
        XCTAssertEqual(
            DownloadState.activeExternalDownload(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir)?.completedBytes,
            250_000_000
        )

        // Dead PID is ignored.
        let dead = DownloadState.Record(
            model: "qwen3.5-4b",
            edition: "silver",
            displayName: "Qwen3.5 4B",
            state: .downloading,
            completedBytes: 50,
            totalBytes: 100,
            pid: 999_999,
            startedAt: DownloadState.formatISO8601(),
            updatedAt: DownloadState.formatISO8601(),
            error: nil
        )
        XCTAssertTrue(DownloadState.write(dead, directory: downloadsDir))
        XCTAssertNil(DownloadState.activeExternalDownload(model: "qwen3.5-4b", edition: "silver", directory: downloadsDir))

        // ServePull.catalog reflects active external download progress.
        let entry = LLMCatalog.resolve("gemma-4-e2b")!
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 32 * 1_073_741_824,
            freeDiskBytes: 200 * 1_073_741_824,
            hasMetal: true,
            gpuMemoryBytes: 26_800_603_136,
            gpuDeviceName: "Apple Test GPU",
            isConstrainedMobileOS: false
        )
        let catalog = ServePull.catalog(
            canDownload: true,
            edition: .silver,
            capabilities: caps,
            extraDir: tempDir.path,
            jobs: ServePull.Jobs(),
            models: [entry],
            downloadsDirectory: downloadsDir
        )
        XCTAssertEqual(catalog.models.first?.downloading?.completed, 250_000_000)
        XCTAssertEqual(catalog.models.first?.downloading?.total, 1_000_000_000)
    }

    func testDownloadLockWithLockStatusReportsWaiters() async throws {
        let cacheRoot = tempDir.appendingPathComponent("cache").path
        let key = "llm-gemma-4-e2b-silver"

        actor Collector {
            var results: [(Int, Bool)] = []
            func record(_ id: Int, _ waited: Bool) { results.append((id, waited)) }
        }
        let collector = Collector()

        async let first: Void = DownloadLock.withLockStatus(key: key, cacheRoot: cacheRoot) { didWait in
            await collector.record(1, didWait)
            try await Task.sleep(nanoseconds: 150_000_000)
        }
        try await Task.sleep(nanoseconds: 30_000_000)
        async let second: Void = DownloadLock.withLockStatus(key: key, cacheRoot: cacheRoot) { didWait in
            await collector.record(2, didWait)
        }
        _ = try await (first, second)

        let recorded = await collector.results
        XCTAssertEqual(recorded.count, 2)
        XCTAssertEqual(recorded[0].0, 1)
        XCTAssertEqual(recorded[0].1, false)
        XCTAssertEqual(recorded[1].0, 2)
        XCTAssertEqual(recorded[1].1, true)
    }

    func testDoctorReportIncludesDownloadsDir() throws {
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        let caps = LLMDeviceCapabilities(
            totalMemoryBytes: 32 * 1_073_741_824,
            freeDiskBytes: 200 * 1_073_741_824,
            hasMetal: true,
            gpuMemoryBytes: 26_800_603_136,
            gpuDeviceName: "Apple Test GPU",
            isConstrainedMobileOS: false
        )
        let report = Doctor.buildReport(
            capabilities: caps,
            cachePath: tempDir.path,
            downloadsDir: downloadsDir,
            downloadedLLMs: [],
            latest: nil
        )
        XCTAssertEqual(report.downloadsDir, downloadsDir)

        let data = try JSONEncoder().encode(report)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["downloadsDir"] as? String, downloadsDir)
    }

    #if !os(Windows)
    func testCrossProcessFlockWaiterPollsStateFileAndSeesDone() async throws {
        let cacheRoot = tempDir.appendingPathComponent("cache").path
        let downloadsDir = tempDir.appendingPathComponent("downloads").path
        try FileManager.default.createDirectory(atPath: downloadsDir, withIntermediateDirectories: true)

        let key = "llm-gemma-4-e2b-silver"
        let lockPath = DownloadLock.lockFilePath(for: key, cacheRoot: cacheRoot)
        let statePath = DownloadState.filePath(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir)

        let seenPath = tempDir.appendingPathComponent("seen").path

        // Child process acquires the exact OS flock, writes downloading progress, then marks done and
        // unlocks once the waiter has seen that progress.
        let script = """
        import fcntl, json, os, sys, time
        lock_path, state_path, seen_path = sys.argv[1:4]
        fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o644)
        fcntl.flock(fd, fcntl.LOCK_EX)
        def write_state(state, done):
            tmp = state_path + ".tmp"
            with open(tmp, "w") as f:
                json.dump({
                    "model": "gemma-4-e2b", "edition": "silver", "displayName": "Gemma 4 E2B",
                    "state": state, "completedBytes": done, "totalBytes": 1000,
                    "pid": os.getpid(), "startedAt": "2026-12-21T20:10:00Z", "updatedAt": "2026-12-21T20:10:01Z"
                }, f)
            os.replace(tmp, state_path)
        write_state("downloading", 350)
        deadline = time.time() + 10
        while not os.path.exists(seen_path) and time.time() < deadline:
            time.sleep(0.025)
        write_state("done", 1000)
        fcntl.flock(fd, fcntl.LOCK_UN)
        os.close(fd)
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-c", script, lockPath, statePath, seenPath]
        try proc.run()

        // Wait until the child has written the initial downloading state and holds the flock.
        for _ in 0..<400 {
            if DownloadState.read(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir)?.state == .downloading {
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }

        final class Observed: @unchecked Sendable {
            private let lock = NSLock()
            var bytes: [Int64] = []
            func add(_ b: Int64) { lock.withLock { bytes.append(b) } }
            var values: [Int64] { lock.withLock { bytes } }
        }
        let observed = Observed()

        let waited = try await DownloadLock.withLockStatus(
            key: key,
            cacheRoot: cacheRoot,
            onWaiting: {
                if let rec = DownloadState.read(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir) {
                    observed.add(rec.completedBytes)
                    FileManager.default.createFile(atPath: seenPath, contents: nil)
                }
            }
        ) { didWait in
            return didWait
        }

        proc.waitUntilExit()
        XCTAssertTrue(waited)
        XCTAssertTrue(observed.values.contains(350))
        let finalRec = try XCTUnwrap(DownloadState.read(model: "gemma-4-e2b", edition: "silver", directory: downloadsDir))
        XCTAssertEqual(finalRec.state, .done)
        XCTAssertEqual(finalRec.completedBytes, 1000)
    }
    #endif
}
