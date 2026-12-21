import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A scheduled local Desert Ant task persisted in `~/.config/desertant/schedules.json`.
struct CronJob: Codable, Equatable, Sendable {
    let id: String
    var name: String
    /// Normalized 5-field cron expression (e.g. `"0 9 * * 1-5"`) or `"once"`.
    var schedule: String
    /// Human-readable description (e.g. `"Weekdays at 09:00"` or `"Once at 2026-12-22 09:00"`).
    var scheduleSummary: String
    /// Non-nil for one-shot schedules.
    var runAt: TimeInterval?
    var prompt: String
    var model: String?
    var edition: String
    var dir: String?
    var readOnly: Bool
    var tools: Bool
    var enabled: Bool
    let createdAt: TimeInterval
    var nextRunAt: TimeInterval?
    var lastRunAt: TimeInterval?
    /// `"ok"`, `"error"`, `"cancelled"`, or `"running"`.
    var lastStatus: String?
    var lastSummary: String?
    var lastDurationMs: Double?
    var lastTranscriptPath: String?
    var runCount: Int

    var isOneShot: Bool { schedule == "once" }

    func recomputedNextRunAt(after now: Date = Date()) -> TimeInterval? {
        guard enabled else { return nil }
        if isOneShot {
            guard let target = runAt else { return nil }
            if let last = lastRunAt, last >= target { return nil }
            return target
        }
        guard let expr = try? CronExpression(parsing: schedule),
              let next = expr.nextFireDate(after: now) else {
            return nil
        }
        return next.timeIntervalSince1970
    }
}

/// One completed (or cancelled/failed) execution entry appended to `~/.cache/desert-ant/cron/runs/<jobId>.jsonl`.
struct CronRunRecord: Codable, Equatable, Sendable {
    let runId: String
    let jobId: String
    let startedAt: TimeInterval
    let finishedAt: TimeInterval
    let durationMs: Double
    /// `"ok"`, `"error"`, or `"cancelled"`.
    let status: String
    let model: String?
    let summary: String
    let output: String
    let error: String?
    let transcriptPath: String?
}

/// Atomic active-run marker written to `~/.cache/desert-ant/cron/active/<jobId>.json`.
/// Enables cross-process deduplication and clean cancellation from CLI, Web UI, or Swarm.
struct CronActiveState: Codable, Equatable, Sendable {
    let jobId: String
    let runId: String
    let pid: Int32
    let startedAt: TimeInterval
    let source: String
}

/// Thread-safe, atomic local store for scheduled tasks, run logs, and active-run state.
enum CronStore {
    private static let lock = NSLock()

    static var defaultSchedulesFile: URL {
        if let override = ProcessInfo.processInfo.environment["DESERTANT_SCHEDULES_PATH"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: override)
        }
        return APIKey.file.deletingLastPathComponent().appendingPathComponent("schedules.json")
    }

    static func defaultCronCacheDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        URL(fileURLWithPath: DownloadState.cliCacheBaseDirectory(env: env), isDirectory: true)
            .appendingPathComponent("cron", isDirectory: true)
    }

    static func runsDirectory(cacheDir: URL = defaultCronCacheDirectory()) -> URL {
        cacheDir.appendingPathComponent("runs", isDirectory: true)
    }

    static func activeDirectory(cacheDir: URL = defaultCronCacheDirectory()) -> URL {
        cacheDir.appendingPathComponent("active", isDirectory: true)
    }

    static func activeFile(for jobId: String, cacheDir: URL = defaultCronCacheDirectory()) -> URL {
        activeDirectory(cacheDir: cacheDir).appendingPathComponent("\(sanitizeID(jobId)).json")
    }

    static func runLogFile(for jobId: String, cacheDir: URL = defaultCronCacheDirectory()) -> URL {
        runsDirectory(cacheDir: cacheDir).appendingPathComponent("\(sanitizeID(jobId)).jsonl")
    }

    static func sanitizeID(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let s = String(cleaned)
        return s.isEmpty ? "job" : s
    }

    static func newJobID() -> String {
        let hex = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6)).lowercased()
        return "job_\(hex)"
    }

    static func defaultName(for prompt: String) -> String {
        let clean = prompt
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.count <= 48 { return clean.isEmpty ? "Scheduled task" : clean }
        return String(clean.prefix(45)).trimmingCharacters(in: .whitespaces) + "..."
    }

    // MARK: - CRUD

    static func loadAll(file: URL = defaultSchedulesFile) -> [CronJob] {
        lock.withLock { loadAllUnlocked(file: file) }
    }

    private static func loadAllUnlocked(file: URL) -> [CronJob] {
        guard let data = try? Data(contentsOf: file),
              let jobs = try? JSONDecoder().decode([CronJob].self, from: data) else {
            return []
        }
        return jobs
    }

    private static func saveAllUnlocked(_ jobs: [CronJob], file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(jobs)
        try data.write(to: file, options: .atomic)
    }

    @discardableResult
    static func add(
        schedule rawSchedule: String,
        prompt rawPrompt: String,
        name rawName: String? = nil,
        model: String? = nil,
        edition: String = "silver",
        dir: String? = nil,
        readOnly: Bool = true,
        tools: Bool = true,
        now: Date = Date(),
        file: URL = defaultSchedulesFile,
        syncOS: Bool = true
    ) throws -> CronJob {
        let prompt = rawPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            throw RunError("Prompt cannot be empty.")
        }
        let spec = try CronScheduleSpec.parse(rawSchedule, now: now)
        let cleanName = (rawName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? defaultName(for: prompt)
        let expandedDir = (dir?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : WorkspaceConfig.expandPath($0)
        }
        let nextDate = spec.nextFireDate(after: now)

        let job = CronJob(
            id: newJobID(),
            name: cleanName,
            schedule: spec.canonicalSchedule,
            scheduleSummary: spec.describe(),
            runAt: spec.oneShotDate?.timeIntervalSince1970,
            prompt: prompt,
            model: (model?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 },
            edition: edition.lowercased() == "standard" ? "standard" : "silver",
            dir: expandedDir,
            readOnly: readOnly,
            tools: tools,
            enabled: true,
            createdAt: now.timeIntervalSince1970,
            nextRunAt: nextDate?.timeIntervalSince1970,
            lastRunAt: nil,
            lastStatus: nil,
            lastSummary: nil,
            lastDurationMs: nil,
            lastTranscriptPath: nil,
            runCount: 0
        )

        let all = try lock.withLock {
            var list = loadAllUnlocked(file: file)
            list.append(job)
            try saveAllUnlocked(list, file: file)
            return list
        }
        if syncOS { CronOSScheduler.sync(jobs: all) }
        return job
    }

    static func find(idOrName query: String, file: URL = defaultSchedulesFile) -> CronJob? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        let jobs = loadAll(file: file)
        if let exact = jobs.first(where: { $0.id == needle }) { return exact }
        let lower = needle.lowercased()
        let prefixMatches = jobs.filter { $0.id.lowercased().hasPrefix(lower) }
        if prefixMatches.count == 1 { return prefixMatches[0] }
        if let byName = jobs.first(where: { $0.name.lowercased() == lower }) { return byName }
        return nil
    }

    @discardableResult
    static func update(
        id: String,
        file: URL = defaultSchedulesFile,
        syncOS: Bool = true,
        mutate: (inout CronJob) throws -> Void
    ) throws -> CronJob {
        let (updated, all): (CronJob, [CronJob]) = try lock.withLock {
            var list = loadAllUnlocked(file: file)
            guard let idx = list.firstIndex(where: { $0.id == id }) else {
                throw RunError("Schedule '\(id)' not found.")
            }
            try mutate(&list[idx])
            try saveAllUnlocked(list, file: file)
            return (list[idx], list)
        }
        if syncOS { CronOSScheduler.sync(jobs: all) }
        return updated
    }

    @discardableResult
    static func remove(
        idOrName query: String,
        file: URL = defaultSchedulesFile,
        cacheDir: URL = defaultCronCacheDirectory(),
        syncOS: Bool = true
    ) throws -> CronJob {
        guard let target = find(idOrName: query, file: file) else {
            throw RunError("Schedule '\(query)' not found.")
        }
        let all: [CronJob] = try lock.withLock {
            var list = loadAllUnlocked(file: file)
            list.removeAll { $0.id == target.id }
            try saveAllUnlocked(list, file: file)
            return list
        }
        clearActiveState(for: target.id, cacheDir: cacheDir)
        if syncOS { CronOSScheduler.sync(jobs: all) }
        return target
    }

    /// Returns enabled jobs whose `nextRunAt` is `<= now` and that are not currently running.
    static func dueJobs(
        at now: Date = Date(),
        file: URL = defaultSchedulesFile,
        cacheDir: URL = defaultCronCacheDirectory()
    ) -> [CronJob] {
        let nowTs = now.timeIntervalSince1970
        return loadAll(file: file).filter { job in
            guard job.enabled else { return false }
            guard let next = job.nextRunAt, next <= nowTs else { return false }
            if activeState(for: job.id, cacheDir: cacheDir) != nil { return false }
            return true
        }
    }

    // MARK: - Active Run State & History

    /// Atomically claims the active-run lock file for `state.jobId`, preventing simultaneous
    /// double execution between `da serve` and the OS scheduler (`da cron tick`).
    static func tryAcquireActiveState(_ state: CronActiveState, cacheDir: URL = defaultCronCacheDirectory()) -> Bool {
        let dir = activeDirectory(cacheDir: cacheDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = activeFile(for: state.jobId, cacheDir: cacheDir)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(state) else { return false }

        #if !os(Windows)
        for attempt in 0..<2 {
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, mode_t(0o600))
            if fd >= 0 {
                let written = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return true }
                    var offset = 0
                    while offset < raw.count {
                        let n = write(fd, base.advanced(by: offset), raw.count - offset)
                        if n <= 0 { return false }
                        offset += n
                    }
                    return true
                }
                _ = close(fd)
                if !written {
                    try? FileManager.default.removeItem(at: url)
                    return false
                }
                return true
            }
            if errno == EEXIST && attempt == 0 {
                // Reap stale marker if the previous holder is no longer alive, then retry once.
                if activeState(for: state.jobId, cacheDir: cacheDir) == nil {
                    continue
                }
            }
            return false
        }
        return false
        #else
        return lock.withLock {
            if activeState(for: state.jobId, cacheDir: cacheDir) != nil { return false }
            return (try? data.write(to: url, options: .atomic)) != nil
        }
        #endif
    }

    static func writeActiveState(_ state: CronActiveState, cacheDir: URL = defaultCronCacheDirectory()) {
        let dir = activeDirectory(cacheDir: cacheDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        if let data = try? enc.encode(state) {
            try? data.write(to: activeFile(for: state.jobId, cacheDir: cacheDir), options: .atomic)
        }
    }

    static func activeState(for jobId: String, cacheDir: URL = defaultCronCacheDirectory()) -> CronActiveState? {
        let path = activeFile(for: jobId, cacheDir: cacheDir)
        guard let data = try? Data(contentsOf: path),
              let state = try? JSONDecoder().decode(CronActiveState.self, from: data) else {
            return nil
        }
        if !DownloadState.isProcessAlive(Int(state.pid)) {
            try? FileManager.default.removeItem(at: path)
            return nil
        }
        return state
    }

    static func clearActiveState(for jobId: String, cacheDir: URL = defaultCronCacheDirectory()) {
        try? FileManager.default.removeItem(at: activeFile(for: jobId, cacheDir: cacheDir))
    }

    /// Guards cross-process SIGTERM cancellation against PID reuse by verifying the target
    /// process executable name looks like `da` or `desertant`.
    static func isDesertAntProcess(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        #if os(Windows)
        return false
        #else
        let psPaths = ["/bin/ps", "/usr/bin/ps"]
        guard let ps = psPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return true
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: ps)
        proc.arguments = ["-p", String(pid), "-o", "comm="]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0,
                  let raw = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                return false
            }
            let base = ((raw as NSString).lastPathComponent).lowercased()
            return base == "da" || base.contains("desertant")
        } catch {
            return false
        }
        #endif
    }

    static func appendRunRecord(_ record: CronRunRecord, cacheDir: URL = defaultCronCacheDirectory()) {
        let dir = runsDirectory(cacheDir: cacheDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = runLogFile(for: record.jobId, cacheDir: cacheDir)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var data = try? enc.encode(record) else { return }
        data.append(0x0A)
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil)
        }
        if let fh = try? FileHandle(forWritingTo: file) {
            defer { try? fh.close() }
            _ = try? fh.seekToEnd()
            try? fh.write(contentsOf: data)
        }
    }

    static func readRunHistory(
        for jobId: String,
        limit: Int = 20,
        cacheDir: URL = defaultCronCacheDirectory()
    ) -> [CronRunRecord] {
        let file = runLogFile(for: jobId, cacheDir: cacheDir)
        guard let data = try? Data(contentsOf: file),
              let text = String(data: data, encoding: .utf8) else {
            return []
        }
        let dec = JSONDecoder()
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        var records: [CronRunRecord] = []
        for line in lines.suffix(max(1, limit)) {
            if let rec = try? dec.decode(CronRunRecord.self, from: Data(line.utf8)) {
                records.append(rec)
            }
        }
        return records.reversed()
    }
}

/// Syncs a lightweight OS-native 1-minute ticker (`da cron tick`) so scheduled tasks keep firing
/// even when `da serve` is closed. Automatically uninstalls when 0 enabled jobs remain.
enum CronOSScheduler {
    static let macOSLabel = "com.desertant.cron"

    static var isDisabledByEnvironment: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["DESERTANT_NO_OS_CRON"] == "1" || env["DESERTANT_SCHEDULES_PATH"] != nil
    }

    static func sync(jobs: [CronJob]) {
        guard !isDisabledByEnvironment else { return }
        let hasEnabled = jobs.contains { $0.enabled }
        #if os(macOS)
        syncLaunchd(enable: hasEnabled)
        #elseif os(Linux)
        syncCrontab(enable: hasEnabled)
        #elseif os(Windows)
        syncWindowsTask(enable: hasEnabled)
        #endif
    }

    private static func executablePath() -> String {
        let home = userHomeDirectory()
        let preferred = [
            "\(home)/.local/bin/da",
            "/opt/homebrew/bin/da",
            "/usr/local/bin/da",
        ]
        for p in preferred where FileManager.default.isExecutableFile(atPath: p) {
            return p
        }
        return CommandLine.arguments.first ?? "da"
    }

    #if os(macOS)
    private static var plistURL: URL {
        URL(fileURLWithPath: userHomeDirectory(), isDirectory: true)
            .appendingPathComponent("Library/LaunchAgents/\(macOSLabel).plist")
    }

    private static func syncLaunchd(enable: Bool) {
        let url = plistURL
        let uid = getuid()
        let fm = FileManager.default
        if !enable {
            _ = runSimple("/bin/launchctl", ["bootout", "gui/\(uid)/\(macOSLabel)"])
            try? fm.removeItem(at: url)
            return
        }
        let daPath = executablePath()
        let logDir = CronStore.defaultCronCacheDirectory().path
        try? fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(macOSLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(xmlEscape(daPath))</string>
                <string>cron</string>
                <string>tick</string>
            </array>
            <key>StartInterval</key>
            <integer>60</integer>
            <key>RunAtLoad</key>
            <false/>
            <key>StandardOutPath</key>
            <string>\(xmlEscape(logDir))/launchd.log</string>
            <key>StandardErrorPath</key>
            <string>\(xmlEscape(logDir))/launchd.err</string>
            <key>EnvironmentVariables</key>
            <dict>
                <key>PATH</key>
                <string>\(xmlEscape(userHomeDirectory()))/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
            </dict>
        </dict>
        </plist>
        """
        let existing = (try? String(contentsOf: url, encoding: .utf8))
        if existing != plist {
            try? plist.write(to: url, atomically: true, encoding: .utf8)
            _ = runSimple("/bin/launchctl", ["bootout", "gui/\(uid)/\(macOSLabel)"])
            _ = runSimple("/bin/launchctl", ["bootstrap", "gui/\(uid)", url.path])
        }
    }

    private static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
    #endif

    #if os(Linux)
    private static func syncCrontab(enable: Bool) {
        let marker = "# desertant-cron"
        let current = runSimpleOutput("/usr/bin/crontab", ["-l"]) ?? ""
        var lines = current
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
            .filter { !$0.contains(marker) }
        while lines.last?.isEmpty == true { lines.removeLast() }
        if enable {
            let daPath = executablePath()
            let quoted = "'" + daPath.replacingOccurrences(of: "'", with: "'\\''") + "'"
            lines.append("* * * * * \(quoted) cron tick >/dev/null 2>&1 \(marker)")
        }
        let next = lines.isEmpty ? "" : (lines.joined(separator: "\n") + "\n")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/crontab")
        proc.arguments = ["-"]
        let pipe = Pipe()
        proc.standardInput = pipe
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        if (try? proc.run()) != nil {
            try? pipe.fileHandleForWriting.write(contentsOf: Data(next.utf8))
            try? pipe.fileHandleForWriting.close()
            proc.waitUntilExit()
        }
    }

    private static func runSimpleOutput(_ path: String, _ args: [String]) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        do {
            try proc.run()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return proc.terminationStatus == 0 ? String(data: data, encoding: .utf8) : nil
        } catch {
            return nil
        }
    }
    #endif

    #if os(Windows)
    private static func syncWindowsTask(enable: Bool) {
        if !enable {
            _ = runSimple("C:\\Windows\\System32\\schtasks.exe", ["/Delete", "/TN", "DesertAntCron", "/F"])
            return
        }
        let daPath = executablePath()
        _ = runSimple("C:\\Windows\\System32\\schtasks.exe", [
            "/Create", "/SC", "MINUTE", "/MO", "1",
            "/TN", "DesertAntCron",
            "/TR", "\"\(daPath)\" cron tick",
            "/F",
        ])
    }
    #endif

    @discardableResult
    private static func runSimple(_ path: String, _ args: [String]) -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: path) else { return 127 }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus
        } catch {
            return 127
        }
    }
}
