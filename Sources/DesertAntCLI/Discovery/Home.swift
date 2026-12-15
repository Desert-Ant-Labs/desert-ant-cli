import ArgumentParser
import Foundation

struct Home: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "home",
        abstract: "Show what you can do on this machine.",
        shouldDisplay: false
    )

    @OptionGroup var options: GlobalOptions

    struct Entry: Encodable {
        let command: String
        let input: String
        let does: String
    }

    static func verbs() -> [Entry] {
        DesertAnt.configuration.subcommands.compactMap { type in
            let c = type.configuration
            guard let name = c.commandName, let runner = Runners.runner(for: name) else { return nil }
            return Entry(command: name, input: runner.inputKind.placeholder, does: c.abstract)
        }
    }

    private struct SpecialistSpec {
        let id: String
        let arg: String
        let oneLiner: String
    }

    private static let audioSpecs: [SpecialistSpec] = [
        SpecialistSpec(id: "voz", arg: "<file>", oneLiner: "Transcribe speech with word times, in 25 languages"),
        SpecialistSpec(id: "clear", arg: "<file>", oneLiner: "Remove noise and echo for studio sound"),
        SpecialistSpec(id: "clips", arg: "<file>", oneLiner: "Cut captioned clips from a recording or video"),
        SpecialistSpec(id: "who", arg: "<file>", oneLiner: "Label who spoke and for how long"),
        SpecialistSpec(id: "uhm", arg: "<file>", oneLiner: "Find every uh, um, and hmm with exact cuts"),
        SpecialistSpec(id: "ear", arg: "<file>", oneLiner: "Name the language spoken, from 102"),
    ]

    private static let textSpecs: [SpecialistSpec] = [
        SpecialistSpec(id: "redact", arg: "\"<text>\"", oneLiner: "Replace names, emails, and phone numbers with labels"),
        SpecialistSpec(id: "title", arg: "\"<text>\"", oneLiner: "Write a short factual title and description"),
        SpecialistSpec(id: "gist", arg: "\"<text>\"", oneLiner: "Tag a post or article across 36 topics"),
        SpecialistSpec(id: "tongue", arg: "\"<text>\"", oneLiner: "Name the language written, from 84"),
        SpecialistSpec(id: "emo", arg: "\"<text>\"", oneLiner: "Suggest emoji for a word or sentence"),
        SpecialistSpec(id: "toxic", arg: "\"<text>\"", oneLiner: "Flag hate, abuse, and threats, in 35 languages"),
    ]

    private static let visionSpecs: [SpecialistSpec] = [
        SpecialistSpec(id: "eye", arg: "<media>", oneLiner: "Score photos for sharpness, duplicates, and crops"),
        SpecialistSpec(id: "face", arg: "<media>", oneLiner: "Group photos by person or find one person"),
        SpecialistSpec(id: "moderator", arg: "<img>", oneLiner: "Flag nudity or sexual content in a photo"),
    ]

    func run() async throws {
        let out = Output(options: options)
        let verbs = Self.verbs()
        if out.isJSON {
            out.emit(verbs)
            return
        }

        // First-time interactive run (e.g. right after `brew install`): launch guided setup seamlessly.
        let cachedLLMs = LLMCatalog.cachedModels()
        if !out.options.quiet && OnboardingState.shouldAutoLaunch(
            isInteractive: TerminalPrompt.isInteractive,
            cachedLLMsEmpty: cachedLLMs.isEmpty
        ) {
            try await InitCommand.runInteractive(out: out, global: options)
            return
        }

        let p = out.palette
        let me = Invocation.name
        let width = min(max(76, Terminal.columns), 92)
        let indent = "  "

        // Signature header: monochrome mark + wordmark on left, machine spec right-aligned
        let hwSpec = LLMMemory.hardwareSummary()
        let markVisibleWidth = 1
        let leftVisible = markVisibleWidth + 1 + Brand.name.count
        let headerGap = max(2, width - leftVisible - hwSpec.count)
        let leftRendered = "\(p.mark(Brand.mark)) \(p.wordmark(Brand.name))"
        out.line()
        out.line("\(leftRendered)\(String(repeating: " ", count: headerGap))\(p.dim(hwSpec))")
        out.line(p.rule(width))
        out.line()

        // First-run steering callout when no LLMs are cached yet
        if cachedLLMs.isEmpty {
            out.line("  \(p.ok("→")) \(p.ink("New here? Run")) \(p.model("\(me) init")) \(p.ink("to pick a model for this machine, or try:"))")
            out.line("    \(p.dim(me)) \(p.model("serve --open"))  \(p.faint("·"))  \(p.dim(me)) \(p.model("chat"))  \(p.faint("·"))  \(p.dim(me)) \(p.model("bench --ui"))")
            out.line()
        }

        // Section 1: Language models
        out.line(p.heading("Language models"))
        let llmCmdCol = 26
        let llmRows: [(cmd: String, arg: String, desc: String)] = [
            ("serve", "[model] --open", "Open local web chat, Benchmark, and OpenAI/Anthropic API"),
            ("chat", "[model]", "Interactive terminal chat with history, files, and tools"),
            ("bench", "[model | --ui]", "Measure tok/s, memory, or run a 1.0x side-by-side race"),
            ("run", "<model> [prompt]", "Run a prompt or pipe text through a local model"),
            ("pull", "[model]", "Download weights to the local cache"),
        ]
        for row in llmRows {
            let plain = "\(me) \(row.cmd) \(row.arg)"
            let styled = "\(p.dim(me)) \(p.model(row.cmd)) \(p.faint(row.arg))"
            let pad = String(repeating: " ", count: max(2, llmCmdCol - plain.count))
            let descBudget = max(20, width - indent.count - max(llmCmdCol, plain.count + 2))
            out.line("\(indent)\(styled)\(pad)\(p.ink(truncate(row.desc, to: descBudget)))")
        }

        // Compact 2-row catalog strip of the curated local LLMs
        let allLLMs = LLMCatalog.all
        let mid = (allLLMs.count + 1) / 2
        for slice in [Array(allLLMs.prefix(mid)), Array(allLLMs.dropFirst(mid))] {
            let rendered = slice.map { entry -> String in
                let avail = LLMCatalog.findLocalEditions(for: entry)
                return avail.isAnyLocal ? p.model(entry.id) : p.faint(entry.id)
            }.joined(separator: p.faint(" · "))
            out.line("\(indent)\(rendered)")
        }
        out.line()

        // Section 2: Specialist models (strict 1-line descriptions, zero wrapping)
        let availableIDs = Set(verbs.map(\.command))
        let specGroups: [(String, [SpecialistSpec])] = [
            ("Audio", Self.audioSpecs),
            ("Text", Self.textSpecs),
            ("Vision", Self.visionSpecs),
        ]
        let specCmdCol = max(20, me.count + 18)

        for (title, specs) in specGroups {
            let active = specs.filter { availableIDs.contains($0.id) }
            guard !active.isEmpty else { continue }
            out.line(p.heading(title))
            for item in active {
                let plain = "\(me) \(item.id) \(item.arg)"
                let styled = "\(p.dim(me)) \(p.model(item.id)) \(p.faint(item.arg))"
                let pad = String(repeating: " ", count: max(2, specCmdCol - plain.count))
                let descBudget = max(20, width - indent.count - max(specCmdCol, plain.count + 2))
                out.line("\(indent)\(styled)\(pad)\(p.dim(truncate(item.oneLiner, to: descBudget)))")
            }
            out.line()
        }

        // Section 3: Compose
        out.line(p.heading("Compose"))
        let pipeLine = "\(p.dim(me)) \(p.model("voz")) call.mp4 \(p.faint("|")) \(p.dim(me)) \(p.model("redact")) \(p.faint("|")) \(p.dim(me)) \(p.model("run")) \(p.ink("qwen4")) \(p.dim("\"Action items\""))"
        let flowLine = "\(p.dim(me)) \(p.model("flow")) run podcast-clips episode.mp4"
        out.line("\(indent)\(pipeLine)")
        out.line("\(indent)\(flowLine)")
        out.line()

        // Footer
        out.line(p.rule(width))
        let navItems = ["\(me) init", "\(me) models", "\(me) skills", "\(me) --help"]
        let navPlain = navItems.joined(separator: "   ")
        let navStyled = navItems.map { item -> String in
            let parts = item.split(separator: " ", maxSplits: 1)
            if parts.count == 2 {
                return "\(p.dim(String(parts[0]))) \(p.ink(String(parts[1])))"
            }
            return p.ink(item)
        }.joined(separator: "   ")
        let versionTag = "\(me) \(Version.cli)"
        let footerGap = width - navPlain.count - versionTag.count
        if footerGap >= 2 {
            out.line("\(navStyled)\(String(repeating: " ", count: footerGap))\(p.faint(versionTag))")
        } else {
            out.line(navStyled)
            out.line(p.faint(versionTag))
        }
        if let notice = await UpdateCheck.notice(interactive: p.enabled) {
            out.line(p.faint(notice))
        }
        out.line()
    }
}
