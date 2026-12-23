import ArgumentParser
import Foundation

struct Sessions: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sessions",
        abstract: "List saved chat sessions.",
        subcommands: [List.self],
        defaultSubcommand: List.self
    )

    struct Row: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let folder: String?
        let model: String
        let edition: String
        let lastActivity: String
        let turns: Int
        let filePath: String
        let openPid: Int32?
    }

    static func buildRows(
        sessionsDirectory: String = ChatSessionStore.defaultDirectory(),
        statusDirectory: String = ChatStatusFile.defaultDirectory(),
        folderFilter: String? = nil,
        limit: Int? = nil,
        includeEmpty: Bool = false
    ) -> [Row] {
        let loaded = ChatSessionStore.listLoaded(
            directory: sessionsDirectory,
            limit: limit,
            includeEmpty: includeEmpty,
            folderFilter: folderFilter
        )
        let statusHolders = ChatSessionLock.activeStatusHolders(statusDirectory: statusDirectory)
        return loaded.map { session in
            let canonical = URL(fileURLWithPath: session.filePath).resolvingSymlinksInPath().standardizedFileURL.path
            #if os(macOS) || os(Windows)
            let pathKey = canonical.lowercased()
            #else
            let pathKey = canonical
            #endif
            let openPid: Int32? = statusHolders.bySessionId[session.id]
                ?? statusHolders.byTranscriptPath[pathKey]
                ?? (session.isLegacyJSON ? nil : ChatSessionLock.probeLockHolder(forTranscriptPath: session.filePath))
            let lastActivity = ChatTranscript.formatISO8601(Date(timeIntervalSince1970: session.updatedAt))
            return Row(
                id: session.id,
                title: session.displayTitle,
                folder: session.workspace ?? session.cwd,
                model: session.modelID,
                edition: session.edition,
                lastActivity: lastActivity,
                turns: session.turns.count,
                filePath: session.filePath,
                openPid: openPid
            )
        }
    }

    /// Formats a timestamp into concise human relative time (`just now`, `4m ago`, `2h ago`,
    /// `yesterday`, `5d ago`, or `Dec 19`) for terminal tables and pickers.
    static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let delta = Int(now.timeIntervalSince(date))
        if delta < 45 { return "just now" }
        if delta < 3600 { return "\(max(1, delta / 60))m ago" }
        if delta < 86_400 { return "\(delta / 3600)h ago" }
        let days = delta / 86_400
        if days == 1 { return "yesterday" }
        if days < 14 { return "\(days)d ago" }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = Calendar.current.isDate(date, equalTo: now, toGranularity: .year)
            ? "MMM d"
            : "MMM d, yyyy"
        return fmt.string(from: date)
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "list",
            abstract: "List saved chat sessions with title, folder, model, turns, and open PID.",
            aliases: ["ls"]
        )

        @Option(name: .long, help: "Filter sessions to a specific working folder.")
        var dir: String?

        @Option(name: .long, help: "Maximum number of sessions to show.")
        var limit: Int?

        @Flag(name: .long, help: "Include empty sessions with zero completed turns.")
        var all = false

        @OptionGroup var options: GlobalOptions

        func run() throws {
            let out = Output(options: options)
            let expandedDir = dir.map { WorkspaceConfig.expandPath($0) }
            let rows = Sessions.buildRows(
                folderFilter: expandedDir,
                limit: limit,
                includeEmpty: all
            )

            if out.isJSON {
                out.emit(rows)
                return
            }

            let p = out.palette
            guard !rows.isEmpty else {
                out.line(p.dim("No saved chat sessions yet."))
                return
            }

            let termWidth = min(Terminal.columns, 120)
            let idCol = max(12, min(16, rows.map(\.id.count).max() ?? 12))
            let modelCol = max(12, min(20, rows.map(\.model.count).max() ?? 12))
            let turnsCol = 5
            let statusCol = 14
            let titleBudget = max(20, termWidth - idCol - modelCol - turnsCol - statusCol - 10)
            let now = Date()

            let header = [
                Self.padRight("ID", to: idCol),
                Self.padRight("TITLE", to: titleBudget),
                Self.padRight("MODEL", to: modelCol),
                Self.padLeft("TURNS", to: turnsCol),
                Self.padRight("UPDATED", to: statusCol),
            ].joined(separator: "  ")
            out.line()
            out.line(p.faint(header))
            out.line(p.rule(min(termWidth, 108)))

            for row in rows {
                let idText = Self.padRight(Self.truncate(row.id, to: idCol), to: idCol)
                let titleText = Self.padRight(Self.truncate(row.title, to: titleBudget), to: titleBudget)
                let modelText = Self.padRight(Self.truncate(row.model, to: modelCol), to: modelCol)
                let turnsText = Self.padLeft("\(row.turns)", to: turnsCol)
                let relTime = ChatTranscript.parseISO8601(row.lastActivity).map {
                    Sessions.relativeTime(from: $0, now: now)
                } ?? row.lastActivity
                let statusText: String
                if let pid = row.openPid {
                    statusText = p.warn(Self.padRight("● open (\(pid))", to: statusCol))
                } else {
                    statusText = p.dim(Self.padRight(relTime, to: statusCol))
                }
                out.line([
                    p.model(idText),
                    p.ink(titleText),
                    p.dim(modelText),
                    p.dim(turnsText),
                    statusText,
                ].joined(separator: "  "))
                if let folder = row.folder, !folder.isEmpty {
                    let shortFolder = CacheLocation.displayPath(folder)
                    out.line("  \(p.faint(shortFolder))")
                }
            }
            out.line(p.rule(min(termWidth, 108)))
            let me = Invocation.name
            out.line(p.faint("Resume: \(me) chat --resume <id>  ·  Copy: \(me) chat --resume <id> --fork"))
            out.line()
        }

        private static func padRight(_ text: String, to width: Int) -> String {
            text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
        }

        private static func padLeft(_ text: String, to width: Int) -> String {
            text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
        }

        private static func truncate(_ text: String, to width: Int) -> String {
            guard width > 1, text.count > width else { return text }
            return String(text.prefix(width - 1)) + "…"
        }
    }
}
