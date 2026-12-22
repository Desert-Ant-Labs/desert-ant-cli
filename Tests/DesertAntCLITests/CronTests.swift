import Foundation
import XCTest
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
@testable import DesertAntCLI

final class CronTests: XCTestCase {

    private func makeTempStore() throws -> (base: URL, file: URL, cache: URL) {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("da-cron-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return (
            base,
            base.appendingPathComponent("schedules.json"),
            base.appendingPathComponent("cron-cache", isDirectory: true)
        )
    }

    func testCronExpressionAndHumanShorthandParsingAndNextFire() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        // 2026-12-21 is a Monday, 08:40 UTC
        let baseDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 8, minute: 40, second: 0))!

        // 1. Standard 5-field cron: weekdays at 09:00
        let weekdays = try CronScheduleSpec.parse("0 9 * * 1-5", now: baseDate, calendar: cal)
        XCTAssertEqual(weekdays.canonicalSchedule, "0 9 * * 1-5")
        XCTAssertEqual(weekdays.describe(calendar: cal), "Weekdays at 09:00")
        let next1 = try XCTUnwrap(weekdays.nextFireDate(after: baseDate, calendar: cal))
        XCTAssertEqual(cal.dateComponents([.year, .month, .day, .hour, .minute], from: next1),
                       DateComponents(year: 2026, month: 12, day: 21, hour: 9, minute: 0))

        // 2. Human shorthands
        let every15 = try CronScheduleSpec.parse("every 15m", now: baseDate, calendar: cal)
        XCTAssertEqual(every15.canonicalSchedule, "*/15 * * * *")
        XCTAssertEqual(every15.describe(calendar: cal), "Every 15 minutes")
        let next15 = try XCTUnwrap(every15.nextFireDate(after: baseDate, calendar: cal))
        XCTAssertEqual(cal.component(.minute, from: next15), 45)

        let daily = try CronScheduleSpec.parse("daily at 8:30am", now: baseDate, calendar: cal)
        XCTAssertEqual(daily.canonicalSchedule, "30 8 * * *")
        XCTAssertEqual(daily.describe(calendar: cal), "Daily at 08:30")
        // 08:30 already passed at 08:40 -> fires tomorrow (Dec 22)
        let nextDaily = try XCTUnwrap(daily.nextFireDate(after: baseDate, calendar: cal))
        XCTAssertEqual(cal.component(.day, from: nextDaily), 22)

        let fri = try CronScheduleSpec.parse("every friday at 5pm", now: baseDate, calendar: cal)
        XCTAssertEqual(fri.canonicalSchedule, "0 17 * * 5")
        XCTAssertEqual(fri.describe(calendar: cal), "Fridays at 17:00")

        // 3. One-shot relative timer
        let once = try CronScheduleSpec.parse("in 10m", now: baseDate, calendar: cal)
        XCTAssertTrue(once.isOneShot)
        XCTAssertEqual(once.canonicalSchedule, "once")
        XCTAssertEqual(once.oneShotDate?.timeIntervalSince(baseDate) ?? 0, 600, accuracy: 0.5)

        // 4. Invalid schedule fails cleanly
        XCTAssertThrowsError(try CronScheduleSpec.parse("not a schedule", now: baseDate, calendar: cal))
        XCTAssertThrowsError(try CronScheduleSpec.parse("99 9 * * *", now: baseDate, calendar: cal))
    }

    func testCronStoreCRUDDueJobsActiveStateAndRunHistory() throws {
        let (base, file, cache) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: base) }

        let now = Date()
        let job = try CronStore.add(
            schedule: "in 1m",
            prompt: "Summarize git status",
            name: "Git digest",
            model: "qwen3.5-4b",
            edition: "silver",
            dir: base.path,
            readOnly: true,
            tools: true,
            now: now,
            file: file,
            syncOS: false
        )
        XCTAssertEqual(job.name, "Git digest")
        XCTAssertTrue(job.enabled)
        XCTAssertTrue(job.readOnly)
        XCTAssertEqual(CronStore.find(idOrName: job.id, file: file)?.id, job.id)
        XCTAssertEqual(CronStore.find(idOrName: "Git digest", file: file)?.id, job.id)

        // Not due yet at `now`, due at `now + 120s`.
        XCTAssertTrue(CronStore.dueJobs(at: now, file: file, cacheDir: cache).isEmpty)
        XCTAssertEqual(CronStore.dueJobs(at: now.addingTimeInterval(120), file: file, cacheDir: cache).map(\.id), [job.id])

        // Active state blocks duplicate due execution while our PID is alive.
        let active = CronActiveState(jobId: job.id, runId: "run_1", pid: ProcessInfo.processInfo.processIdentifier, startedAt: now.timeIntervalSince1970, source: "test")
        XCTAssertTrue(CronStore.tryAcquireActiveState(active, cacheDir: cache))
        // Second simultaneous claim must fail atomically while PID is alive.
        XCTAssertFalse(CronStore.tryAcquireActiveState(active, cacheDir: cache))
        XCTAssertTrue(CronStore.dueJobs(at: now.addingTimeInterval(120), file: file, cacheDir: cache).isEmpty)
        CronStore.clearActiveState(for: job.id, cacheDir: cache)

        // Stale PID marker is automatically reaped on next atomic acquire.
        CronStore.writeActiveState(
            CronActiveState(jobId: job.id, runId: "run_stale", pid: 999_999, startedAt: now.timeIntervalSince1970, source: "test"),
            cacheDir: cache
        )
        XCTAssertTrue(CronStore.tryAcquireActiveState(active, cacheDir: cache))
        CronStore.clearActiveState(for: job.id, cacheDir: cache)

        // Pause -> not due.
        _ = try CronStore.update(id: job.id, file: file, syncOS: false) { j in j.enabled = false; j.nextRunAt = nil }
        XCTAssertTrue(CronStore.dueJobs(at: now.addingTimeInterval(120), file: file, cacheDir: cache).isEmpty)

        // Run history append & read.
        let rec = CronRunRecord(
            runId: "run_abc",
            jobId: job.id,
            startedAt: now.timeIntervalSince1970,
            finishedAt: now.timeIntervalSince1970 + 1.5,
            durationMs: 1500,
            status: "ok",
            model: "qwen3.5-4b",
            summary: "Working tree clean.",
            output: "Working tree clean.",
            error: nil,
            transcriptPath: nil
        )
        CronStore.appendRunRecord(rec, cacheDir: cache)
        let hist = CronStore.readRunHistory(for: job.id, limit: 10, cacheDir: cache)
        XCTAssertEqual(hist.count, 1)
        XCTAssertEqual(hist[0].summary, "Working tree clean.")

        // Remove cleans up store.
        _ = try CronStore.remove(idOrName: job.id, file: file, cacheDir: cache, syncOS: false)
        XCTAssertTrue(CronStore.loadAll(file: file).isEmpty)
    }

    func testCronCapabilitiesSlashCommandAndDoctorMetadata() {
        let caps = ChatSlashCommands.capabilities()
        XCTAssertTrue(caps.features.cron)
        XCTAssertTrue(ChatSlashCommands.all.contains { $0.name == "/cron" })
    }

    #if !os(Windows)
    func testCronRunnerExecutesOneShotAgainstServerWritesTranscriptAndDisablesJob() async throws {
        let (base, file, cache) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: base) }

        let mock = try CronMockServe()
        defer { mock.stop() }

        let job = try CronStore.add(
            schedule: "in 1m",
            prompt: "Give a one-line status check.",
            name: "Status ping",
            model: "qwen3.5-4b",
            edition: "silver",
            dir: base.path,
            readOnly: true,
            tools: false,
            file: file,
            syncOS: false
        )

        let record = try await CronRunner.runJob(
            job,
            preferredServerURL: mock.baseURL,
            source: "test",
            file: file,
            cacheDir: cache
        )

        XCTAssertEqual(record.status, "ok")
        XCTAssertEqual(record.output, "Scheduled check passed cleanly.")
        let transcriptPath = try XCTUnwrap(record.transcriptPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: transcriptPath))
        let loaded = try XCTUnwrap(ChatTranscript.loadSession(from: transcriptPath))
        XCTAssertEqual(loaded.name, "[Cron] Status ping")
        XCTAssertEqual(loaded.turns.count, 1)
        XCTAssertEqual(loaded.turns[0].assistantText, "Scheduled check passed cleanly.")

        // One-shot job is automatically disabled after running and records its summary.
        let updated = try XCTUnwrap(CronStore.find(idOrName: job.id, file: file))
        XCTAssertFalse(updated.enabled)
        XCTAssertEqual(updated.runCount, 1)
        XCTAssertEqual(updated.lastStatus, "ok")
        XCTAssertEqual(updated.lastSummary, "Scheduled check passed cleanly.")
        XCTAssertNil(CronStore.activeState(for: job.id, cacheDir: cache))
        try? FileManager.default.removeItem(atPath: transcriptPath)
    }
    #endif
}

#if !os(Windows)
private final class CronMockServe: @unchecked Sendable {
    let port: UInt16
    var baseURL: String { "http://127.0.0.1:\(port)" }
    private let serverFD: Int32
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        #if canImport(Glibc)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        guard fd >= 0 else { throw NSError(domain: "cronmock", code: 1) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw NSError(domain: "cronmock", code: 2)
        }

        var sin = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sin) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        self.port = UInt16(bigEndian: sin.sin_port)
        self.serverFD = fd

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.withLock { stopped = true }
        shutdown(serverFD, Int32(SHUT_RDWR))
        close(serverFD)
    }

    private func acceptLoop() {
        while !lock.withLock({ stopped }) {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(serverFD, sa, &clientLen)
                }
            }
            if cfd < 0 { break }
            var buf = [UInt8](repeating: 0, count: 16384)
            _ = read(cfd, &buf, buf.count)
            let sse = [
                #"data: {"choices":[{"delta":{"content":"Scheduled check passed cleanly."}}]}"#,
                #"data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":20,"completion_tokens":6,"total_tokens":26}}"#,
                "data: [DONE]",
                "",
            ].joined(separator: "\n\n")
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Desert-Ant-Server: 1\r\nConnection: close\r\n\r\n\(sse)"
            _ = resp.withCString { write(cfd, $0, strlen($0)) }
            close(cfd)
        }
    }
}
#endif
