import ArgumentParser
import Foundation

struct Skills: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "skills",
        abstract: "Install Desert Ant skills for Claude Code, Codex, or Pi.",
        discussion: "Writes into the current project. --global writes where the agent looks for every project. Run again after an update to refresh."
    )

    enum Agent: String, CaseIterable, ExpressibleByArgument, Encodable {
        case claude, codex, pi

        var displayName: String {
            switch self {
            case .claude: "Claude Code"
            case .codex: "Codex"
            case .pi: "Pi"
            }
        }

        var isPresent: Bool {
            let home = NSHomeDirectory()
            switch self {
            case .claude: return Skills.onPath("claude") || FileManager.default.fileExists(atPath: home + "/.claude")
            case .codex: return Skills.onPath("codex") || FileManager.default.fileExists(atPath: home + "/.codex")
            case .pi: return Skills.onPath("pi") || FileManager.default.fileExists(atPath: home + "/.pi")
            }
        }

        func destination(global: Bool) -> String {
            let root = global ? NSHomeDirectory() : FileManager.default.currentDirectoryPath
            switch self {
            case .claude: return root + "/.claude/skills/desertant/SKILL.md"
            case .pi: return global ? root + "/.pi/agent/skills/desertant/SKILL.md" : root + "/.pi/skills/desertant/SKILL.md"
            case .codex: return root + (global ? "/.codex/AGENTS.md" : "/AGENTS.md")
            }
        }
    }

    @Argument(help: "claude, codex, or pi. Omit for every agent found on this machine.")
    var agent: Agent?

    @Flag(name: .long, help: "Write where the agent looks for every project, not this one.")
    var global = false

    @Flag(name: .long, help: "Also register the local `da mcp` server in .mcp.json (or ~/.claude.json with --global).")
    var mcp = false

    @OptionGroup var options: GlobalOptions

    struct Written: Encodable {
        let agent: String
        let path: String
        let action: String
    }

    static func onPath(_ name: String) -> Bool { SearchPath.find(name) != nil }

    static let markerStart = "<!-- desertant start -->"
    static let markerEnd = "<!-- desertant end -->"

    static func withSection(_ text: String, body: String) -> String {
        let section = "\(markerStart)\n\(body.trimmingCharacters(in: .newlines))\n\(markerEnd)\n"
        if let start = text.range(of: markerStart), let end = text.range(of: markerEnd) {
            return text.replacingCharacters(in: start.lowerBound..<end.upperBound, with: section.trimmingCharacters(in: .newlines))
        }
        let base = text.isEmpty ? "" : text.trimmingCharacters(in: .newlines) + "\n\n"
        return base + section
    }

    /// Removes the marked desertant section from a shared file (such as `AGENTS.md`).
    /// Returns `nil` if no desertant section is present, `""` if the file would become empty,
    /// or the remaining user content with tidy newlines.
    static func removingSection(from text: String) -> String? {
        guard let start = text.range(of: markerStart),
              let end = text.range(of: markerEnd),
              start.lowerBound < end.upperBound else {
            return nil
        }
        let before = String(text[..<start.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        let after = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        switch (before.isEmpty, after.isEmpty) {
        case (true, true): return ""
        case (false, true): return before + "\n"
        case (true, false): return after + "\n"
        case (false, false): return before + "\n\n" + after + "\n"
        }
    }

    static func install(agent: Agent?, global: Bool, out: Output) throws {
        let targets = agent.map { [$0] } ?? Agent.allCases.filter(\.isPresent)
        guard !targets.isEmpty else {
            throw RunError("no coding agent found on this machine. Name one: \(Invocation.name) skills claude, codex, or pi.")
        }
        func page(_ name: String) throws -> String {
            guard let doc = Embedded.docs.first(where: { $0.name == name }) else {
                throw RunError("the \(name) page is missing from this build.")
            }
            return doc.markdown
        }
        var results: [Written] = []

        for target in targets {
            let path = target.destination(global: global)
            let existing = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
            let content: String
            switch target {
            case .claude, .pi: content = try page("skill")
            case .codex: content = Self.withSection(existing, body: try page("codex"))
            }
            let action: String
            if existing == content {
                action = "current"
            } else {
                try FileManager.default.createDirectory(
                    atPath: (path as NSString).deletingLastPathComponent,
                    withIntermediateDirectories: true
                )
                try content.write(toFile: path, atomically: true, encoding: .utf8)
                action = existing.isEmpty ? "written" : "updated"
            }
            results.append(Written(agent: target.rawValue, path: path, action: action))
        }

        if out.isJSON {
            out.emit(results)
            return
        }
        let p = out.palette
        for r in results {
            out.line("\(p.accent(r.action.padding(toLength: 8, withPad: " ", startingAt: 0)))\(p.model(r.agent))  \(p.dim(r.path))")
        }
    }

    @discardableResult
    static func registerMCPServer(global: Bool, customPath: String? = nil) throws -> String {
        let path = customPath ?? (global
            ? (NSHomeDirectory() as NSString).appendingPathComponent(".claude.json")
            : (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(".mcp.json"))
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        var root: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: path),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            root = obj
        }
        var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
        servers["desert-ant"] = [
            "command": Invocation.name,
            "args": ["mcp"],
        ]
        root["mcpServers"] = servers
        let outData = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try outData.write(to: url, options: .atomic)
        return path
    }

    func run() throws {
        let out = Output(options: options)
        try Self.install(agent: agent, global: global, out: out)
        if mcp {
            let mcpPath = try Self.registerMCPServer(global: global)
            if !out.isJSON && !out.options.quiet {
                out.line("\(out.palette.accent("mcp".padding(toLength: 8, withPad: " ", startingAt: 0)))\(out.palette.model("desert-ant"))  \(out.palette.dim(mcpPath))")
            }
        }
    }
}
