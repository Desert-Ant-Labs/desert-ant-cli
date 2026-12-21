import ArgumentParser
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Manage recurring and one-shot local scheduled agent tasks (`da cron`).
struct CronCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cron",
        abstract: "Schedule recurring or one-shot local tasks on device.",
        discussion: """
        Schedule local language-model tasks that run on your machine via launchd (macOS),
        crontab (Linux), Task Scheduler (Windows), or directly on a running `da serve` server.

        Examples:
          da cron add "daily at 09:00" "Summarize git commits from the last 24 hours" --dir .
          da cron add "every 30m" "Check workspace notes for open TODOs" --name "TODO check"
          da cron add "in 15m" "Review README.md opening for clarity" --dir .
          da cron list
          da cron run job_a1b2c3
          da cron cancel job_a1b2c3
          da cron rm job_a1b2c3
        """,
        subcommands: [
            List.self,
            Add.self,
            Run.self,
            Pause.self,
            Resume.self,
            Cancel.self,
            Remove.self,
            Logs.self,
            Tick.self,
        ],
        defaultSubcommand: List.self
    )

    // MARK: - List

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List all scheduled local tasks."
        )

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            let p = out.palette
            let jobs = CronStore.loadAll()

            if out.options.json {
                struct Item: Encodable {
                    let job: CronJob
                    let running: Bool
                    let activePid: Int32?
                    let nextIn: String
                }
                let payload = jobs.map { j -> Item in
                    let active = CronStore.activeState(for: j.id)
                    let nextDate = j.nextRunAt.map { Date(timeIntervalSince1970: $0) }
                    return Item(
                        job: j,
                        running: active != nil,
                        activePid: active?.pid,
                        nextIn: j.enabled ? CronScheduleSpec.formatRelative(until: nextDate) : "paused"
                    )
                }
                out.emit(payload)
                return
            }

            if jobs.isEmpty {
                Terminal.writeError("  \(p.dim("No scheduled tasks yet."))\n")
                Terminal.writeError("  \(p.faint("Try: \(Invocation.name) cron add \"daily at 09:00\" \"Summarize recent git changes\" --dir ."))\n\n")
                return
            }

            Terminal.writeError("\n")
            for job in jobs {
                let active = CronStore.activeState(for: job.id)
                let dot: String = {
                    if active != nil { return p.model("●") }
                    if !job.enabled { return p.faint("○") }
                    if job.lastStatus == "error" { return p.err("●") }
                    return p.ok("●")
                }()
                let nextLabel: String = {
                    if active != nil { return "running now" }
                    if !job.enabled { return "paused" }
                    return CronScheduleSpec.formatRelative(until: job.nextRunAt.map { Date(timeIntervalSince1970: $0) })
                }()
                let mode = job.readOnly ? "ro" : "rw"
                let dirTag = job.dir.map { " · \((($0 as NSString).lastPathComponent)) (\(mode))" } ?? ""
                Terminal.writeError("  \(dot) \(p.model(job.id))  \(p.ink(job.name))  \(p.faint("· \(job.scheduleSummary) · \(nextLabel)\(dirTag)"))\n")
                if let summary = job.lastSummary, !summary.isEmpty {
                    let clipped = summary.count > 96 ? String(summary.prefix(93)) + "..." : summary
                    Terminal.writeError("    \(p.dim(clipped))\n")
                }
            }
            Terminal.writeError("\n")
        }
    }

    // MARK: - Add

    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "add",
            abstract: "Create a recurring or one-shot scheduled local task."
        )

        @Argument(help: "Cron expression or shorthand (e.g. \"every 30m\", \"daily at 09:00\", \"weekdays at 09:00\", \"in 15m\", or \"0 9 * * 1-5\").")
        var schedule: String

        @Argument(help: "Prompt to run on schedule.")
        var prompt: String

        @Option(name: .shortAndLong, help: "Optional short title for this task.")
        var name: String?

        @Option(name: .shortAndLong, help: "Language model id (defaults to your local cached model).")
        var model: String?

        @Option(name: .long, help: "Edition: silver (default) or standard.")
        var edition: String = "silver"

        @Option(name: .long, help: "Working folder path for this task.")
        var dir: String?

        @Flag(name: .long, help: "Allow file edits during scheduled runs (default is read-only for safety).")
        var writable = false

        @Flag(name: .long, help: "Disable specialist tools during scheduled runs.")
        var noTools = false

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            let p = out.palette
            let effectiveDir: String? = {
                if let d = dir, !d.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return d
                }
                return WorkspaceConfig.load()?.path
            }()
            let job = try CronStore.add(
                schedule: schedule,
                prompt: prompt,
                name: name,
                model: model,
                edition: edition,
                dir: effectiveDir,
                readOnly: !writable,
                tools: !noTools
            )
            if out.options.json {
                out.emit(job)
                return
            }
            let nextIn = CronScheduleSpec.formatRelative(until: job.nextRunAt.map { Date(timeIntervalSince1970: $0) })
            Terminal.writeError("  \(p.ok("✓")) Scheduled \(p.model(job.id)) \(p.ink(job.name)) \(p.dim("(\(job.scheduleSummary), next \(nextIn))"))\n")
            Terminal.writeError("  \(p.faint("Run now: \(Invocation.name) cron run \(job.id)  ·  Cancel: \(Invocation.name) cron cancel \(job.id)  ·  Remove: \(Invocation.name) cron rm \(job.id)"))\n\n")
        }
    }

    // MARK: - Run

    struct Run: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run a scheduled task immediately."
        )

        @Argument(help: "Schedule id or name.")
        var target: String

        @Option(name: .long, help: "Optional running `da serve` URL to reuse.")
        var server: String?

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            let p = out.palette
            guard let job = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found. Run `\(Invocation.name) cron list` to see saved schedules.")
            }
            if !out.options.json && !out.options.quiet {
                Terminal.writeError("  \(p.dim("Running \(job.id) (\(job.name))..."))\n")
            }
            let record = try await CronCommand.withCancelSignals {
                try await CronRunner.runJob(
                    job,
                    preferredServerURL: server,
                    source: "cli"
                ) { delta in
                    if !out.options.json && !out.options.quiet {
                        LLMRun.writeStdout(delta)
                    }
                }
            }
            if out.options.json {
                out.emit(record)
                return
            }
            if !out.options.quiet {
                if !record.output.isEmpty && !record.output.hasSuffix("\n") {
                    LLMRun.writeStdout("\n")
                }
                let statusBadge = record.status == "ok" ? p.ok("✓") : (record.status == "cancelled" ? p.warn("■") : p.err("✗"))
                let secs = String(format: "%.1fs", record.durationMs / 1000.0)
                Terminal.writeError("\n  \(statusBadge) \(p.dim("Finished (\(record.status)) in \(secs)."))\n")
                if let tp = record.transcriptPath {
                    Terminal.writeError("  \(p.faint("Transcript: \(tp)"))\n")
                }
                Terminal.writeError("\n")
            }
        }
    }

    // MARK: - Pause / Resume

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "pause", abstract: "Pause a scheduled task.")
        @Argument(help: "Schedule id or name.") var target: String
        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            guard let found = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found.")
            }
            let updated = try CronStore.update(id: found.id) { j in
                j.enabled = false
                j.nextRunAt = nil
            }
            if out.options.json { out.emit(updated); return }
            Terminal.writeError("  \(out.palette.ok("✓")) \(out.palette.dim("Paused \(updated.id) (\(updated.name))."))\n\n")
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(commandName: "resume", abstract: "Resume a paused scheduled task.")
        @Argument(help: "Schedule id or name.") var target: String
        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            guard let found = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found.")
            }
            let updated = try CronStore.update(id: found.id) { j in
                j.enabled = true
                j.nextRunAt = j.recomputedNextRunAt(after: Date())
            }
            if out.options.json { out.emit(updated); return }
            let nextIn = CronScheduleSpec.formatRelative(until: updated.nextRunAt.map { Date(timeIntervalSince1970: $0) })
            Terminal.writeError("  \(out.palette.ok("✓")) \(out.palette.dim("Resumed \(updated.id) (\(updated.name), next \(nextIn))."))\n\n")
        }
    }

    // MARK: - Cancel

    struct Cancel: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "cancel",
            abstract: "Cancel a running task immediately, or pause/remove it."
        )

        @Argument(help: "Schedule id or name.")
        var target: String

        @Flag(name: .long, help: "Also remove the schedule after cancelling.")
        var remove = false

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            guard let found = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found.")
            }
            let stoppedRun = CronRunner.cancel(jobId: found.id)
            if remove {
                _ = try CronStore.remove(idOrName: found.id)
            } else if !stoppedRun {
                _ = try CronStore.update(id: found.id) { j in
                    j.enabled = false
                    j.nextRunAt = nil
                }
            }
            if out.options.json {
                struct Resp: Encodable { let id: String; let cancelledRun: Bool; let removed: Bool }
                out.emit(Resp(id: found.id, cancelledRun: stoppedRun, removed: remove))
                return
            }
            let p = out.palette
            if stoppedRun {
                Terminal.writeError("  \(p.ok("✓")) \(p.dim("Cancelled active run for \(found.id)\(remove ? " and removed schedule" : "")."))\n\n")
            } else if remove {
                Terminal.writeError("  \(p.ok("✓")) \(p.dim("Removed schedule \(found.id) (\(found.name))."))\n\n")
            } else {
                Terminal.writeError("  \(p.ok("✓")) \(p.dim("Paused \(found.id) (\(found.name)) (no active run in flight)."))\n\n")
            }
        }
    }

    // MARK: - Remove

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rm",
            abstract: "Delete a scheduled task.",
            aliases: ["remove", "delete"]
        )

        @Argument(help: "Schedule id or name.")
        var target: String

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            guard let found = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found.")
            }
            _ = CronRunner.cancel(jobId: found.id)
            let removed = try CronStore.remove(idOrName: found.id)
            if out.options.json {
                out.emit(removed)
                return
            }
            Terminal.writeError("  \(out.palette.ok("✓")) \(out.palette.dim("Removed \(removed.id) (\(removed.name))."))\n\n")
        }
    }

    // MARK: - Logs

    struct Logs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "logs",
            abstract: "Show recent run history for a scheduled task."
        )

        @Argument(help: "Schedule id or name.")
        var target: String

        @Option(name: .shortAndLong, help: "Maximum runs to show (default 10).")
        var limit: Int = 10

        @OptionGroup var options: GlobalOptions

        func run() async throws {
            let out = Output(options: options)
            let p = out.palette
            guard let found = CronStore.find(idOrName: target) else {
                throw RunError("Schedule '\(target)' not found.")
            }
            let history = CronStore.readRunHistory(for: found.id, limit: max(1, min(100, limit)))
            if out.options.json {
                out.emit(history)
                return
            }
            if history.isEmpty {
                Terminal.writeError("  \(p.dim("No runs recorded for \(found.id) yet."))\n\n")
                return
            }
            let fmt = DateFormatter()
            fmt.dateFormat = "yyyy-MM-dd HH:mm:ss"
            Terminal.writeError("\n")
            for rec in history {
                let badge = rec.status == "ok" ? p.ok("✓") : (rec.status == "cancelled" ? p.warn("■") : p.err("✗"))
                let when = fmt.string(from: Date(timeIntervalSince1970: rec.startedAt))
                let secs = String(format: "%.1fs", rec.durationMs / 1000.0)
                Terminal.writeError("  \(badge) \(p.faint(when))  \(p.dim("\(rec.status) · \(secs)"))\n")
                Terminal.writeError("    \(p.ink(rec.summary))\n")
                if let tp = rec.transcriptPath {
                    Terminal.writeError("    \(p.faint("Transcript: \(tp)"))\n")
                }
            }
            Terminal.writeError("\n")
        }
    }

    // MARK: - Tick (Invoked by launchd / crontab / schtasks)

    struct Tick: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "tick",
            abstract: "Check for due scheduled tasks and run them (invoked by the OS scheduler).",
            shouldDisplay: false
        )

        func run() async throws {
            await CronCommand.withCancelSignals {
                _ = await CronRunner.runDueJobs(source: "os-cron")
            }
        }
    }

    /// Traps SIGTERM and SIGINT during `da cron run` / `da cron tick` so `da cron cancel`
    /// stops generation cleanly, writes `"cancelled"` to run history and the JSONL transcript,
    /// and clears the active marker instead of terminating mid-turn.
    static func withCancelSignals<T>(_ body: () async throws -> T) async rethrows -> T {
        #if !os(Windows)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        let q = DispatchQueue(label: "com.desertant.cron.signals")
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: q)
        let intr = DispatchSource.makeSignalSource(signal: SIGINT, queue: q)
        term.setEventHandler { CronActiveRegistry.shared.cancelAll() }
        intr.setEventHandler { CronActiveRegistry.shared.cancelAll() }
        term.resume()
        intr.resume()
        defer {
            term.cancel()
            intr.cancel()
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
        }
        #endif
        return try await body()
    }
}
