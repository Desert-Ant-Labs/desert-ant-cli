import ArgumentParser
import Foundation

struct DemoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "demo",
        abstract: "Run a guided live showcase (diffusion or agent).",
        discussion: """
        `da demo diffusion` launches DiffusionGemma-26B with the live parallel denoising canvas.
        `da demo agent` runs a local LLM equipped with Desert Ant on-device specialist tools.
        """
    )

    enum Kind: String, CaseIterable, ExpressibleByArgument {
        case diffusion
        case agent
    }

    @Argument(help: "Demo to run: diffusion or agent.")
    var kind: Kind = .diffusion

    @Option(name: .long, help: "Override model id for the agent demo.")
    var model: String?

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let out = Output(options: global)
        let p = out.palette

        switch kind {
        case .diffusion:
            Brand.header(out)
            out.line("\(p.heading("DiffusionGemma-26B Live Canvas Demo"))")
            out.line(p.dim("Watch 256 tokens denoise in parallel on device."))
            out.line()
            try await LLMRun.execute(
                LLMRun.Request(
                    modelQuery: "diffusion-gemma-26b",
                    modelPath: nil,
                    modelDir: nil,
                    editionPreference: nil,
                    promptParts: ["Write a clean, idiomatic Swift function that implements binary search with a brief complexity note."],
                    explicitInput: nil,
                    systemPrompt: "Be concise and clear.",
                    maxTokens: 512,
                    temperature: 0,
                    seed: 42,
                    noSpec: false,
                    hideThink: true,
                    noThink: true,
                    showStats: true,
                    hideStats: false,
                    canvasLength: 256,
                    entropyBound: 0.1,
                    maxSteps: 48,
                    liveCanvas: true
                ),
                out: out
            )

        case .agent:
            let chosen = model
                ?? LLMCatalog.cachedModels().first(where: { !$0.entry.isDiffusion })?.entry.id
                ?? "qwen3.5-4b"
            Brand.header(out)
            out.line("\(p.heading("Local Multi-Model Agent Demo"))  \(p.dim(chosen))")
            out.line(p.dim("Local LLM calling Desert Ant on-device specialist models with zero cloud calls."))
            out.line()
            let sample = "Hi, I'm Anna van Dijk (anna@example.nl, +31 6 1234 5678). I'm thrilled with how fast the new local SDK runs!"
            try await LLMRun.execute(
                LLMRun.Request(
                    modelQuery: chosen,
                    modelPath: nil,
                    modelDir: nil,
                    editionPreference: nil,
                    promptParts: ["First use desertant_redact to hide personal data in this message, and desertant_emo to detect its emotion, then give a 2-sentence summary:\n\n\(sample)"],
                    explicitInput: nil,
                    systemPrompt: "Use the available local Desert Ant tools to process the message accurately before summarizing.",
                    maxTokens: 1024,
                    temperature: 0,
                    seed: 0,
                    noSpec: false,
                    hideThink: true,
                    noThink: false,
                    showStats: true,
                    hideStats: false,
                    enableTools: true
                ),
                out: out
            )
        }
    }
}
