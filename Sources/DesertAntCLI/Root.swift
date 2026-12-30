import ArgumentParser
import Foundation
import Usage

@main
struct DesertAnt: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "desertant",
        abstract: "Run Desert Ant Labs on-device models from the terminal.",
        discussion: """
        desertant runs Desert Ant Labs open-weight language models and specialist models on device. \
        Each model downloads once to a local cache, and nothing leaves your machine when it runs.

        Language models: run `init` for guided setup, run a prompt with `run`, start an \
        interactive session with `chat`, start an OpenAI and Anthropic compatible local server \
        with `serve`, connect optional Tavily web search with `web`, schedule recurring or \
        one-shot local tasks with `cron`, measure speed and memory with `bench`, download \
        weights ahead of time with `pull`, or delete them again with `rm`.

        Specialist models: call a model by its verb, such as `desertant emo "pay my bills"`, \
        `desertant redact "Call Anna"`, or `desertant voz talk.mp4`. Chain models with `flow run`, \
        browse the catalog with `models`, `search`, and `info`, check hardware readiness with \
        `doctor`, install coding-agent skills with `skills`, and read offline documentation with \
        `docs`. Add `--json` to any command for machine-readable output.
        """,
        // The CLI and the core SDK move separately; a bug report needs both.
        version: Version.full,
        subcommands: {
            var commands: [ParsableCommand.Type] = [
            Home.self,
            InitCommand.self,
            Models.self,
            Search.self,
            Info.self,
            Doctor.self,
            PathsCommand.self,
            Pull.self,
            Cache.self,
            Remove.self,
            Run.self,
            Chat.self,
            Sessions.self,
            Serve.self,
            CronCommand.self,
            Bench.self,
            MCPCommand.self,
            CodeCommand.self,
            DemoCommand.self,
            EmoVerb.self,
            RedactVerb.self,
            GistVerb.self,
            TongueVerb.self,
            ClearVerb.self,
            EarVerb.self,
            WhoVerb.self,
            VozVerb.self,
            UhmVerb.self,
            GrooveVerb.self,
            ClipsVerb.self,
            ToxicVerb.self,
            ModeratorVerb.self,
            EyeVerb.self,
            FaceVerb.self,
            FlowCommand.self,
            DocCommand.self,
            RenderCommand.self,
            ExtensionsCommand.self,
            Schema.self,
            Docs.self,
            Skills.self,
            Setup.self,
            Reset.self,
            Auth.self,
            WebCommand.self,
            Update.self,
            Uninstall.self,
            ]
            #if TITLE
            commands.append(TitleVerb.self)
            #endif
            return commands
        }(),
        defaultSubcommand: Home.self
    )

    /// A process that exits under a license request in flight can crash.
    static func main() async {
        Terminal.prepareConsole()
        CUDALibraryLocation.configure()
        HFToken.hydrateEnvironmentFromCache()
        // A runtime's notes on the accelerators it looked for are noise in a terminal.
        if ProcessInfo.processInfo.environment["DAL_LOG_LEVEL"] == nil {
            Usage.DesertAnt.logLevel = .error
        }
        if let key = APIKey.current?.key {
            Usage.DesertAnt.configure(apiKey: key)
        }
        if let message = CommandSuggestion.message(
            for: Array(CommandLine.arguments.dropFirst()),
            commands: configuration.subcommands
        ) {
            Terminal.writeError(message)
            Foundation.exit(64)
        }
        do {
            var command = try parseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
            await Usage.DesertAnt.flushLicenses()
        } catch {
            await Usage.DesertAnt.flushLicenses()
            exit(withError: error)
        }
    }
}
