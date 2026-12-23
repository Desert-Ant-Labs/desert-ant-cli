import ArgumentParser
import Foundation
import LLM

struct Models: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "models",
        abstract: "List the models you can run on this machine.",
        aliases: ["ls"]
    )

    @Option(name: .long, help: "Only one hub: audio, text, vision, or llm.")
    var group: Group?

    @Flag(name: .long, help: "Every model in the catalog, with why each isn't runnable on this machine.")
    var all = false

    @Flag(name: .long, help: "Show local file paths for downloaded language models.")
    var paths = false

    @Option(name: .customLong("model-dir"), help: "Directory to search for local .antk language model files.")
    var modelDir: String?

    @OptionGroup var options: GlobalOptions

    struct Row: Encodable {
        let id: String
        let name: String
        let tagline: String
        let summary: String
        let category: String
        let group: String
        let lifecycle: String
        let runtime: [String]
        let platforms: [String]
        let ships: Bool
        let runnableHere: Bool
        let edition: String?
        let editions: [String]?
        let sizeBytes: UInt64?
        var downloadBytes: UInt64? = nil
        let localPath: String?
        let silverPath: String?
        let standardPath: String?
        let ramFit: String?
        let compatibility: String?
        var blockedBy: String? = nil
        var neededBytes: UInt64? = nil
        var freeBytes: UInt64? = nil
        /// Whether `pull` can fetch a language model; nil for specialist models.
        var downloadable: Bool? = nil
    }

    private func tag(_ m: Model) -> String? {
        if Runners.runner(for: m.id) != nil { return nil }
        if !m.ships { return "closed beta" }
        if let reason = Runners.excluded[m.id] ?? Runners.unavailable[m.id] { return reason }
        return m.swiftPlatforms == [.apple] && !Doctor.hasCoreML ? "Apple platforms only" : "not in the CLI yet"
    }

    private func selectedSpecialists() -> [Model] {
        if group == .llm { return [] }
        return Manifest.shared.byID.filter { m in
            if let group, Group.of(m) != group { return false }
            return all || tag(m) == nil
        }
    }

    private func includeLLMs() -> Bool {
        group == nil || group == .llm
    }

    func run() throws {
        let out = Output(options: options)
        let specialists = selectedSpecialists()
        let showLLMs = includeLLMs()
        let caps = showLLMs ? DiskSpaceCheck.unifiedCapabilities() : nil

        let llmItems: [(entry: CuratedLLM, avail: LocalModelAvailability, fit: LLMFit, compat: LLMCompatibility?, readiness: DiskSpaceCheck.ModelReadiness)] =
            caps.map { caps in
                LLMCatalog.all.map { entry in
                    let avail = LLMCatalog.findLocalEditions(for: entry, extraDir: modelDir)
                    let fit = LLMCatalog.fit(for: entry, local: avail.preferred, capabilities: caps)
                    let preferredPref: LLMEditionPreference = avail.preferred.map { $0.edition == .desertAnt ? .standard : .silver } ?? entry.defaultEdition
                    let desc = entry.descriptor(for: preferredPref)
                    let compat = desc?.checkCompatibility(on: caps, alreadyDownloaded: avail.preferred != nil)
                    let readiness = DiskSpaceCheck.evaluateReadiness(
                        entry: entry,
                        descriptor: desc,
                        isDownloaded: avail.preferred != nil,
                        fit: fit,
                        compat: compat,
                        capabilities: caps,
                        freeDiskBytes: caps.freeDiskBytes
                    )
                    return (entry, avail, fit, compat, readiness)
                }
            } ?? []

        if out.isJSON {
            var rows = specialists.map { m in
                Row(id: m.id, name: m.name, tagline: m.tagline, summary: m.summary,
                    category: m.category, group: Group.of(m).rawValue,
                    lifecycle: m.lifecycle.rawValue, runtime: m.runtime.map(\.rawValue),
                    platforms: m.swiftPlatforms.map(\.rawValue), ships: m.ships,
                    runnableHere: Runners.runner(for: m.id) != nil,
                    edition: nil, editions: nil, sizeBytes: nil,
                    localPath: nil, silverPath: nil, standardPath: nil, ramFit: nil, compatibility: nil)
            }
            for item in llmItems {
                let preferred = item.avail.preferred
                let compatLabel: String? = item.compat.map { c in
                    switch c {
                    case .supported(let b): "supported (\(b.displayName))"
                    case .unsupported(let r): r
                    }
                }
                rows.append(Row(
                    id: item.entry.id,
                    name: item.entry.displayName,
                    tagline: item.entry.summary,
                    summary: item.entry.summary,
                    category: "language-model",
                    group: Group.llm.rawValue,
                    lifecycle: "local-preview",
                    runtime: ["antkernels"],
                    platforms: ["apple", "linux", "windows"],
                    ships: true,
                    runnableHere: item.readiness.runnableHere,
                    edition: preferred?.edition.rawValue,
                    editions: item.avail.availableEditions.map(\.rawValue),
                    sizeBytes: preferred?.fileSizeBytes,
                    downloadBytes: item.readiness.downloadBytes,
                    localPath: preferred?.weightPath,
                    silverPath: item.avail.silver?.weightPath,
                    standardPath: item.avail.standard?.weightPath,
                    ramFit: item.fit.label.rawValue,
                    compatibility: compatLabel,
                    blockedBy: item.readiness.blockedBy,
                    neededBytes: item.readiness.neededBytes,
                    freeBytes: item.readiness.freeBytes,
                    downloadable: item.entry.canDownload
                ))
            }
            out.emit(rows)
            return
        }

        Brand.header(out)
        let p = out.palette
        let termWidth = min(Terminal.columns, 112)

        if !specialists.isEmpty {
            let idWidth = specialists.map(\.id.count).max() ?? 0
            if showLLMs { out.line(p.faint("Specialist models")) }
            for m in specialists {
                let tag = tag(m)
                let lines = column(m.id, keyWidth: idWidth, text: m.summary, width: termWidth, tag: tag,
                                   palette: p, keyStyle: { tag == nil ? p.model($0) : p.dim($0) })
                for line in lines { out.line(tag == nil ? line : p.dim(line)) }
            }
        }

        if !llmItems.isEmpty {
            if !specialists.isEmpty { out.line() }
            let hw = LLMMemory.hardwareSummary()
            out.line("\(p.heading("Language models"))  \(p.dim(hw))")
            out.line(p.rule(min(termWidth, 96)))

            let idCol = max(14, (llmItems.map(\.entry.id.count).max() ?? 14))
            // Visual width of " Silver  Standard" (with 1-space-padded pill in ANSI mode) is 18; plain is 16.
            let editionCol = p.enabled ? 18 : 16
            let sizeCol = 7
            let fitCol = 9
            let fixedWidth = idCol + 2 + editionCol + 2 + sizeCol + 2 + fitCol + 2
            let descBudget = max(20, termWidth - fixedWidth)

            let header = [
                padRight("MODEL", to: idCol),
                padRight("EDITIONS", to: editionCol),
                padLeft("SIZE", to: sizeCol),
                padRight("MEMORY", to: fitCol),
                "DESCRIPTION",
            ].joined(separator: "  ")
            out.line(p.faint(header))

            for item in llmItems {
                let compatSupported = item.compat?.isSupported ?? true
                let available = item.avail.isAnyLocal && item.fit.label != .tooLarge && compatSupported
                let idPlain = padRight(item.entry.id, to: idCol)
                let idCell = available ? p.model(idPlain) : p.dim(idPlain)

                let (edStyled, edVisible) = renderEditions(item.avail, canDownload: item.entry.canDownload, palette: p)
                let edCell = edStyled + String(repeating: " ", count: max(0, editionCol - edVisible))

                let sizePlain: String
                if let bytes = item.avail.preferred?.fileSizeBytes, bytes > 0 {
                    sizePlain = LLMMemory.formatBytes(bytes)
                } else {
                    sizePlain = "-"
                }
                let sizeCell = p.dim(padLeft(sizePlain, to: sizeCol))

                let fitCell: String
                let fitPlain = padRight(item.fit.label.rawValue, to: fitCol)
                switch item.fit.label {
                case .fits: fitCell = p.ok(fitPlain)
                case .tight: fitCell = p.warn(fitPlain)
                case .tooLarge: fitCell = p.err(fitPlain)
                }

                let descPlain = truncate(item.entry.summary, to: descBudget)
                let descCell = available ? p.dim(descPlain) : p.faint(descPlain)

                out.line([idCell, edCell, sizeCell, fitCell, descCell].joined(separator: "  "))

                if let reason = item.fit.reason {
                    let indent = String(repeating: " ", count: idCol + 2)
                    out.line("\(indent)\(p.faint(reason))")
                } else if item.readiness.blockedBy == "disk",
                          let needed = item.readiness.neededBytes,
                          let free = item.readiness.freeBytes {
                    let indent = String(repeating: " ", count: idCol + 2)
                    let msg = "Needs \(LLMMemory.formatBytes(needed)) free (\(LLMMemory.formatBytes(free)) available). Free space with `\(Invocation.name) cache prune`, `\(Invocation.name) rm <model>`, or `\(Invocation.name) cache location`."
                    out.line("\(indent)\(p.faint(msg))")
                }

                if paths {
                    let indent = String(repeating: " ", count: idCol + 2)
                    if let s = item.avail.silver {
                        out.line("\(indent)\(p.faint("Silver   \(s.weightPath)"))")
                    }
                    if let std = item.avail.standard {
                        out.line("\(indent)\(p.faint("Standard \(std.weightPath)"))")
                    }
                }
            }
            out.line(p.rule(min(termWidth, 96)))
        }

        let me = Invocation.name
        let hints = [
            ("\(me) run <model> \"<prompt>\"", "chat or run a prompt locally"),
            ("\(me) run <model>:standard", "run the standard Desert Ant edition"),
            ("\(me) serve <model>", "start a local server for apps and coding agents"),
            ("\(me) bench <model>", "measure speed and memory on this machine"),
            ("\(me) info <model>", "show editions, paths, and memory fit"),
        ] + (all ? [] : [("\(me) models --all", "the whole catalog")])
        let hintWidth = (hints.map(\.0.count).max() ?? 0) + 4
        out.line()
        for (key, what) in hints {
            out.line(p.dim(key.padding(toLength: hintWidth, withPad: " ", startingAt: 0) + what))
        }
    }

    private func renderEditions(_ avail: LocalModelAvailability, canDownload: Bool,
                                palette p: Palette) -> (styled: String, visibleWidth: Int) {
        switch (avail.silver != nil, avail.standard != nil) {
        case (true, true):
            let silverWidth = p.enabled ? 8 : 6 // " Silver " vs "Silver"
            return ("\(p.silverBadge()) \(p.dim("Standard"))", silverWidth + 1 + 8)
        case (true, false):
            let silverWidth = p.enabled ? 8 : 6
            return (p.silverBadge(), silverWidth)
        case (false, true):
            return (p.dim("Standard"), 8)
        case (false, false):
            return canDownload ? (p.faint("not downloaded"), 14) : (p.faint("not published"), 13)
        }
    }

    private func padRight(_ s: String, to width: Int) -> String {
        s.count >= width ? s : s + String(repeating: " ", count: width - s.count)
    }

    private func padLeft(_ s: String, to width: Int) -> String {
        s.count >= width ? s : String(repeating: " ", count: width - s.count) + s
    }
}
