import ArgumentParser
import Foundation
import LLM

struct Info: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info",
        abstract: "Show one model's card, hardware fit, CLI commands, and Swift SDK snippet."
    )

    @Argument(help: "The model id or local .antk path, such as emo, gemma-4-e2b, or ./model.antk.")
    var model: String

    @Option(name: .long, help: "Edition of a language model to describe: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Describe the standard Desert Ant edition instead of Desert Ant Silver.")
    var standard = false

    @OptionGroup var options: GlobalOptions

    struct Card: Encodable {
        let id: String
        let name: String
        let tagline: String
        let summary: String
        let category: String
        let group: String
        let lifecycle: String
        let runtime: [String]
        let platforms: [String]
        let languages: Int?
        let variants: [String]
        let weightsRepo: String?
        let weightsRevision: String?
        let weightsURL: String?
        let demo: String?
        let sdks: [String: String]
        let runnableHere: Bool
        let downloaded: Bool?
        let swiftSnippet: String?
    }

    struct LLMEditionInfo: Encodable, Equatable {
        let edition: String
        let path: String
        let tokenizerPath: String?
        let sizeBytes: UInt64
        let ramFit: String
    }

    struct LLMCard: Encodable {
        let id: String
        let name: String
        let summary: String
        let category: String
        let group: String
        let edition: String
        let editions: [LLMEditionInfo]
        let aliases: [String]
        let localPath: String?
        let tokenizerPath: String?
        let approximateDownloadBytes: UInt64?
        var downloadBytes: UInt64? = nil
        let estimatedMemoryBytes: UInt64
        let downloadable: Bool
        let ramFit: String
        let backend: String?
        let compatibilityReason: String?
        var blockedBy: String? = nil
        var neededBytes: UInt64? = nil
        var freeBytes: UInt64? = nil
        let machineMemoryBytes: UInt64
        let freeDiskBytes: UInt64?
        let diskFit: String
        let runnableHere: Bool
        let swiftSnippet: String
    }

    static func swiftSnippet(forLLM entry: CuratedLLM, edition: LLMEditionPreference? = nil) -> String {
        let wanted = edition ?? entry.defaultEdition
        let sym = entry.swiftDescriptorSymbol.map { wanted == .standard ? "\($0)Standard" : $0 }
        let downloadable = entry.downloadableDescriptor(for: wanted) != nil
        if entry.isDiffusion {
            if let sym, downloadable {
                return """
                import LLM

                let llm = try await LLM.load(\(sym))
                let options = LLMOptions(maxTokens: 512, diffusion: .default)
                for try await chunk in llm.stream("Write quicksort in Swift", options: options) {
                    print(chunk, terminator: "")
                }
                """
            }
            return """
            import LLM

            let llm = try LLM.load(path: "/path/to/\(entry.id).antk")
            let options = LLMOptions(maxTokens: 512, diffusion: .default)
            for try await chunk in llm.stream("Write quicksort in Swift", options: options) {
                print(chunk, terminator: "")
            }
            """
        }

        if let sym, downloadable {
            return """
            import LLM

            let llm = try await LLM.load(\(sym))
            for try await chunk in llm.stream("Summarize these notes in 3 bullets") {
                print(chunk, terminator: "")
            }
            """
        }

        return """
        import LLM

        let llm = try LLM.load(path: "/path/to/\(entry.id).antk")
        for try await chunk in llm.stream("Summarize these notes in 3 bullets") {
            print(chunk, terminator: "")
        }
        """
    }

    static func swiftSnippet(forLocalPath path: String, isDiffusion: Bool) -> String {
        let escaped = path
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        if isDiffusion {
            return """
            import LLM

            let llm = try LLM.load(path: "\(escaped)")
            let options = LLMOptions(maxTokens: 512, diffusion: .default)
            for try await chunk in llm.stream("Write quicksort in Swift", options: options) {
                print(chunk, terminator: "")
            }
            """
        }
        return """
        import LLM

        let llm = try LLM.load(path: "\(escaped)")
        for try await chunk in llm.stream("Summarize these notes in 3 bullets") {
            print(chunk, terminator: "")
        }
        """
    }

    static func swiftSnippet(forSpecialist m: Model) -> String? {
        guard let pkg = m.swift?.package, m.swift?.status == .live else { return nil }
        switch m.id {
        case "emo":
            return """
            import Emo

            let emo = Emo()
            let suggestions = try await emo.suggestions(for: "pay my bills", limit: 3)
            print(suggestions.map(\\.emoji).joined(separator: " "))
            """
        case "redact":
            return """
            import Redact

            let redact = Redact()
            let result = try await redact.redaction(of: "Email Anna at anna@example.com")
            print(result.redactedText)
            """
        case "gist":
            return """
            import Gist

            let gist = Gist()
            let topics = try await gist.classify("New release ships on-device audio models.", topK: 3)
            print(topics.map(\\.name))
            """
        case "tongue":
            return """
            import Tongue

            let detection = try Tongue().detect("Bonjour tout le monde", topK: 3)
            print(detection.language ?? "unknown")
            """
        case "toxic":
            return """
            import Toxic

            let toxic = Toxic()
            let result = try await toxic.analyze("Thanks for the quick turnaround.")
            print(result.isToxic)
            """
        case "clear":
            return """
            import Clear

            let clear = Clear()
            let result = try await clear.enhance(path: "recording.wav", to: "recording_clear.wav")
            print(result.durationSec)
            """
        case "ear":
            return """
            import Ear

            let ear = Ear()
            let detection = try await ear.identify(samples: samples, sampleRate: 16_000)
            print(detection.language ?? "unknown")
            """
        case "groove":
            return """
            import Groove

            let groove = Groove()
            let song = try await groove.analyze(path: "song.mp3")
            print(song.tempo, song.beatsPerBar)
            """
        case "voz":
            return """
            import Voz

            let voz = Voz()
            let transcript = try await voz.transcribe(fileAt: url)
            print(transcript.text)
            """
        case "who":
            return """
            import Who

            let who = Who()
            let turns = try await who.diarize(samples: samples, sampleRate: 16_000)
            print(turns.count)
            """
        case "uhm":
            return """
            import Uhm

            let uhm = Uhm()
            let result = try await uhm.analyze(samples: samples, sampleRate: 16_000)
            print(result.fillers.count)
            """
        case "clips":
            return """
            import Clips

            let clips = Clips()
            let picks = try await clips.select(from: transcript)
            print(picks.count)
            """
        case "moderator":
            return """
            import Moderator

            let moderator = Moderator()
            let pixels = try ImagePixels(contentsOf: url)
            let result = try await moderator.analyze(pixels)
            print(result.isNSFW)
            """
        case "eye":
            return """
            import Eye

            let eye = Eye()
            let result = try await eye.analyze(pixels)
            print(result.scores)
            """
        case "face":
            return """
            import Face

            let face = Face()
            let faces = try await face.detect(pixels)
            print(faces.count)
            """
        case "title":
            return """
            import Title

            let stored = try await TitleModel.resolve()
            let titles = try await Titles(directory: URL(fileURLWithPath: stored.rootPath))
            let card = try await titles.describe("Quarterly engineering notes...")
            print(card.title)
            """
        default:
            return """
            import \(pkg)
            """
        }
    }

    /// The card describes one edition, the one `run`, `chat` and `pull` use with the same flags: Silver unless
    /// `edition` is `.standard`.
    static func buildLLMCard(
        for entry: CuratedLLM,
        edition requested: LLMEditionPreference? = nil,
        capabilities: LLMDeviceCapabilities = DiskSpaceCheck.unifiedCapabilities(),
        freeDiskBytes: UInt64? = CacheLocation.freeDiskBytes,
        extraDir: String? = nil
    ) -> (card: LLMCard, avail: LocalModelAvailability, compat: LLMCompatibility?) {
        let wanted = requested ?? entry.defaultEdition
        let avail = LLMCatalog.findLocalEditions(for: entry, extraDir: extraDir)
        let local = avail.resolved(for: wanted)
        let totalRAM = capabilities.totalMemoryBytes > 0 ? capabilities.totalMemoryBytes : LLMMemory.physicalMemoryBytes
        let fit = LLMCatalog.fit(for: entry, edition: wanted, capabilities: capabilities)
        let activeDesc = entry.descriptor(for: wanted)
        let compat = activeDesc?.checkCompatibility(on: capabilities, alreadyDownloaded: true)
        let downloadable = entry.downloadableDescriptor(for: wanted) != nil
        let approxDownload = activeDesc.map(\.approximateBytes).flatMap { $0 > 0 ? $0 : nil }
        let estMemory = activeDesc?.estimatedMemoryBytes ?? entry.defaultEstimatedMemoryBytes

        let resolvedFreeDisk = freeDiskBytes ?? capabilities.freeDiskBytes
        let diskFit: String
        if local != nil {
            diskFit = "downloaded"
        } else if let approx = approxDownload, let free = resolvedFreeDisk {
            let needed = approx + DiskSpaceCheck.defaultHeadroomBytes
            diskFit = free >= needed ? "ok" : "insufficient"
        } else {
            diskFit = "unknown"
        }

        var editionInfos: [LLMEditionInfo] = []
        if let s = avail.silver {
            editionInfos.append(LLMEditionInfo(
                edition: LLMEdition.desertAntSilver.rawValue,
                path: s.weightPath,
                tokenizerPath: s.tokenizerPath,
                sizeBytes: s.fileSizeBytes,
                ramFit: LLMCatalog.fit(for: entry, local: s, capabilities: capabilities).label.rawValue
            ))
        }
        if let std = avail.standard {
            editionInfos.append(LLMEditionInfo(
                edition: LLMEdition.desertAnt.rawValue,
                path: std.weightPath,
                tokenizerPath: std.tokenizerPath,
                sizeBytes: std.fileSizeBytes,
                ramFit: LLMCatalog.fit(for: entry, local: std, capabilities: capabilities).label.rawValue
            ))
        }

        let readiness = DiskSpaceCheck.evaluateReadiness(
            entry: entry,
            descriptor: activeDesc,
            isDownloaded: local != nil,
            fit: fit,
            compat: compat,
            capabilities: capabilities,
            freeDiskBytes: resolvedFreeDisk
        )

        let card = LLMCard(
            id: entry.id,
            name: entry.displayName,
            summary: entry.summary,
            category: entry.isDiffusion ? "diffusion-language-model" : "language-model",
            group: Group.llm.rawValue,
            edition: wanted.edition.rawValue,
            editions: editionInfos,
            aliases: entry.aliases,
            localPath: local?.weightPath,
            tokenizerPath: local?.tokenizerPath,
            approximateDownloadBytes: approxDownload,
            downloadBytes: approxDownload,
            estimatedMemoryBytes: estMemory,
            downloadable: downloadable,
            ramFit: fit.label.rawValue,
            backend: compat?.backend?.displayName,
            compatibilityReason: compat?.reason ?? fit.reason,
            blockedBy: readiness.blockedBy,
            neededBytes: readiness.neededBytes,
            freeBytes: readiness.freeBytes,
            machineMemoryBytes: totalRAM,
            freeDiskBytes: resolvedFreeDisk,
            diskFit: diskFit,
            runnableHere: readiness.runnableHere,
            swiftSnippet: swiftSnippet(forLLM: entry, edition: wanted)
        )
        return (card, avail, compat)
    }

    static func renderLLMLines(
        for entry: CuratedLLM,
        card: LLMCard,
        avail: LocalModelAvailability,
        compat: LLMCompatibility?,
        palette p: Palette,
        width: Int = 84
    ) -> [String] {
        var lines: [String] = []
        let ruleWidth = min(max(60, width), 84)
        let isSilver = card.edition == LLMEdition.desertAntSilver.rawValue
        let badge = isSilver ? "  \(p.silverBadge())" : "  \(p.dim("Standard"))"
        lines.append("\(p.model(entry.id))  \(p.dim(entry.displayName))\(badge)")
        lines.append(p.rule(ruleWidth))
        lines.append(contentsOf: wrap(entry.summary, width: ruleWidth))
        lines.append("")

        func field(_ label: String, _ value: String) -> String {
            "  \(p.dim(label.padding(toLength: 13, withPad: " ", startingAt: 0)))\(value)"
        }

        func styleFit(_ f: LLMRamFit) -> String {
            switch f {
            case .fits: p.ok(f.rawValue)
            case .tight: p.warn(f.rawValue)
            case .tooLarge: p.err(f.rawValue)
            }
        }

        let fit = LLMRamFit(rawValue: card.ramFit) ?? .fits

        lines.append(field("Category", entry.isDiffusion ? "diffusion language model" : "language model"))
        lines.append(field("Aliases", entry.aliases.joined(separator: ", ")))
        if let upstream = entry.upstreamRepo {
            let pinned = entry.upstreamRevision.map { "\(upstream) @ \(String($0.prefix(10)))" } ?? upstream
            lines.append(field("Upstream", pinned))
        }

        let editionsLabel: String
        switch (entry.silverDescriptor != nil, entry.descriptor != nil) {
        case (true, true): editionsLabel = "Desert Ant Silver (default), Standard"
        case (true, false): editionsLabel = "Desert Ant Silver"
        case (false, _): editionsLabel = "Standard"
        }
        lines.append(field("Editions", editionsLabel))

        if let approx = card.approximateDownloadBytes {
            lines.append(field("Download", "\(LLMMemory.formatBytes(approx))  (\(LLMMemory.formatBytes(card.estimatedMemoryBytes)) memory footprint)"))
        } else {
            lines.append(field("Footprint", "\(LLMMemory.formatBytes(card.estimatedMemoryBytes)) estimated memory"))
        }

        if let compat {
            switch compat {
            case .supported(let backend):
                lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary(backend: backend.displayName))  (\(styleFit(fit)))"))
                if let reason = card.compatibilityReason {
                    lines.append(field("Reason", fit == .tooLarge ? p.err(reason) : p.warn(reason)))
                }
            case .unsupported(let reason):
                lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary())  (\(p.err("unsupported")))"))
                lines.append(field("Reason", p.err(reason)))
            }
        } else {
            lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary())  (\(styleFit(fit)))"))
        }

        let isLocal = card.localPath != nil
        if let free = card.freeDiskBytes {
            let freeStr = LLMMemory.formatBytes(free)
            if isLocal {
                lines.append(field("Disk space", "\(freeStr) free  (\(p.ok("already downloaded")))"))
            } else if let approx = card.approximateDownloadBytes {
                let needed = approx + DiskSpaceCheck.defaultHeadroomBytes
                if free >= needed {
                    lines.append(field("Disk space", "\(freeStr) free  (\(p.ok("fits \(LLMMemory.formatBytes(needed)) needed")))"))
                } else {
                    lines.append(field("Disk space", "\(freeStr) free  (\(p.err("need \(LLMMemory.formatBytes(needed))")))"))
                }
            } else {
                lines.append(field("Disk space", "\(freeStr) free"))
            }
        }

        func editionFit(_ edition: LLMEdition) -> LLMRamFit {
            card.editions.first { $0.edition == edition.rawValue }.flatMap { LLMRamFit(rawValue: $0.ramFit) } ?? fit
        }
        if let s = avail.silver {
            lines.append(field("Silver", "\(LLMMemory.formatBytes(s.fileSizeBytes))  ·  \(styleFit(editionFit(.desertAntSilver)))  ·  \(p.faint(s.weightPath))"))
        }
        if let std = avail.standard {
            lines.append(field("Standard", "\(LLMMemory.formatBytes(std.fileSizeBytes))  ·  \(styleFit(editionFit(.desertAnt)))  ·  \(p.faint(std.weightPath))"))
        }
        // `--standard` on every command when the card describes Standard; Silver needs no flag.
        let flag = isSilver ? "" : " --standard"
        if !isLocal {
            if card.downloadable {
                lines.append(field("Status", p.dim("not downloaded yet, auto-downloads on first run or `\(Invocation.name) pull \(entry.id)\(flag)`")))
            } else {
                lines.append(field("Status", p.faint("not published for auto-download yet, pass --model-path or set DAL_LLM_DIR")))
            }
        }

        let me = Invocation.name
        lines.append("")
        lines.append(p.heading("CLI quickstart"))
        if card.downloadable && !isLocal {
            lines.append(field("Pull", "\(me) pull \(entry.id)\(flag)"))
        }
        if entry.isDiffusion {
            lines.append(field("Run", "\(me) run \(entry.id)\(flag) --live-canvas \"Write quicksort in Swift\""))
        } else {
            lines.append(field("Run", "\(me) run \(entry.id)\(flag) \"Summarize these notes in 3 bullets\""))
        }
        lines.append(field("Bench", "\(me) bench \(entry.id)\(flag) --share"))
        lines.append(field("Serve", "\(me) serve \(entry.id)\(flag)"))

        lines.append("")
        lines.append(p.heading("Swift SDK"))
        for codeLine in card.swiftSnippet.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append("  \(codeLine)")
        }
        lines.append("")
        return lines
    }

    struct LocalLLMInspection {
        let card: LLMCard
        let entry: CuratedLLM?
        let compat: LLMCompatibility?
        let probedInfo: LLMModelInfo?
        let hasEmbeddedTokenizer: Bool
        let fileSizeBytes: UInt64
    }

    static func looksLikeLocalPath(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().hasSuffix(".antk") { return true }
        if trimmed.contains("/") || trimmed.contains("\\") { return true }
        if trimmed == "." || trimmed == ".." || trimmed.hasPrefix("~") { return true }
        return false
    }

    static func resolveLocalAntkPath(_ raw: String) throws -> String? {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
        guard !trimmed.isEmpty else { return nil }
        let expanded = WorkspaceConfig.expandPath(trimmed)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: expanded, isDirectory: &isDir)

        if exists {
            if !isDir.boolValue {
                if expanded.lowercased().hasSuffix(".antk") {
                    return URL(fileURLWithPath: expanded).standardizedFileURL.path
                }
                if looksLikeLocalPath(trimmed) {
                    throw ValidationError("No .antk file found at \(raw).")
                }
                return nil
            }
            for candidateDir in [expanded, (expanded as NSString).appendingPathComponent("ant")] {
                if let items = try? fm.contentsOfDirectory(atPath: candidateDir) {
                    let antks = items.filter { $0.lowercased().hasSuffix(".antk") }.sorted()
                    if !antks.isEmpty {
                        let preferred = antks.first { $0.lowercased().contains("silver") } ?? antks[0]
                        let full = (candidateDir as NSString).appendingPathComponent(preferred)
                        return URL(fileURLWithPath: full).standardizedFileURL.path
                    }
                }
            }
            throw ValidationError("No .antk file found at \(raw).")
        }

        if looksLikeLocalPath(trimmed) {
            throw ValidationError("No .antk file found at \(raw).")
        }
        return nil
    }

    private static func preferredBackendName(for capabilities: LLMDeviceCapabilities) -> String {
        if capabilities.hasMetal { return "Metal" }
        if capabilities.hasCUDA { return "CUDA" }
        if capabilities.hasVulkan { return "Vulkan" }
        return "CPU"
    }

    private static func localFileSizeBytes(atPath path: String) -> UInt64 {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: target),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.uint64Value
    }

    static func buildLocalLLMCard(
        atPath antkPath: String,
        capabilities: LLMDeviceCapabilities = .current(cacheRoot: CacheLocation.cacheRootOverride),
        freeDiskBytes: UInt64? = CacheLocation.freeDiskBytes
    ) -> LocalLLMInspection {
        let resolvedPath = URL(fileURLWithPath: antkPath).standardizedFileURL.path
        let parentDir = URL(fileURLWithPath: resolvedPath).deletingLastPathComponent().path
        let fileSize = localFileSizeBytes(atPath: resolvedPath)
        let detectedEdition = LLMEdition.detect(fromPath: resolvedPath)
        let matchedEntry = LLMCatalog.inferEntry(fromPath: resolvedPath)
        let searchDirs = LLMCatalog.searchDirectories(extraDir: parentDir)
        let tokenizerPath = LLMCatalog.findTokenizer(near: resolvedPath, entry: matchedEntry, searchDirs: searchDirs)

        let probedLLM = try? LLM.load(path: resolvedPath, tokenizerPath: tokenizerPath, checkHardware: false)
        let probedInfo = probedLLM?.info
        let hasEmbeddedTokenizer = (tokenizerPath == nil && probedLLM?.tokenizer != nil)

        let totalRAM = capabilities.totalMemoryBytes > 0 ? capabilities.totalMemoryBytes : LLMMemory.physicalMemoryBytes
        let resolvedFreeDisk = freeDiskBytes ?? capabilities.freeDiskBytes
        let estimatedFromSize: UInt64? = fileSize > 0
            ? UInt64(Double(fileSize) * 1.15) + 512 * 1_048_576
            : nil

        if let entry = matchedEntry {
            let localFile = ResolvedLLMFile(
                weightPath: resolvedPath,
                tokenizerPath: tokenizerPath,
                edition: detectedEdition,
                fileSizeBytes: fileSize
            )
            let fit = LLMCatalog.fit(for: entry, local: localFile, capabilities: capabilities)
            let activeDesc = entry.descriptor(for: detectedEdition == .desertAntSilver ? .silver : .standard)
            let compat = activeDesc?.checkCompatibility(on: capabilities, alreadyDownloaded: true)
            let compatSupported = compat?.isSupported ?? true
            let estMemory = estimatedFromSize ?? activeDesc?.estimatedMemoryBytes ?? entry.defaultEstimatedMemoryBytes
            let isDiffusion = probedInfo?.isDiffusion ?? entry.isDiffusion
            let backend = probedInfo?.backend.displayName
                ?? compat?.backend?.displayName
                ?? preferredBackendName(for: capabilities)

            var editionInfos: [LLMEditionInfo] = [
                LLMEditionInfo(
                    edition: detectedEdition.rawValue,
                    path: resolvedPath,
                    tokenizerPath: tokenizerPath,
                    sizeBytes: fileSize,
                    ramFit: fit.label.rawValue
                )
            ]
            let otherAvail = LLMCatalog.findLocalEditions(for: entry, extraDir: parentDir)
            if detectedEdition == .desertAntSilver,
               let std = otherAvail.standard,
               std.weightPath != resolvedPath {
                editionInfos.append(LLMEditionInfo(
                    edition: LLMEdition.desertAnt.rawValue,
                    path: std.weightPath,
                    tokenizerPath: std.tokenizerPath,
                    sizeBytes: std.fileSizeBytes,
                    ramFit: LLMCatalog.fit(for: entry, local: std, capabilities: capabilities).label.rawValue
                ))
            } else if detectedEdition == .desertAnt,
                      let sil = otherAvail.silver,
                      sil.weightPath != resolvedPath {
                editionInfos.append(LLMEditionInfo(
                    edition: LLMEdition.desertAntSilver.rawValue,
                    path: sil.weightPath,
                    tokenizerPath: sil.tokenizerPath,
                    sizeBytes: sil.fileSizeBytes,
                    ramFit: LLMCatalog.fit(for: entry, local: sil, capabilities: capabilities).label.rawValue
                ))
            }

            let card = LLMCard(
                id: entry.id,
                name: entry.displayName,
                summary: entry.summary,
                category: isDiffusion ? "diffusion-language-model" : "language-model",
                group: Group.llm.rawValue,
                edition: detectedEdition.rawValue,
                editions: editionInfos,
                aliases: entry.aliases,
                localPath: resolvedPath,
                tokenizerPath: tokenizerPath,
                approximateDownloadBytes: fileSize > 0 ? fileSize : entry.approximateDownloadBytes,
                estimatedMemoryBytes: estMemory,
                downloadable: entry.downloadableDescriptor(for: nil) != nil,
                ramFit: fit.label.rawValue,
                backend: backend,
                compatibilityReason: compat?.reason ?? fit.reason,
                machineMemoryBytes: totalRAM,
                freeDiskBytes: resolvedFreeDisk,
                diskFit: "downloaded",
                runnableHere: fit.label != .tooLarge && compatSupported,
                swiftSnippet: swiftSnippet(forLocalPath: resolvedPath, isDiffusion: isDiffusion)
            )
            return LocalLLMInspection(
                card: card,
                entry: entry,
                compat: compat,
                probedInfo: probedInfo,
                hasEmbeddedTokenizer: hasEmbeddedTokenizer,
                fileSizeBytes: fileSize
            )
        }

        let stem = URL(fileURLWithPath: resolvedPath).deletingPathExtension().lastPathComponent
        let isDiffusion = probedInfo?.isDiffusion ?? false
        let estMemory = estimatedFromSize ?? (512 * 1_048_576)
        let fit = LLMRamFit.classify(estimatedBytes: estMemory, totalMemoryBytes: totalRAM)
        let backend = probedInfo?.backend.displayName ?? preferredBackendName(for: capabilities)
        let summary: String
        if let info = probedInfo {
            let kind = info.isDiffusion ? "diffusion language model" : "language model"
            summary = "Local .antk \(kind) (\(info.layers) layers, \(info.width) width, \(info.maxPositions) context)."
        } else {
            summary = "Local .antk language model weights on disk."
        }
        let editionInfo = LLMEditionInfo(
            edition: detectedEdition.rawValue,
            path: resolvedPath,
            tokenizerPath: tokenizerPath,
            sizeBytes: fileSize,
            ramFit: fit.rawValue
        )
        let card = LLMCard(
            id: stem,
            name: stem,
            summary: summary,
            category: isDiffusion ? "diffusion-language-model" : "language-model",
            group: Group.llm.rawValue,
            edition: detectedEdition.rawValue,
            editions: [editionInfo],
            aliases: [],
            localPath: resolvedPath,
            tokenizerPath: tokenizerPath,
            approximateDownloadBytes: fileSize > 0 ? fileSize : nil,
            estimatedMemoryBytes: estMemory,
            downloadable: false,
            ramFit: fit.rawValue,
            backend: backend,
            compatibilityReason: nil,
            machineMemoryBytes: totalRAM,
            freeDiskBytes: resolvedFreeDisk,
            diskFit: "downloaded",
            runnableHere: fit != .tooLarge,
            swiftSnippet: swiftSnippet(forLocalPath: resolvedPath, isDiffusion: isDiffusion)
        )
        return LocalLLMInspection(
            card: card,
            entry: nil,
            compat: nil,
            probedInfo: probedInfo,
            hasEmbeddedTokenizer: hasEmbeddedTokenizer,
            fileSizeBytes: fileSize
        )
    }

    static func renderLocalLLMLines(
        _ inspection: LocalLLMInspection,
        palette p: Palette,
        width: Int = 84
    ) -> [String] {
        let card = inspection.card
        let isSilver = card.edition == LLMEdition.desertAntSilver.rawValue
        let isDiffusion = card.category == "diffusion-language-model"
        var lines: [String] = []
        let ruleWidth = min(max(60, width), 84)
        let badge = isSilver ? "  \(p.silverBadge())" : ""
        let headerRight = card.name == card.id ? "local .antk" : card.name
        lines.append("\(p.model(card.id))  \(p.dim(headerRight))\(badge)")
        lines.append(p.rule(ruleWidth))
        lines.append(contentsOf: wrap(card.summary, width: ruleWidth))
        lines.append("")

        func field(_ label: String, _ value: String) -> String {
            "  \(p.dim(label.padding(toLength: 13, withPad: " ", startingAt: 0)))\(value)"
        }

        func styleFit(_ f: LLMRamFit) -> String {
            switch f {
            case .fits: p.ok(f.rawValue)
            case .tight: p.warn(f.rawValue)
            case .tooLarge: p.err(f.rawValue)
            }
        }

        let fit = LLMRamFit(rawValue: card.ramFit) ?? .fits
        lines.append(field("Category", isDiffusion ? "diffusion language model" : "language model"))
        if !card.aliases.isEmpty {
            lines.append(field("Aliases", card.aliases.joined(separator: ", ")))
        }
        if let entry = inspection.entry, let upstream = entry.upstreamRepo {
            let pinned = entry.upstreamRevision.map { "\(upstream) @ \(String($0.prefix(10)))" } ?? upstream
            lines.append(field("Upstream", pinned))
        }
        lines.append(field("Edition", card.edition))

        let localPath = card.localPath ?? ""
        if inspection.fileSizeBytes > 0 {
            lines.append(field("Weights", "\(LLMMemory.formatBytes(inspection.fileSizeBytes))  ·  \(p.faint(localPath))"))
        } else {
            lines.append(field("Weights", p.faint(localPath)))
        }

        if let tok = card.tokenizerPath {
            lines.append(field("Tokenizer", p.faint(tok)))
        } else if inspection.hasEmbeddedTokenizer {
            lines.append(field("Tokenizer", p.ok("embedded in .antk")))
        } else {
            lines.append(field("Tokenizer", p.warn("none found beside .antk (place tokenizer.json in the same folder)")))
        }

        if let info = inspection.probedInfo {
            lines.append(field("Architecture", "\(info.layers) layers · \(info.width) width · \(info.vocab) vocab · \(info.maxPositions) context"))
        }

        lines.append(field("Footprint", "\(LLMMemory.formatBytes(card.estimatedMemoryBytes)) estimated memory"))

        if let compat = inspection.compat {
            switch compat {
            case .supported(let backend):
                lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary(backend: backend.displayName))  (\(styleFit(fit)))"))
                if let reason = card.compatibilityReason {
                    lines.append(field("Reason", fit == .tooLarge ? p.err(reason) : p.warn(reason)))
                }
            case .unsupported(let reason):
                lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary())  (\(p.err("unsupported")))"))
                lines.append(field("Reason", p.err(reason)))
            }
        } else {
            lines.append(field("Machine fit", "\(LLMMemory.hardwareSummary(backend: card.backend))  (\(styleFit(fit)))"))
        }

        if let free = card.freeDiskBytes {
            lines.append(field("Disk space", "\(LLMMemory.formatBytes(free)) free  (\(p.ok("local file")))"))
        }

        let me = Invocation.name
        let cliTarget = localPath.contains(" ") ? "\"\(localPath)\"" : localPath
        lines.append("")
        lines.append(p.heading("CLI quickstart"))
        lines.append(field("Chat", "\(me) chat \(cliTarget)"))
        if isDiffusion {
            lines.append(field("Run", "\(me) run \(cliTarget) --live-canvas \"Write quicksort in Swift\""))
        } else {
            lines.append(field("Run", "\(me) run \(cliTarget) \"Summarize these notes in 3 bullets\""))
        }
        lines.append(field("Bench", "\(me) bench \(cliTarget) --share"))
        lines.append(field("Serve", "\(me) serve \(cliTarget)"))

        lines.append("")
        lines.append(p.heading("Swift SDK"))
        for codeLine in card.swiftSnippet.split(separator: "\n", omittingEmptySubsequences: false) {
            lines.append("  \(codeLine)")
        }
        lines.append("")
        return lines
    }

    func run() throws {
        let out = Output(options: options)
        if !Self.looksLikeLocalPath(model) {
            if let llm = LLMCatalog.resolve(model) {
                let suffixEdition = LLMCatalog.parseModelSpec(model).edition
                emitLLMInfo(llm, edition: edition ?? (standard ? .standard : nil) ?? suffixEdition, out: out)
                return
            }
            if let m = Manifest.shared.model(model.lowercased()) {
                emitSpecialistInfo(m, out: out)
                return
            }
        }
        if let localAntkPath = try Self.resolveLocalAntkPath(model) {
            emitLocalLLMInfo(atPath: localAntkPath, out: out)
            return
        }
        throw ValidationError("No model named \(model). Try `\(Invocation.name) models`.")
    }

    private func emitSpecialistInfo(_ m: Model, out: Output) {
        let runner = Runners.runner(for: m.id)
        let downloaded = runner?.isDownloaded()
        let snippet = Self.swiftSnippet(forSpecialist: m)
        let runtimeLabels = Self.cleanRuntimeLabels(m.runtime)

        if out.isJSON {
            let sdks = m.sdks.compactMapValues { $0.status == .live ? $0.package : nil }
            out.emit(Card(
                id: m.id, name: m.name, tagline: m.tagline, summary: m.summary,
                category: m.category, group: Group.of(m).rawValue, lifecycle: m.lifecycle.rawValue,
                runtime: runtimeLabels, platforms: m.swiftPlatforms.map(\.rawValue),
                languages: m.languages?.count, variants: m.variants.map(\.id),
                weightsRepo: m.weights.repo, weightsRevision: m.weights.revision,
                weightsURL: m.weights.url, demo: m.demo?.page, sdks: sdks,
                runnableHere: runner != nil, downloaded: downloaded,
                swiftSnippet: snippet
            ))
            return
        }

        Brand.header(out)
        let p = out.palette
        let width = min(Terminal.columns, 84)
        out.line("\(p.model(m.id))  \(p.dim(m.name))")
        out.line(p.rule(width))
        out.line(p.dim(m.tagline))
        out.line()
        for line in wrap(m.summary, width: width) { out.line(line) }
        out.line()

        func field(_ label: String, _ value: String) {
            out.line("  \(p.dim(label.padding(toLength: 13, withPad: " ", startingAt: 0)))\(value)")
        }
        field("Category", m.category)
        field("Lifecycle", m.lifecycle.rawValue)
        if !runtimeLabels.isEmpty {
            field("Runtime", runtimeLabels.joined(separator: ", "))
        }
        if !m.swiftPlatforms.isEmpty {
            field("Platforms", m.swiftPlatforms.map(\.rawValue).joined(separator: ", "))
        }
        if let langs = m.languages?.count { field("Languages", "\(langs)") }
        if !m.variants.isEmpty {
            field("Variants", m.variants.map { $0.default ? "\($0.id) (default)" : $0.id }
                .joined(separator: ", "))
        }
        if let repo = m.weights.repo, let rev = m.weights.revision {
            field("Weights", "\(repo) @ \(rev)")
        }
        if let demo = m.demo?.page { field("Demo", demo) }

        out.line()
        let me = Invocation.name
        out.line(p.heading("CLI quickstart"))
        if let runner {
            let state = downloaded == true ? p.ok("downloaded") : p.dim("not downloaded yet, fetched on first run")
            field("Status", state)
            if downloaded != true {
                field("Pull", "\(me) pull \(m.id)")
            }
            field("Run", "\(me) \(m.id) \(runner.inputKind.placeholder)")
        } else if let reason = Runners.unavailable[m.id] {
            field("Status", p.dim(reason))
        } else if m.ships {
            field("Status", p.dim("no runner on this platform"))
        } else {
            field("Status", p.dim("no SDK ships this model yet, ask us about early access"))
        }

        if let snippet {
            out.line()
            out.line(p.heading("Swift SDK"))
            for codeLine in snippet.split(separator: "\n", omittingEmptySubsequences: false) {
                out.line("  \(codeLine)")
            }
        }
        out.line()
    }

    static func cleanRuntimeLabels(_ runtimes: [Runtime]) -> [String] {
        var out: [String] = []
        for rt in runtimes {
            let label = rt.label
            if !out.contains(label) {
                out.append(label)
            }
        }
        return out
    }

    private func emitLLMInfo(_ entry: CuratedLLM, edition: LLMEditionPreference?, out: Output) {
        let (card, avail, compat) = Self.buildLLMCard(for: entry, edition: edition)

        if out.isJSON {
            out.emit(card)
            return
        }

        Brand.header(out)
        for line in Self.renderLLMLines(for: entry, card: card, avail: avail, compat: compat, palette: out.palette, width: Terminal.columns) {
            out.line(line)
        }
    }

    private func emitLocalLLMInfo(atPath antkPath: String, out: Output) {
        let inspection = Self.buildLocalLLMCard(atPath: antkPath)
        if out.isJSON {
            out.emit(inspection.card)
            return
        }
        Brand.header(out)
        for line in Self.renderLocalLLMLines(inspection, palette: out.palette, width: Terminal.columns) {
            out.line(line)
        }
    }
}
