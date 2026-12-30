import ArgumentParser
import Foundation
import LLM

enum LLMRamFit: String, Sendable, Equatable, Encodable {
    case fits = "fits"
    case tight = "tight"
    case tooLarge = "too large"

    /// A guess from the file size against total RAM, only for a file the catalog doesn't know, which desert-ant-core
    /// has no public check for. Curated models take their label from `LLMCatalog.fit`, core's own check.
    static func classify(estimatedBytes: UInt64, totalMemoryBytes: UInt64) -> LLMRamFit {
        guard totalMemoryBytes > 0, estimatedBytes > 0 else { return .fits }
        let ratio = Double(estimatedBytes) / Double(totalMemoryBytes)
        if ratio <= 0.65 { return .fits }
        if ratio <= 0.88 { return .tight }
        return .tooLarge
    }
}

/// A model's fit label and core's reason for it: why it doesn't fit, or why it fits only at a smaller context.
struct LLMFit: Sendable, Equatable {
    let label: LLMRamFit
    let reason: String?
}

enum LLMEdition: String, Sendable, Equatable, Encodable {
    case desertAnt = "Desert Ant"
    case desertAntSilver = "Desert Ant Silver"

    var shortLabel: String {
        switch self {
        case .desertAnt: "Standard"
        case .desertAntSilver: "Silver"
        }
    }

    static func detect(fromPath path: String) -> LLMEdition {
        let name = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent.lowercased()
        if name.contains("silver") || parent.contains("silver") {
            return .desertAntSilver
        }
        return .desertAnt
    }
}

enum LLMEditionPreference: String, Sendable, Equatable, CaseIterable, ExpressibleByArgument {
    case silver
    case standard

    var edition: LLMEdition {
        switch self {
        case .silver: .desertAntSilver
        case .standard: .desertAnt
        }
    }
}

extension LLMDescriptor {
    var hasDownloadCoordinates: Bool {
        guard let repo, !repo.isEmpty,
              let revision, !revision.isEmpty,
              let file, !file.isEmpty else {
            return false
        }
        return true
    }

    var pinnedSHA256: String? {
        guard let sha256, !sha256.isEmpty else { return nil }
        return sha256
    }
}

struct CuratedLLM: Sendable, Equatable, Identifiable {
    let id: String
    let displayName: String
    let aliases: [String]
    let summary: String
    let chatFormat: LLMChatFormat
    let defaultEstimatedMemoryBytes: UInt64
    let descriptor: LLMDescriptor?
    let silverDescriptor: LLMDescriptor?
    let swiftDescriptorSymbol: String?
    let silverFileNames: [String]
    let standardFileNames: [String]
    let subdirs: [String]
    let tokenizerNames: [String]
    let isDiffusion: Bool
    let upstreamRepo: String?
    let upstreamRevision: String?

    init(
        id: String,
        displayName: String,
        aliases: [String],
        summary: String,
        chatFormat: LLMChatFormat,
        defaultEstimatedMemoryBytes: UInt64,
        descriptor: LLMDescriptor?,
        silverDescriptor: LLMDescriptor? = nil,
        swiftDescriptorSymbol: String? = nil,
        silverFileNames: [String],
        standardFileNames: [String],
        subdirs: [String],
        tokenizerNames: [String],
        isDiffusion: Bool = false,
        upstreamRepo: String? = nil,
        upstreamRevision: String? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.aliases = aliases
        self.summary = summary
        self.chatFormat = chatFormat
        self.defaultEstimatedMemoryBytes = defaultEstimatedMemoryBytes
        self.descriptor = descriptor
        self.silverDescriptor = silverDescriptor
        self.swiftDescriptorSymbol = swiftDescriptorSymbol
        self.silverFileNames = silverFileNames
        self.standardFileNames = standardFileNames
        self.subdirs = subdirs
        self.tokenizerNames = tokenizerNames
        self.isDiffusion = isDiffusion
        self.upstreamRepo = upstreamRepo
        self.upstreamRevision = upstreamRevision
    }

    /// The edition every command runs and downloads when the user names none. `--standard`, `--edition standard`
    /// or a `:standard` suffix picks the Standard file instead.
    var defaultEdition: LLMEditionPreference { .silver }

    /// The descriptor of one edition, with no stand-in: a model without a Silver descriptor has none for `.silver`.
    func descriptor(for edition: LLMEditionPreference?) -> LLMDescriptor? {
        switch edition ?? defaultEdition {
        case .silver:
            return silverDescriptor
        case .standard:
            return descriptor
        }
    }

    func downloadableDescriptor(for edition: LLMEditionPreference?) -> LLMDescriptor? {
        switch edition ?? defaultEdition {
        case .silver:
            return silverDescriptor?.hasDownloadCoordinates == true ? silverDescriptor : nil
        case .standard:
            return descriptor?.hasDownloadCoordinates == true ? descriptor : nil
        }
    }

    /// Whether `pull`, `serve` or `chat` can fetch this model with no edition named. A model that can't is offered
    /// only once its file is on disk.
    var canDownload: Bool { downloadableDescriptor(for: nil) != nil }

    /// Whether the model architecture natively supports image inputs.
    var supportsVision: Bool {
        switch id.lowercased() {
        case "gemma-4-e4b", "gemma-4-e2b", "diffusion-gemma-26b",
             "qwen3.5-4b", "qwen3.5-9b", "qwen4-35b-a3b", "ministral-3-3b":
            return true
        default:
            return false
        }
    }

    var approximateDownloadBytes: UInt64? {
        let bytes = descriptor(for: nil)?.approximateBytes ?? 0
        return bytes > 0 ? bytes : nil
    }
}

struct ResolvedLLMFile: Sendable, Equatable {
    let weightPath: String
    let tokenizerPath: String?
    let edition: LLMEdition
    let fileSizeBytes: UInt64
}

struct LocalModelAvailability: Sendable, Equatable {
    let silver: ResolvedLLMFile?
    let standard: ResolvedLLMFile?

    var preferred: ResolvedLLMFile? { silver ?? standard }
    var isAnyLocal: Bool { silver != nil || standard != nil }

    func resolved(for preference: LLMEditionPreference?) -> ResolvedLLMFile? {
        switch preference {
        case .silver: return silver
        case .standard: return standard
        case nil: return silver ?? standard
        }
    }

    var availableEditions: [LLMEdition] {
        var out: [LLMEdition] = []
        if silver != nil { out.append(.desertAntSilver) }
        if standard != nil { out.append(.desertAnt) }
        return out
    }
}

enum LLMCatalog {
    private static let gib: UInt64 = 1_073_741_824

    static let all: [CuratedLLM] = [
        CuratedLLM(
            id: "qwen4-35b-a3b",
            displayName: "Qwen4 35B-A3B",
            aliases: ["qwen4", "qwen4-35b", "qwen4-silver", "qwen4-35b-a3b-silver", "qwen4-35b-a3b-nl4"],
            summary: "Flagship model for complex reasoning, writing, and code.",
            chatFormat: .qwen4,
            defaultEstimatedMemoryBytes: 21 * gib,
            descriptor: .qwen4_35B_A3BStandard,
            silverDescriptor: .qwen4_35B_A3BSilver,
            swiftDescriptorSymbol: ".qwen4_35B_A3B",
            silverFileNames: [
                "qwen4-35b-a3b-silver.antk",
            ],
            standardFileNames: [
                "qwen4-35b-a3b.antk",
                "qwen4-x.antk",
                "qwen4-m3.antk",
            ],
            subdirs: ["qwen4-35b-a3b-silver", "qwen4-35b-a3b"],
            tokenizerNames: [
                "tokenizer.json",
                "tokenizer-compat/tokenizer.json",
                "qwen4-35b-a3b.tokenizer.json",
                "qwen4.tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "muse-glimmer-1.5",
            displayName: "Muse Glimmer 1.5",
            aliases: [
                "muse-glimmer",
                "muse-glimmer-15",
                "glimmer",
                "glimmer-1.5",
                "glimmer-15",
                "muse-glimmer-1.5-silver",
                "muse-glimmer-15-silver",
                "muse-glimmer-1.5-nv4",
            ],
            summary: "Strong 30B model for writing, analysis, and tool use.",
            chatFormat: .museGlimmer,
            defaultEstimatedMemoryBytes: 18_500_000_000,
            descriptor: .museGlimmer15Standard,
            silverDescriptor: .museGlimmer15Silver,
            swiftDescriptorSymbol: ".museGlimmer15",
            silverFileNames: [
                "muse-glimmer-1.5-silver.antk",
                "muse-glimmer-15-silver.antk",
            ],
            standardFileNames: [
                "muse-glimmer-1.5-nv4.antk",
                "muse-glimmer-1.5.antk",
                "muse-glimmer-15.antk",
            ],
            subdirs: ["muse-glimmer-1.5-silver", "muse-glimmer-1.5", "muse-glimmer-15"],
            tokenizerNames: [
                "tokenizer.json",
                "muse-glimmer-1.5.tokenizer.json",
            ],
            upstreamRepo: "meta-models/Muse-Glimmer-1.5-30B-NVFP4"
        ),
        CuratedLLM(
            id: "diffusion-gemma-26b",
            displayName: "DiffusionGemma 26B",
            aliases: [
                "diffusion-gemma",
                "diffusiongemma",
                "diffusion-gemma-26b-a4b",
                "diffusion-gemma-26b-nl4",
                "diffusion-gemma-26b-silver",
                "diffusiongemma-26b",
                "dg26b",
            ],
            summary: "Generates whole passages in parallel for fast drafting.",
            chatFormat: .gemma4,
            defaultEstimatedMemoryBytes: 15_100_000_000,
            descriptor: .diffusionGemma26BStandard,
            silverDescriptor: .diffusionGemma26BSilver,
            swiftDescriptorSymbol: ".diffusionGemma26B",
            silverFileNames: [
                "diffusion-gemma-26b-silver.antk",
                "diffusiongemma-26b-a4b-silver.antk",
                "diffusion-gemma-26b-nl3.antk",
                "diffusiongemma-26b-a4b-nl3.antk",
            ],
            standardFileNames: [
                "diffusion-gemma-26b.antk",
                "diffusion-gemma-26b-nl4.antk",
                "diffusiongemma-26b-a4b-nl4.antk",
            ],
            subdirs: ["diffusion-gemma-26b-silver", "diffusion-gemma-26b", "diffusiongemma-26b-a4b"],
            tokenizerNames: [
                "diffusion-gemma-26b.tokenizer.json",
                "diffusiongemma-26b-a4b.tokenizer.json",
                "tokenizer.json",
            ],
            isDiffusion: true,
            upstreamRepo: "google/diffusiongemma-26B-A4B-it",
            upstreamRevision: "cd40195554d3cfcb56f34b9adfb66efc790ed5b6"
        ),
        CuratedLLM(
            id: "inkling-2-mini",
            displayName: "Inkling-2-Mini",
            aliases: ["inkling", "inkling2", "inkling-2", "inkling-2-mini-silver"],
            summary: "Built for coding, debugging, and math.",
            chatFormat: .inkling,
            defaultEstimatedMemoryBytes: 12 * gib,
            descriptor: .inkling2MiniStandard,
            silverDescriptor: .inkling2MiniSilver,
            swiftDescriptorSymbol: ".inkling2Mini",
            silverFileNames: [
                "inkling-2-mini-silver.antk",
            ],
            standardFileNames: [
                "inkling-2-mini.antk",
                "inkling2-mini-nv4-nl4.antk",
            ],
            subdirs: ["inkling-2-mini-silver", "inkling-2-mini"],
            tokenizerNames: [
                "inkling-2-mini.tokenizer.json",
                "tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "qwen3.5-9b",
            displayName: "Qwen3.5 9B",
            aliases: ["qwen35-9b", "qwen3.5-9b-silver", "qwen35-9b-silver", "qwen3.5-9b-nl4", "qwen35-9b-nl4"],
            summary: "Balanced everyday model for writing, research, and code.",
            chatFormat: .chatML,
            defaultEstimatedMemoryBytes: 6_200_000_000,
            descriptor: .qwen35_9BStandard,
            silverDescriptor: .qwen35_9BSilver,
            swiftDescriptorSymbol: ".qwen35_9B",
            silverFileNames: [
                "qwen3.5-9b-silver.antk",
                "qwen35-9b-silver.antk",
            ],
            standardFileNames: [
                "qwen3.5-9b.antk",
                "qwen3.5-9b-nl4.antk",
                "qwen35-9b-nl4.antk",
            ],
            subdirs: ["qwen3.5-9b-silver", "qwen3.5-9b", "qwen35-9b"],
            tokenizerNames: [
                "qwen3.5-9b.tokenizer.json",
                "qwen35-9b.tokenizer.json",
                "tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "gemma-4-e4b",
            displayName: "Gemma 4 E4B",
            aliases: ["gemma4-e4b", "gemma4-4b", "gemma-4-e4b-silver", "gemma4-e4b-nl4"],
            summary: "Compact 4B model for everyday chat and vision.",
            chatFormat: .gemma4,
            defaultEstimatedMemoryBytes: 5_500_000_000,
            descriptor: .gemma4E4BStandard,
            silverDescriptor: .gemma4E4BSilver,
            swiftDescriptorSymbol: ".gemma4E4B",
            silverFileNames: [
                "gemma-4-e4b-silver.antk",
                "gemma4-e4b-silver.antk",
            ],
            standardFileNames: [
                "gemma-4-e4b.antk",
                "gemma4-e4b-nl4.antk",
            ],
            subdirs: ["gemma-4-e4b-silver", "gemma-4-e4b", "gemma4-e4b"],
            tokenizerNames: [
                "gemma4-e4b.tokenizer.json",
                "gemma-4-e4b.tokenizer.json",
                "tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "qwen3.5-4b",
            displayName: "Qwen3.5 4B",
            aliases: ["qwen35-4b", "qwen35", "qwen3.5-4b-silver", "qwen35-4b-silver", "qwen35-4b-nl4", "qwen3.5-4b-nl4"],
            summary: "Quick 4B model for fast answers and code.",
            chatFormat: .chatML,
            defaultEstimatedMemoryBytes: 2_900_000_000,
            descriptor: .qwen35_4BStandard,
            silverDescriptor: .qwen35_4BSilver,
            swiftDescriptorSymbol: ".qwen35_4B",
            silverFileNames: [
                "qwen3.5-4b-silver.antk",
                "qwen35-4b-silver.antk",
            ],
            standardFileNames: [
                "qwen3.5-4b.antk",
                "qwen35-4b-nl4.antk",
            ],
            subdirs: ["qwen3.5-4b-silver", "qwen3.5-4b", "qwen35-4b"],
            tokenizerNames: [
                "qwen35-4b.tokenizer.json",
                "qwen3.5-4b.tokenizer.json",
                "tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "ministral-3-3b",
            displayName: "Ministral 3 3B",
            aliases: ["ministral", "ministral3", "ministral3-3b", "ministral-3-3b-silver", "ministral3-3b-nl4"],
            summary: "Lightweight 3B model for instant text and vision replies.",
            chatFormat: .mistral,
            defaultEstimatedMemoryBytes: 2_400_000_000,
            descriptor: .ministral3_3BStandard,
            silverDescriptor: .ministral3_3BSilver,
            swiftDescriptorSymbol: ".ministral3_3B",
            silverFileNames: [
                "ministral-3-3b-silver.antk",
                "ministral3-3b-silver.antk",
            ],
            standardFileNames: [
                "ministral-3-3b.antk",
                "ministral3-3b-nl4.antk",
            ],
            subdirs: ["ministral-3-3b-silver", "ministral-3-3b", "ministral3-3b"],
            tokenizerNames: [
                "ministral3-3b.tokenizer.json",
                "ministral-3-3b.tokenizer.json",
                "tokenizer.json",
            ]
        ),
        CuratedLLM(
            id: "gemma-4-e2b",
            displayName: "Gemma 4 E2B",
            aliases: ["gemma4-e2b", "gemma4-2b", "gemma4", "gemma-4-e2b-silver", "gemma4-e2b-nl4"],
            summary: "Smallest model for instant replies on tight memory.",
            chatFormat: .gemma4,
            defaultEstimatedMemoryBytes: 4_000_000_000,
            descriptor: .gemma4E2BStandard,
            silverDescriptor: .gemma4E2BSilver,
            swiftDescriptorSymbol: ".gemma4E2B",
            silverFileNames: [
                "gemma-4-e2b-silver.antk",
                "gemma4-e2b-silver.antk",
            ],
            standardFileNames: [
                "gemma-4-e2b.antk",
                "gemma4-e2b-nl4.antk",
            ],
            subdirs: ["gemma-4-e2b-silver", "gemma-4-e2b", "gemma4-e2b"],
            tokenizerNames: [
                "gemma4-e2b.tokenizer.json",
                "gemma-4-e2b.tokenizer.json",
                "tokenizer.json",
            ]
        ),
    ]

    /// Parses optional `:silver` or `:standard` suffix, e.g. `qwen4:standard`.
    static func parseModelSpec(_ raw: String) -> (query: String, edition: LLMEditionPreference?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.hasSuffix(".antk"), let colon = trimmed.lastIndex(of: ":") else {
            return (trimmed, nil)
        }
        let base = String(trimmed[..<colon])
        let suffix = String(trimmed[trimmed.index(after: colon)...]).lowercased()
        if let pref = LLMEditionPreference(rawValue: suffix), !base.isEmpty {
            return (base, pref)
        }
        return (trimmed, nil)
    }

    /// Standalone CLI and Ant Stride companion models pinned in `stride-manifest.json`
    /// (distributed directly from public Hugging Face repositories without an SDK binding).
    static let companionModels: [CuratedLLM] = {
        guard let data = Embedded.strideManifest.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [[String: Any]] else {
            return []
        }
        return models.compactMap { entry -> CuratedLLM? in
            guard let id = entry["id"] as? String,
                  let name = entry["name"] as? String else { return nil }
            let summary = (entry["tagline"] as? String) ?? (entry["summary"] as? String) ?? ""
            let weights = entry["weights"] as? [String: Any] ?? [:]
            let upstream = entry["upstream"] as? [String: Any] ?? [:]
            let runtime = entry["runtime"] as? [String: Any] ?? [:]
            let tokenizer = entry["tokenizer"] as? [String: Any] ?? [:]
            let familyStr = (entry["family"] as? String ?? "qwen35").lowercased()
            let repo = weights["repo"] as? String
            let revision = weights["revision"] as? String
            let file = weights["file"] as? String
            let sha256 = weights["sha256"] as? String
            let bytes = (weights["bytes"] as? NSNumber)?.uint64Value ?? 0
            let estMem = (runtime["estimatedMemoryBytes"] as? NSNumber)?.uint64Value ?? max(bytes, 1_600_000_000)
            let minMem = (runtime["minimumMemoryBytes"] as? NSNumber)?.uint64Value ?? max(estMem, 2_147_483_648)
            let maxPos = (runtime["maxPositions"] as? NSNumber)?.intValue ?? 262_144
            let tokFile = (tokenizer["file"] as? String) ?? "tokenizer.json"
            let upstreamModel = upstream["model"] as? String
            let upstreamRev = upstream["revision"] as? String
            let upstreamLic = (upstream["license"] as? String) ?? "Apache-2.0"

            let chatFormat: LLMChatFormat = familyStr == "gemma4" ? .gemma4 : .chatML
            let descriptor = LLMDescriptor(
                id: id,
                displayName: name,
                family: familyStr == "gemma4" ? .gemma4 : .qwen35,
                origin: .desertAnt,
                upstreamModel: upstreamModel,
                upstreamLicense: upstreamLic,
                repo: repo,
                revision: revision,
                file: file,
                sha256: sha256,
                chatFormat: chatFormat,
                tokenizerFile: tokFile,
                approximateBytes: bytes,
                estimatedMemoryBytes: estMem,
                minimumMemoryBytes: minMem,
                maxPositions: maxPos
            )
            let baseName = file.map { ($0 as NSString).lastPathComponent } ?? "\(id).antk"
            let aliases: [String] = id == "ant-scout"
                ? ["scout", "desert-ant-scout", "ant-scout-nl4"]
                : []
            return CuratedLLM(
                id: id,
                displayName: name,
                aliases: aliases,
                summary: summary,
                chatFormat: chatFormat,
                defaultEstimatedMemoryBytes: estMem,
                descriptor: descriptor,
                silverDescriptor: descriptor,
                swiftDescriptorSymbol: nil,
                silverFileNames: [baseName],
                standardFileNames: [baseName],
                subdirs: [id, "ant"],
                tokenizerNames: [tokFile, "tokenizer.json"],
                upstreamRepo: upstreamModel,
                upstreamRevision: upstreamRev
            )
        }
    }()

    static func resolve(_ query: String) -> CuratedLLM? {
        let (base, _) = parseModelSpec(query)
        let normalized = base.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !normalized.isEmpty else { return nil }
        for entry in all + companionModels {
            if entry.id == normalized { return entry }
            if entry.aliases.contains(normalized) { return entry }
        }
        return nil
    }

    /// Short role tag shown in interactive pickers so quality tier and size are clear at a glance.
    static func roleLabel(for id: String) -> String {
        switch id {
        case "qwen4-35b-a3b": "flagship all-rounder"
        case "muse-glimmer-1.5": "writing & agents"
        case "inkling-2-mini": "code & math"
        case "diffusion-gemma-26b": "fast parallel writer"
        case "qwen3.5-9b": "everyday 9B"
        case "gemma-4-e4b": "everyday 4B"
        case "qwen3.5-4b": "fast 4B"
        case "ministral-3-3b": "instant 3B"
        case "gemma-4-e2b": "smallest 2B"
        case "ant-scout": "2B CLI companion"
        default: "local LLM"
        }
    }

    /// Returns all curated LLMs that currently have local weights cached.
    static func cachedModels(extraDir: String? = nil) -> [(entry: CuratedLLM, availability: LocalModelAvailability)] {
        all.compactMap { entry in
            let avail = findLocalEditions(for: entry, extraDir: extraDir)
            return avail.isAnyLocal ? (entry, avail) : nil
        }
    }

    /// Fuzzy-matches a mistyped model id against curated ids and aliases.
    static func suggestMatches(for rawQuery: String, limit: Int = 3) -> [CuratedLLM] {
        let (base, _) = parseModelSpec(rawQuery)
        let norm = base.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        guard !norm.isEmpty else { return [] }

        var scored: [(entry: CuratedLLM, score: Int)] = []
        for entry in all {
            let candidates = [entry.id] + entry.aliases
            var best = Int.max
            for cand in candidates {
                if cand.hasPrefix(norm) || norm.hasPrefix(cand) {
                    best = min(best, 1)
                } else if cand.contains(norm) || norm.contains(cand) {
                    best = min(best, 2)
                } else {
                    let dist = levenshtein(norm, cand)
                    let maxAllowed = max(2, min(norm.count, cand.count) / 2)
                    if dist <= maxAllowed {
                        best = min(best, dist + 2)
                    }
                }
            }
            if best < Int.max {
                scored.append((entry, best))
            }
        }
        return scored
            .sorted { a, b in a.score != b.score ? a.score < b.score : a.entry.id < b.entry.id }
            .prefix(limit)
            .map(\.entry)
    }

    private static func levenshtein(_ a: String, _ b: String) -> Int {
        let lhs = Array(a)
        let rhs = Array(b)
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        var prev = Array(0...rhs.count)
        var curr = Array(repeating: 0, count: rhs.count + 1)
        for i in 1...lhs.count {
            curr[0] = i
            for j in 1...rhs.count {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[rhs.count]
    }

    static func inferEntry(fromPath path: String) -> CuratedLLM? {
        let lower = URL(fileURLWithPath: path).lastPathComponent.lowercased()
        if lower.contains("diffusion-gemma") || lower.contains("diffusiongemma") { return resolve("diffusion-gemma-26b") }
        if lower.contains("qwen4") { return resolve("qwen4-35b-a3b") }
        if lower.contains("inkling") { return resolve("inkling-2-mini") }
        if lower.contains("qwen3.5-9b") || lower.contains("qwen35-9b") { return resolve("qwen3.5-9b") }
        if lower.contains("gemma-4-e4b") || lower.contains("gemma4-e4b") { return resolve("gemma-4-e4b") }
        if lower.contains("qwen3.5-4b") || lower.contains("qwen35-4b") { return resolve("qwen3.5-4b") }
        if lower.contains("ministral") { return resolve("ministral-3-3b") }
        if lower.contains("gemma-4-e2b") || lower.contains("gemma4-e2b") { return resolve("gemma-4-e2b") }
        return nil
    }

    /// What separates the folders in `DAL_LLM_DIR`, as in `PATH`: `;` on Windows, where `:` follows the drive letter.
    #if os(Windows)
    static let pathListSeparator: Character = ";"
    #else
    static let pathListSeparator: Character = ":"
    #endif

    /// `extraDir` (`--model-dir`), the cache root and the home cache are one folder each and are never split;
    /// only the `DAL_LLM_DIR` and `DAL_LLM_MODELS_DIR` lists are.
    static func searchDirectories(
        extraDir: String? = nil,
        env: [String: String] = ProcessInfo.processInfo.environment,
        listSeparator: Character = pathListSeparator
    ) -> [String] {
        var dirs: [String] = []
        func add(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            let expanded = NSString(string: raw).expandingTildeInPath
            if !expanded.isEmpty, !dirs.contains(expanded) {
                dirs.append(expanded)
            }
        }
        func addList(_ raw: String?) {
            guard let raw else { return }
            for part in raw.split(separator: listSeparator) { add(String(part)) }
        }
        add(extraDir)
        addList(env["DAL_LLM_DIR"])
        addList(env["DAL_LLM_MODELS_DIR"])
        let envCache = env["DESERTANT_CACHE"].flatMap { $0.isEmpty ? nil : $0 }
        add(envCache ?? CacheLocation.root)
        add(((userHomeDirectory() as NSString).appendingPathComponent(".cache") as NSString)
            .appendingPathComponent("desert-ant-models"))
        return dirs
    }

    static func findLocal(
        for entry: CuratedLLM,
        edition: LLMEditionPreference? = nil,
        extraDir: String? = nil
    ) -> ResolvedLLMFile? {
        findLocalEditions(for: entry, extraDir: extraDir).resolved(for: edition)
    }

    static func findLocalEditions(for entry: CuratedLLM, extraDir: String? = nil) -> LocalModelAvailability {
        let fm = FileManager.default
        let dirs = searchDirectories(extraDir: extraDir)

        var probeDirs: [String] = []
        for base in dirs {
            if !probeDirs.contains(base) { probeDirs.append(base) }
            for sub in entry.subdirs {
                let subPath = (base as NSString).appendingPathComponent(sub)
                if !probeDirs.contains(subPath) { probeDirs.append(subPath) }
            }
        }
        for desc in [entry.silverDescriptor, entry.descriptor].compactMap({ $0 }) {
            if let repo = desc.repo, let rev = desc.revision {
                let cacheModelDir = ((CacheLocation.root as NSString).appendingPathComponent(repo) as NSString)
                    .appendingPathComponent(rev)
                let antDir = (cacheModelDir as NSString).appendingPathComponent("ant")
                if !probeDirs.contains(antDir) { probeDirs.append(antDir) }
                if !probeDirs.contains(cacheModelDir) { probeDirs.append(cacheModelDir) }
            }
        }

        func probe(names: [String], wantSilver: Bool) -> ResolvedLLMFile? {
            for name in names {
                for dir in probeDirs {
                    let path = (dir as NSString).appendingPathComponent(name)
                    if fm.fileExists(atPath: path) {
                        return ResolvedLLMFile(
                            weightPath: path,
                            tokenizerPath: findTokenizer(near: path, entry: entry, searchDirs: dirs),
                            edition: wantSilver ? .desertAntSilver : .desertAnt,
                            fileSizeBytes: fileSize(path)
                        )
                    }
                }
            }
            for dir in probeDirs {
                guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                let matching = items.filter { $0.hasSuffix(".antk") }.sorted().filter { file in
                    guard inferEntry(fromPath: file)?.id == entry.id else { return false }
                    let isSilver = LLMEdition.detect(fromPath: (dir as NSString).appendingPathComponent(file)) == .desertAntSilver
                    return isSilver == wantSilver
                }
                if let first = matching.first {
                    let path = (dir as NSString).appendingPathComponent(first)
                    return ResolvedLLMFile(
                        weightPath: path,
                        tokenizerPath: findTokenizer(near: path, entry: entry, searchDirs: dirs),
                        edition: wantSilver ? .desertAntSilver : .desertAnt,
                        fileSizeBytes: fileSize(path)
                    )
                }
            }
            return nil
        }

        return LocalModelAvailability(
            silver: probe(names: entry.silverFileNames, wantSilver: true),
            standard: probe(names: entry.standardFileNames, wantSilver: false)
        )
    }

    static func findTokenizer(near weightPath: String, entry: CuratedLLM?, searchDirs: [String]) -> String? {
        let fm = FileManager.default
        let weightURL = URL(fileURLWithPath: weightPath)
        let dir = weightURL.deletingLastPathComponent().path
        let parentDir = weightURL.deletingLastPathComponent().deletingLastPathComponent().path
        let stem = weightURL.deletingPathExtension().lastPathComponent

        let immediate = [
            (dir as NSString).appendingPathComponent("tokenizer.json"),
            (dir as NSString).appendingPathComponent("\(stem).tokenizer.json"),
            (dir as NSString).appendingPathComponent("tokenizer-compat/tokenizer.json"),
            (parentDir as NSString).appendingPathComponent("tokenizer.json"),
        ]
        for candidate in immediate where fm.fileExists(atPath: candidate) {
            return candidate
        }

        guard let entry else { return nil }
        for base in searchDirs {
            for name in entry.tokenizerNames {
                let direct = (base as NSString).appendingPathComponent(name)
                if fm.fileExists(atPath: direct) { return direct }
            }
            for sub in entry.subdirs {
                let subDir = (base as NSString).appendingPathComponent(sub)
                for name in entry.tokenizerNames {
                    let candidate = (subDir as NSString).appendingPathComponent(name)
                    if fm.fileExists(atPath: candidate) { return candidate }
                }
            }
        }
        return nil
    }

    /// How the curated model fits this machine, from desert-ant-core's own check, the one `LLM.load` runs:
    /// `checkCompatibility` at `.auto`, the way `da` loads it. Too large when core refuses it, or when `.auto` would
    /// leave the GPU for the CPU because the GPU can't hold it, with core's reason. Tight when core fits it on a
    /// discrete GPU only at a smaller context than the default. Fits otherwise, saying so when part of the model stays
    /// in memory the GPU shares with the system.
    static func fit(
        for entry: CuratedLLM,
        edition: LLMEditionPreference? = nil,
        capabilities: LLMDeviceCapabilities
    ) -> LLMFit {
        guard let descriptor = entry.descriptor(for: edition) else { return LLMFit(label: .fits, reason: nil) }
        return fit(of: descriptor, on: capabilities)
    }

    static func fit(for entry: CuratedLLM, local: ResolvedLLMFile?, capabilities: LLMDeviceCapabilities) -> LLMFit {
        fit(for: entry, edition: local.map { $0.edition == .desertAntSilver ? .silver : .standard }, capabilities: capabilities)
    }

    static func fit(of descriptor: LLMDescriptor, on capabilities: LLMDeviceCapabilities) -> LLMFit {
        switch descriptor.checkCompatibility(on: capabilities, alreadyDownloaded: true) {
        case .unsupported(let reason):
            return LLMFit(label: .tooLarge, reason: reason)
        case .supported(.cpu):
            let autoUsesGPU = capabilities.hasMetal || capabilities.hasCUDA
                || (capabilities.hasVulkan && !capabilities.autoSkipsVulkan)
            if autoUsesGPU,
               case .unsupported(let reason) = descriptor.checkCompatibility(
                   on: capabilities, preferredBackend: .gpu, alreadyDownloaded: true) {
                return LLMFit(label: .tooLarge, reason: reason)
            }
            return LLMFit(label: .fits, reason: nil)
        case .supported(let backend):
            let cap = descriptor.maxPositions > 0 ? descriptor.maxPositions : Int.max
            let defaultContext = min(
                LLM.recommendedDefaultContext(for: descriptor.family, maxPositions: cap, capabilities: capabilities), cap)
            let context = descriptor.loadContext(on: capabilities, backend: backend)
            guard context < defaultContext else {
                if let host = descriptor.hostMemoryBytes(on: capabilities, backend: backend, context: context), host > 0 {
                    return LLMFit(
                        label: .fits,
                        reason: "Runs on the \(backend.displayName) GPU, with about \(LLMMemory.formatBytes(host)) of its experts in host memory on the CPU"
                    )
                }
                return LLMFit(label: .fits, reason: nil)
            }
            return LLMFit(
                label: .tight,
                reason: "Runs at a context of \(context) tokens, not the default \(defaultContext), to fit this \(backend.displayName) GPU's memory"
            )
        }
    }

    static func defaultLocalModel(
        edition: LLMEditionPreference? = nil,
        extraDir: String? = nil
    ) -> (CuratedLLM, ResolvedLLMFile)? {
        let preferredOrder = [
            "qwen3.5-4b",
            "ministral-3-3b",
            "gemma-4-e2b",
            "gemma-4-e4b",
            "qwen3.5-9b",
            "inkling-2-mini",
            "diffusion-gemma-26b",
            "qwen4-35b-a3b",
        ]
        for id in preferredOrder {
            if let entry = resolve(id),
               let found = findLocal(for: entry, edition: edition, extraDir: extraDir) {
                return (entry, found)
            }
        }
        return nil
    }

    static func fileSize(_ path: String) -> UInt64 {
        // attributesOfItem describes a symbolic link itself, so measure what it points to.
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: target),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.uint64Value
    }
}
