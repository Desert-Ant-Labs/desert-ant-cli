import ArgumentParser

struct Search: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Find a model by name, task, or tag."
    )

    @Argument(help: "What to look for.")
    var query: String

    @OptionGroup var options: GlobalOptions

    struct Hit: Encodable {
        let id: String
        let name: String
        let tagline: String
        let summary: String
    }

    func run() throws {
        let out = Output(options: options)
        let needle = query.lowercased()
        let specialistHits = Manifest.shared.byID
            .filter { $0.searchHaystack.contains(needle) }
            .map { Hit(id: $0.id, name: $0.name, tagline: $0.tagline, summary: $0.summary) }
        let llmHits = LLMCatalog.all
            .filter { entry in
                let haystack = ([entry.id, entry.displayName, entry.summary, "llm", "language model"]
                    + entry.aliases
                    + (entry.isDiffusion ? ["diffusion"] : []))
                    .joined(separator: " ")
                    .lowercased()
                return haystack.contains(needle)
            }
            .map { Hit(id: $0.id, name: $0.displayName, tagline: $0.summary, summary: $0.summary) }
        let hits = llmHits + specialistHits
        let total = LLMCatalog.all.count + Manifest.shared.models.count

        if out.isJSON {
            out.emit(hits)
            return
        }

        let p = out.palette
        guard !hits.isEmpty else {
            out.line("No model matches \(p.bold(query)).")
            out.note("`\(Invocation.name) models --all` lists the whole catalog.")
            return
        }
        out.line()
        for m in hits {
            out.line(p.model(m.id))
            out.line("  \(m.tagline)")
        }
        out.note("\(hits.count) of \(total) models match.")
    }
}
