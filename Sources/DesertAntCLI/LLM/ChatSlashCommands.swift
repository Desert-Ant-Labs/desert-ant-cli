import Foundation

/// Single source of truth for `da chat` slash commands and CLI capabilities.
/// Powers `/help`, composer `/` autocomplete, `da chat --list-commands --json`,
/// and `da chat --capabilities --json`.
enum ChatSlashCommands {
    struct Command: Encodable, Equatable, Sendable {
        let name: String
        let arguments: String?
        let description: String
        let aliases: [String]?
        let category: String
    }

    /// Sorted integration capability identifiers advertised across `status/<pid>.json`,
    /// `da chat --list-commands --json`, and `da chat --capabilities --json`.
    static let integrationCapabilities: [String] = [
        "background-check",
        "content-anchored-locks",
        "context-noop-skip",
        "direct-locks-write",
        "direct-permissions-write",
        "embedded-scout",
        "live-file-watch",
        "paths-discovery",
        "queue-recall",
        "status-locks",
        "transcript-mentions",
        "undo-restores-files",
    ]

    struct CommandsPayload: Encodable, Equatable, Sendable {
        let schemaVersion: Int
        let cliVersion: String
        let capabilities: [String]
        let commands: [Command]
        let skills: [SkillRegistry.SkillSummary]

        init(
            commands: [Command],
            skills: [SkillRegistry.SkillSummary] = SkillRegistry.summaries(for: SkillRegistry.builtIn),
            schemaVersion: Int = 1,
            cliVersion: String = Version.cli,
            capabilities: [String] = ChatSlashCommands.integrationCapabilities
        ) {
            self.schemaVersion = schemaVersion
            self.cliVersion = cliVersion
            self.capabilities = capabilities
            self.commands = commands
            self.skills = skills
        }
    }

    struct ApprovalCapabilities: Encodable, Equatable, Sendable {
        let promptPrefix: String
        let singleKey: Bool
        let keys: [String]
    }

    struct ScreenCapabilities: Encodable, Equatable, Sendable {
        let workingPrefix: String
        let workingMarker: String
        let narrowStatusLine: Bool
    }

    struct FeatureFlags: Encodable, Equatable, Sendable {
        let liveTranscript: Bool
        let liveText: Bool
        let imagePathAttachments: Bool
        let resumeById: Bool
        let sessionNaming: Bool
        let singleKeyApprovals: Bool
        let escStop: Bool
        let queuedInput: Bool
        let sharedServer: Bool
        let serverAutoDiscovery: Bool
        let noStartQuestions: Bool
        let autoCompaction: Bool
        let cron: Bool
        let statusFile: Bool
        let autoEdit: Bool
        let projectAllowList: Bool
        let webAlwaysAllow: Bool
        let workspaceRun: Bool
        let protectedPaths: Bool
        let planMode: Bool
        let atMentions: Bool
        let skills: Bool
        let embeddedScout: Bool
    }

    struct CapabilitiesPayload: Encodable, Equatable, Sendable {
        let schemaVersion: Int
        let cliVersion: String
        let capabilities: [String]
        let transcriptVersion: Int
        let transcriptDirectory: String
        let transcriptPathPattern: String
        let serverRegistryDirectory: String
        let statusDirectory: String
        let statusSchemaVersion: Int
        let recordTypes: [String]
        let flags: [String]
        let approval: ApprovalCapabilities
        let screen: ScreenCapabilities
        let features: FeatureFlags
    }

    static let all: [Command] = [
        Command(name: "/model", arguments: "[model[:silver|standard]]", description: "Switch language model or pick interactively", aliases: nil, category: "model"),
        Command(name: "/edition", arguments: "[silver|standard]", description: "Switch between Silver (faster) and Standard (4-bit)", aliases: nil, category: "model"),
        Command(name: "/context", arguments: "[auto|32k|128k|1m|max]", description: "Inspect or change the active context window", aliases: ["/ctx"], category: "model"),
        Command(name: "/new", arguments: "[title]", description: "Start a fresh chat in a new transcript file", aliases: nil, category: "session"),
        Command(name: "/rename", arguments: "<title>", description: "Set or update the title for this chat session", aliases: ["/name"], category: "session"),
        Command(name: "/sessions", arguments: "[id|n]", description: "List saved chats or reopen one by number or id", aliases: nil, category: "session"),
        Command(name: "/compact", arguments: "[--fast | focus]", description: "Fold older turns into a compact ledger or focused summary", aliases: nil, category: "session"),
        Command(name: "/clear", arguments: nil, description: "Reset conversation, context, and start a new transcript", aliases: nil, category: "session"),
        Command(name: "/tools", arguments: "[on|off]", description: "Toggle local Desert Ant specialist tools", aliases: nil, category: "tools"),
        Command(name: "/web", arguments: "[on|off|always|ask|status|login|key|logout]", description: "Toggle web search & fetch, approvals, or Tavily sign-in", aliases: nil, category: "tools"),
        Command(name: "/mode", arguments: "[plan|ask|auto-edit]", description: "Switch between Plan first, Ask before editing, and Auto-edit (Shift+Tab)", aliases: ["/plan"], category: "workspace"),
        Command(name: "/auto-edit", arguments: "[on|off|save]", description: "Auto-approve unlocked edits and safe build/test commands (locked lines and Git still ask)", aliases: ["/autoedit"], category: "workspace"),
        Command(name: "/check", arguments: "[on|off]", description: "Turn the check after answers on or off", aliases: nil, category: "workspace"),
        Command(name: "/scout", arguments: "[on|off|status]", description: "Turn Desert Ant Scout on or off, or show its status", aliases: nil, category: "workspace"),
        Command(name: "/allow", arguments: "[list|add <pattern>|rm <n|pattern>|clear]", description: "Manage project allowlist rules and approval settings", aliases: ["/permissions"], category: "workspace"),
        Command(name: "/protect", arguments: "[list|add <pattern>|rm <n|pattern>|clear]", description: "Manage files and folders that always ask for confirmation", aliases: ["/warn-list"], category: "workspace"),
        Command(name: "/dir", arguments: "[path|pick|off]", description: "Pick, connect, or detach the local working folder", aliases: nil, category: "workspace"),
        Command(name: "/file", arguments: "[path|pick|clear]", description: "Pick or attach local files and images to the next message", aliases: ["/attach"], category: "workspace"),
        Command(name: "/diff", arguments: "[path|git]", description: "Show recent edits or Git diff in the working folder", aliases: nil, category: "workspace"),
        Command(name: "/git", arguments: "[status|diff|log|branch|stash]", description: "Inspect Git status, diff, log, branches, or stashes", aliases: nil, category: "workspace"),
        Command(name: "/cron", arguments: "[list|add|run|pause|resume|cancel|rm|logs]", description: "Schedule, run, or cancel recurring local tasks", aliases: ["/schedule"], category: "workspace"),
        Command(name: "/history", arguments: "[path]", description: "List saved on-disk backups for workspace edits", aliases: nil, category: "workspace"),
        Command(name: "/revert", arguments: "[path]", description: "Undo the most recent file edit", aliases: nil, category: "workspace"),
        Command(name: "/restore", arguments: "<snapshot-id> [before|after]", description: "Restore a file from a saved backup snapshot", aliases: nil, category: "workspace"),
        Command(name: "/lock", arguments: "<file> <line|start-end|heading>", description: "Lock lines or a heading against silent edits", aliases: nil, category: "workspace"),
        Command(name: "/unlock", arguments: "<file> [line|start-end|all]", description: "Remove line locks in a file", aliases: nil, category: "workspace"),
        Command(name: "/locks", arguments: "[file]", description: "List active line locks in the working folder", aliases: nil, category: "workspace"),
        Command(name: "/agents", arguments: "[init|edit]", description: "View, create, or edit workspace AGENTS.md instructions", aliases: nil, category: "workspace"),
        Command(name: "/skills", arguments: "[list|new <name> <prompt>|rm <name>]", description: "List, create, or run reusable writing and coding slash skills", aliases: ["/commands"], category: "workspace"),
        Command(name: "/think", arguments: "[on|off]", description: "Toggle reasoning display", aliases: nil, category: "model"),
        Command(name: "/temp", arguments: "[0.0..2.0]", description: "Inspect or set sampling temperature", aliases: nil, category: "model"),
        Command(name: "/max-tokens", arguments: "[n|auto]", description: "Set per-reply token limit or auto (uncapped)", aliases: nil, category: "model"),
        Command(name: "/system", arguments: "[prompt|clear]", description: "Inspect, update, or clear the system prompt", aliases: nil, category: "session"),
        Command(name: "/retry", arguments: nil, description: "Regenerate the last reply without changing files on disk", aliases: ["/regen"], category: "editing"),
        Command(name: "/undo", arguments: nil, description: "Remove the last turn and restore files da wrote in it", aliases: nil, category: "editing"),
        Command(name: "/copy", arguments: "[code]", description: "Copy the last reply or fenced code block to clipboard", aliases: nil, category: "editing"),
        Command(name: "/save", arguments: "[path.md]", description: "Export the conversation to a Markdown file", aliases: nil, category: "session"),
        Command(name: "/stats", arguments: nil, description: "Show speed, token usage, context, and memory stats", aliases: nil, category: "session"),
        Command(name: "/bench", arguments: nil, description: "Benchmark the currently loaded model", aliases: nil, category: "model"),
        Command(name: "/code", arguments: "[swift|kotlin|js]", description: "Print copy-paste SDK snippets for the active model", aliases: nil, category: "session"),
        Command(name: "/help", arguments: nil, description: "Show all slash commands", aliases: nil, category: "session"),
        Command(name: "/exit", arguments: nil, description: "Leave chat", aliases: ["/quit"], category: "session"),
    ]

    static func composerItems(skills: [SkillRegistry.Skill]) -> [(name: String, hint: String)] {
        let base = all.map { ($0.name, $0.description) }
        let skillItems = skills.map { ($0.slashName, $0.description) }
        return base + skillItems
    }

    static func composerItems(workspace: WorkspaceScope? = nil) -> [(name: String, hint: String)] {
        composerItems(skills: SkillRegistry.loadAll(workspace: workspace))
    }

    static func capabilities(
        sessionsDirectory: String = ChatTranscript.defaultSessionsDirectory(),
        serverRegistryDirectory: String = ServeDiscovery.defaultRegistryDirectory(),
        statusDirectory: String = ChatStatusFile.defaultDirectory()
    ) -> CapabilitiesPayload {
        CapabilitiesPayload(
            schemaVersion: 1,
            cliVersion: Version.cli,
            capabilities: integrationCapabilities,
            transcriptVersion: ChatTranscript.formatVersion,
            transcriptDirectory: sessionsDirectory,
            transcriptPathPattern: "<transcriptDirectory>/--<folder>--/<timestamp>_<sessionId>.jsonl",
            serverRegistryDirectory: serverRegistryDirectory,
            statusDirectory: statusDirectory,
            statusSchemaVersion: ChatStatusFile.schemaVersion,
            recordTypes: [
                "session",
                "session_info",
                "model_change",
                "thinking_level_change",
                "user",
                "thinking_delta",
                "thinking",
                "assistant_delta",
                "assistant",
                "tool_call",
                "approval_request",
                "approval_response",
                "tool_result",
                "turn_end",
                "check_start",
                "check_end",
                "context_compaction",
                "context_compaction_rollback",
                "history_rewind",
            ],
            flags: [
                "--resume",
                "--continue",
                "--fork",
                "--name",
                "--session-id",
                "--dir",
                "--no-dir",
                "--read-only",
                "--web",
                "--auto-edit",
                "--ask",
                "--allow-all",
                "--yolo",
                "--no-check",
                "--no-scout",
                "--allow-web",
                "--allow",
                "--max-rounds",
                "--command-timeout",
                "--server",
                "--no-server",
                "--list-commands",
                "--capabilities",
            ],
            approval: ApprovalCapabilities(
                promptPrefix: "? ",
                singleKey: true,
                keys: ["y", "a", "e", "p", "w", "n", "d"]
            ),
            screen: ScreenCapabilities(
                workingPrefix: "── ",
                workingMarker: "Working",
                narrowStatusLine: true
            ),
            features: FeatureFlags(
                liveTranscript: true,
                liveText: true,
                imagePathAttachments: true,
                resumeById: true,
                sessionNaming: true,
                singleKeyApprovals: true,
                escStop: true,
                queuedInput: true,
                sharedServer: true,
                serverAutoDiscovery: true,
                noStartQuestions: true,
                autoCompaction: true,
                cron: true,
                statusFile: true,
                autoEdit: true,
                projectAllowList: true,
                webAlwaysAllow: true,
                workspaceRun: true,
                protectedPaths: true,
                planMode: true,
                atMentions: true,
                skills: true,
                embeddedScout: HarnessEngine.isHarnessEnabled
            )
        )
    }
}
