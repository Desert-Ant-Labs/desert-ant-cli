import ArgumentParser
import Foundation

/// Backwards-compatible alias:
/// - `da setup claude|codex|pi [--global]` (or non-TTY `da setup`) installs coding-agent skills (`da skills`).
/// - Bare `da setup` on an interactive terminal opens the guided onboarding flow (`da init`).
struct Setup: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "setup",
        abstract: "Interactive setup, or install coding-agent skills (see `init` and `skills`).",
        shouldDisplay: false
    )

    typealias Agent = Skills.Agent

    @Argument(help: "claude, codex, or pi to install coding-agent skills directly.")
    var agent: Agent?

    @Flag(name: .long, help: "Write coding-agent skills globally for all projects.")
    var global = false

    @OptionGroup var options: GlobalOptions

    static func withSection(_ text: String, body: String) -> String {
        Skills.withSection(text, body: body)
    }

    func run() async throws {
        let out = Output(options: options)
        if agent != nil || global || out.isJSON || !TerminalPrompt.isInteractive {
            try Skills.install(agent: agent, global: global, out: out)
            return
        }
        try await InitCommand.runInteractive(out: out, global: options)
    }
}
