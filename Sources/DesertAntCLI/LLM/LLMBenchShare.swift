import Foundation
#if os(macOS)
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
#endif

enum LLMBenchShare {
    enum SaveFormat: String, Sendable, Equatable {
        case png
        case svg
        case md
        case json
    }

    struct ShareOutcome: Sendable, Equatable {
        let savedPath: String?
        let savedFormat: SaveFormat?
        let copiedToClipboard: Bool
        let clipboardNote: String?
    }

    static let logicalWidth = 1200
    static let logicalHeight = 630

    // Desert Ant Labs Brand v2 Tokens (`brand/packages/web/css/tokens.css`)
    private static let hexCream = "#fbfaf4"
    private static let hexCardSurface = "#ffffff"
    private static let hexCreamDark = "#f2f1eb"
    private static let hexTealTint = "#e5eceb"
    private static let hexHairline = "rgba(14, 17, 19, 0.12)"
    private static let hexBorderDefault = "rgba(14, 17, 19, 0.2)"
    private static let hexInk = "#0e1113"
    private static let hexTeal = "#1c525d"
    private static let hexMist = "#57606a"
    private static let hexRival = "#b8bcba"
    private static let hexTrack = "#e9e8e0"

    static func chipSlug(from chipName: String = LLMMemory.chipName()) -> String {
        let lowered = chipName.lowercased()
            .replacingOccurrences(of: "apple ", with: "")
        var slug = ""
        var prevDash = false
        for ch in lowered {
            if ch.isLetter || ch.isNumber {
                slug.append(ch)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "local" : slug
    }

    static func modelSlug(from modelID: String) -> String {
        var slug = ""
        var prevDash = false
        for ch in modelID.lowercased() {
            if ch.isLetter || ch.isNumber {
                slug.append(ch)
                prevDash = false
            } else if !prevDash && !slug.isEmpty {
                slug.append("-")
                prevDash = true
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug.isEmpty ? "model" : slug
    }

    #if !os(macOS)
    /// Draws an SVG card as a PNG at twice its size, the scale of the macOS card, with
    /// ffmpeg's librsvg decoder, since Linux and Windows have no CoreGraphics.
    static func rasterizeSVG(_ svg: String) throws -> Data {
        guard let ffmpeg = SearchPath.find("ffmpeg", in: SearchPath.current) else {
            throw RunError("A PNG card needs ffmpeg on this platform. Install ffmpeg with \(FFmpeg.installHint), or save as .svg.")
        }
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("desertant-card-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let input = scratch.appendingPathComponent("card.svg")
        let output = scratch.appendingPathComponent("card.png")
        try Data(svg.utf8).write(to: input)
        var arguments = ["-hide_banner", "-loglevel", "error", "-y"]
        if let width = svgWidth(svg) {
            arguments += ["-width", String(width * 2)]
        }
        arguments += ["-i", input.path, "-frames:v", "1", output.path]
        do {
            try FFmpeg.run(ffmpeg, arguments, file: output.path, writing: true)
        } catch {
            throw RunError("ffmpeg could not draw the PNG card. It needs ffmpeg built with librsvg; save as .svg instead.")
        }
        return try Data(contentsOf: output)
    }
    #endif

    /// The width attribute of an SVG's root element, in pixels.
    static func svgWidth(_ svg: String) -> Int? {
        guard let open = svg.range(of: "<svg"),
              let close = svg[open.upperBound...].firstIndex(of: ">") else { return nil }
        let tag = svg[open.upperBound..<close]
        guard let attr = tag.range(of: " width=\"") else { return nil }
        let digits = tag[attr.upperBound...].prefix(while: \.isNumber)
        return Int(digits)
    }

    static func defaultExtension() -> String {
        #if os(macOS)
        return "png"
        #else
        return "svg"
        #endif
    }

    static func defaultCardFilename(modelID: String, chipName: String = LLMMemory.chipName(), ext: String? = nil) -> String {
        let fileExt = ext ?? defaultExtension()
        return "desert-ant-bench-\(modelSlug(from: modelID))-\(chipSlug(from: chipName)).\(fileExt)"
    }

    static func defaultCardPath(modelID: String, chipName: String = LLMMemory.chipName()) -> String {
        let filename = defaultCardFilename(modelID: modelID, chipName: chipName)
        let downloads = (userHomeDirectory() as NSString).appendingPathComponent("Downloads")
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: downloads, isDirectory: &isDir), isDir.boolValue {
            return (downloads as NSString).appendingPathComponent(filename)
        }
        let cwd = FileManager.default.currentDirectoryPath
        return (cwd as NSString).appendingPathComponent(filename)
    }

    static func resolveSaveTarget(
        rawPath: String,
        modelID: String,
        chipName: String = LLMMemory.chipName()
    ) throws -> (path: String, format: SaveFormat) {
        let expanded = NSString(string: rawPath).expandingTildeInPath
        var isDir: ObjCBool = false
        let existsAsDir = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir) && isDir.boolValue
        let ext = URL(fileURLWithPath: expanded).pathExtension.lowercased()

        if existsAsDir || expanded.hasSuffix("/") || ext.isEmpty {
            let dirPath = expanded.hasSuffix("/") ? String(expanded.dropLast()) : expanded
            let fileExt = defaultExtension()
            let filePath = (dirPath as NSString).appendingPathComponent(
                defaultCardFilename(modelID: modelID, chipName: chipName, ext: fileExt)
            )
            let format: SaveFormat = fileExt == "png" ? .png : .svg
            return (filePath, format)
        }

        switch ext {
        case "png":
            return (expanded, .png)
        case "svg":
            return (expanded, .svg)
        case "md", "markdown":
            return (expanded, .md)
        case "json":
            return (expanded, .json)
        default:
            throw RunError("Unsupported save format '.\(ext)'. Use .png, .svg, .md, or .json.")
        }
    }

    static func reproduceCommand(
        modelID: String,
        edition: LLMEdition,
        promptTokens: Int,
        genTokens: Int,
        runs: Int,
        compare: Bool,
        backend: String
    ) -> String {
        var parts = ["da", "bench", modelID]
        if edition == .desertAnt {
            parts.append("--standard")
        }
        if promptTokens != 512 {
            parts += ["-p", "\(promptTokens)"]
        }
        if genTokens != 128 {
            parts += ["-g", "\(genTokens)"]
        }
        if runs > 1 {
            parts += ["--runs", "\(runs)"]
        }
        if compare {
            parts.append("--compare")
        }
        if backend == "CPU" {
            parts += ["--backend", "cpu"]
        }
        parts.append("--share")
        return parts.joined(separator: " ")
    }

    static func save(
        report: Bench.Report,
        edition: LLMEdition,
        reproduceCmd: String,
        toPath rawPath: String?
    ) throws -> (path: String, format: SaveFormat) {
        let target: (path: String, format: SaveFormat)
        if let rawPath {
            target = try resolveSaveTarget(rawPath: rawPath, modelID: report.model)
        } else {
            let path = defaultCardPath(modelID: report.model)
            let format: SaveFormat = defaultExtension() == "png" ? .png : .svg
            target = (path, format)
        }

        let parentDir = URL(fileURLWithPath: target.path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        switch target.format {
        case .png:
            #if os(macOS)
            let data = try renderPNG(report: report, edition: edition, reproduceCmd: reproduceCmd)
            #else
            let data = try rasterizeSVG(renderSVG(report: report, edition: edition, reproduceCmd: reproduceCmd))
            #endif
            try data.write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .svg:
            let svg = renderSVG(report: report, edition: edition, reproduceCmd: reproduceCmd)
            try Data(svg.utf8).write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .md:
            let md = renderMarkdown(report: report, edition: edition, reproduceCmd: reproduceCmd)
            try Data(md.utf8).write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(report)
            try data.write(to: URL(fileURLWithPath: target.path), options: .atomic)
        }

        return target
    }

    // MARK: - Multi-Model Scorecard (`da bench --all`)

    static func renderMultiMarkdown(reports: [Bench.Report], reproduceCmd: String) -> String {
        var lines: [String] = []
        let hw = reports.first.map { $0.system.pillSummary(backend: $0.backend) } ?? LLMMemory.hardwareSummary()
        let memCol = reports.first.map { processMemoryMarkdownLabel(for: $0.system) } ?? "Dirty memory"
        lines.append("**Desert Ant Labs: Local LLM Scorecard** · \(hw)")
        lines.append("")
        lines.append("| Model | Edition | Write speed | Prompt read | First token | \(memCol) |")
        lines.append("| --- | --- | ---: | ---: | ---: | ---: |")
        for r in reports {
            lines.append("| **\(r.displayName)** | \(r.edition) | **\(formatRate(r.tgTokPerSec)) tok/s** | \(formatRate(r.ppTokPerSec)) tok/s | \(formatLatency(r.ttftMs)) | \(LLMMemory.formatBytes(r.peakDirtyMemoryBytes)) |")
        }
        lines.append("")
        lines.append("Reproduce: `\(reproduceCmd)`")
        lines.append("More at https://desertant.com")
        return lines.joined(separator: "\n") + "\n"
    }

    static func renderMultiSVG(reports: [Bench.Report]) -> String {
        let sansFont = "'Inclusive Sans', 'Helvetica Neue', Helvetica, Arial, system-ui, sans-serif"
        let monoFont = "'JetBrains Mono', SFMono-Regular, ui-monospace, Menlo, monospace"
        let visible = Array(reports.prefix(8))
        let rowHeight = 52
        let tableTop = 212
        let height = max(560, tableTop + visible.count * rowHeight + 96)
        let rawPill = visible.first.map { $0.system.compactPillSummary(backend: $0.backend, maxChars: 72) } ?? LLMMemory.hardwareSummary()
        let pillText = fit(rawPill, maxChars: 72)
        let memColTitle = visible.first.map { processMemoryColumnTitle(for: $0.system, compact: true) } ?? "DIRTY RAM"
        let hwWidth = max(200, min(620, Int((Double(pillText.count) * 7.8).rounded()) + 32))
        let hwX = 1152 - hwWidth
        let maxTG = max(1.0, visible.map(\.tgTokPerSec).max() ?? 1.0)

        var svg: [String] = []
        svg.append("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1200 \(height)" width="1200" height="\(height)">
          <defs>
            <style>
              .sans { font-family: \(sansFont); }
              .mono { font-family: \(monoFont); }
              .lockup { font-family: "Inclusive Sans", Helvetica, Arial, sans-serif; font-weight: 600; font-size: 32px; letter-spacing: -0.04em; fill: #0E1113; }
            </style>
          </defs>
          <rect width="1200" height="\(height)" fill="\(hexCream)"/>
          <rect x="16" y="16" width="1168" height="\(height - 32)" rx="16" fill="\(hexCream)" stroke="\(hexHairline)" stroke-width="1.5"/>

          <g transform="translate(48, 44) scale(0.842105)">
            <rect fill="#0E1113" fill-opacity="0.1" width="40" height="38" rx="9"/>
            <g fill="#0E1113"><path d="\(BrandLogo.markPath)"/></g>
            <text x="54" y="30" class="lockup">Desert Ant Labs</text>
          </g>

          <rect x="\(hwX)" y="44" width="\(hwWidth)" height="32" rx="8" fill="\(hexCreamDark)" stroke="\(hexHairline)" stroke-width="1"/>
          <text x="\(hwX + hwWidth / 2)" y="64" text-anchor="middle" class="mono" font-size="12.5" font-weight="500" fill="\(hexInk)">\(escapeXML(pillText))</text>

          <text x="48" y="140" class="sans" font-size="38" font-weight="700" letter-spacing="-1.0" fill="\(hexInk)">Local LLM Scorecard</text>
          <text x="48" y="170" class="sans" font-size="15" fill="\(hexMist)">\(visible.count) cached \(visible.count == 1 ? "model" : "models") benchmarked on this machine · Ant Kernels</text>

          <rect x="48" y="192" width="1104" height="\(visible.count * rowHeight + 44)" rx="14" fill="\(hexCardSurface)" stroke="\(hexHairline)" stroke-width="1.2"/>
          <text x="76" y="220" class="mono" font-size="11" font-weight="600" letter-spacing="1.0" fill="\(hexMist)">MODEL</text>
          <text x="348" y="220" class="mono" font-size="11" font-weight="600" letter-spacing="1.0" fill="\(hexMist)">WRITE SPEED</text>
          <text x="804" y="220" text-anchor="end" class="mono" font-size="11" font-weight="600" letter-spacing="1.0" fill="\(hexMist)">PROMPT READ</text>
          <text x="954" y="220" text-anchor="end" class="mono" font-size="11" font-weight="600" letter-spacing="1.0" fill="\(hexMist)">FIRST TOKEN</text>
          <text x="1124" y="220" text-anchor="end" class="mono" font-size="11" font-weight="600" letter-spacing="1.0" fill="\(hexMist)">\(escapeXML(memColTitle))</text>
          <line x1="76" y1="232" x2="1124" y2="232" stroke="\(hexHairline)" stroke-width="1"/>
        """)

        let barX = 348
        let barMaxW = 240
        for (idx, r) in visible.enumerated() {
            let y = 266 + idx * rowHeight
            let ratio = max(0.04, min(1.0, r.tgTokPerSec / maxTG))
            let barW = Int((Double(barMaxW) * ratio).rounded())
            let isTop = idx == 0
            let barFill = isTop ? hexTeal : "#4f7c85"
            svg.append("""
              <text x="76" y="\(y)" class="sans" font-size="16" font-weight="600" fill="\(hexInk)">\(escapeXML(r.displayName))</text>
              <text x="76" y="\(y + 17)" class="mono" font-size="11" fill="\(hexMist)">\(escapeXML(r.edition))</text>
              <rect x="\(barX)" y="\(y - 12)" width="\(barMaxW)" height="14" rx="4" fill="\(hexTrack)"/>
              <rect x="\(barX)" y="\(y - 12)" width="\(barW)" height="14" rx="4" fill="\(barFill)"/>
              <text x="\(barX + barMaxW + 14)" y="\(y)" class="mono" font-size="14" font-weight="700" fill="\(isTop ? hexTeal : hexInk)">\(escapeXML(formatRate(r.tgTokPerSec))) tok/s</text>
              <text x="804" y="\(y)" text-anchor="end" class="mono" font-size="13.5" fill="\(hexInk)">\(escapeXML(formatRate(r.ppTokPerSec))) tok/s</text>
              <text x="954" y="\(y)" text-anchor="end" class="mono" font-size="13.5" fill="\(hexInk)">\(escapeXML(formatLatency(r.ttftMs)))</text>
              <text x="1124" y="\(y)" text-anchor="end" class="mono" font-size="13.5" fill="\(hexInk)">\(escapeXML(LLMMemory.formatBytes(r.peakDirtyMemoryBytes)))</text>
            """)
            if idx + 1 < visible.count {
                svg.append("  <line x1=\"76\" y1=\"\(y + 27)\" x2=\"1124\" y2=\"\(y + 27)\" stroke=\"\(hexHairline)\" stroke-width=\"1\"/>")
            }
        }

        svg.append("""
          <text x="48" y="\(height - 34)" class="mono" font-size="16" font-weight="500" letter-spacing="0.4" fill="\(hexMist)">desertant.com</text>
        </svg>
        """)
        return svg.joined(separator: "\n") + "\n"
    }

    static func saveMulti(
        reports: [Bench.Report],
        reproduceCmd: String,
        toPath rawPath: String?
    ) throws -> (path: String, format: SaveFormat) {
        let target: (path: String, format: SaveFormat)
        if let rawPath {
            target = try resolveSaveTarget(rawPath: rawPath, modelID: "all-models")
        } else {
            let path = defaultCardPath(modelID: "all-models")
            let format: SaveFormat = defaultExtension() == "png" ? .png : .svg
            target = (path, format)
        }

        let parentDir = URL(fileURLWithPath: target.path).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        switch target.format {
        case .png:
            #if os(macOS)
            let data = try renderMultiPNG(reports: reports)
            #else
            let data = try rasterizeSVG(renderMultiSVG(reports: reports))
            #endif
            try data.write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .svg:
            let svg = renderMultiSVG(reports: reports)
            try Data(svg.utf8).write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .md:
            let md = renderMultiMarkdown(reports: reports, reproduceCmd: reproduceCmd)
            try Data(md.utf8).write(to: URL(fileURLWithPath: target.path), options: .atomic)
        case .json:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(reports)
            try data.write(to: URL(fileURLWithPath: target.path), options: .atomic)
        }
        return target
    }

    // MARK: - Formatting Helpers

    static func formatRate(_ tokPerSec: Double) -> String {
        if tokPerSec >= 1000.0 {
            let rounded = Int(tokPerSec.rounded())
            return formatWithCommas(rounded)
        }
        return String(format: "%.1f", tokPerSec)
    }

    static func formatLatency(_ ms: Double) -> String {
        if ms >= 1000.0 {
            return String(format: "%.2fs", ms / 1000.0)
        }
        return String(format: "%.1fms", ms)
    }

    private static func formatWithCommas(_ value: Int) -> String {
        let digits = Array(String(abs(value)))
        var out = ""
        for (idx, ch) in digits.enumerated() {
            let fromRight = digits.count - idx
            if idx > 0 && fromRight % 3 == 0 {
                out.append(",")
            }
            out.append(ch)
        }
        return value < 0 ? "-\(out)" : out
    }

    private static func measuredComparisons(in report: Bench.Report) -> [Bench.ComparisonRow] {
        guard let comparisons = report.comparisons else { return [] }
        let measured = comparisons.filter { $0.tgTokPerSec != nil }
        return measured.count >= 2 ? measured : []
    }

    private static func speedupLabel(for report: Bench.Report, measured: [Bench.ComparisonRow]) -> String? {
        guard measured.count >= 2 else { return nil }
        guard let bestOther = measured.dropFirst().compactMap(\.tgTokPerSec).max(), bestOther > 0 else {
            return nil
        }
        let mult = report.tgTokPerSec / bestOther
        guard mult >= 1.05 else { return nil }
        return String(format: "%.2fx", mult)
    }

    private static func decodeModeShort(for report: Bench.Report) -> String {
        if report.tokensPerForward != nil {
            return "Block diffusion"
        }
        return report.speculative ? "Speculative" : "Greedy"
    }

    private static func decodeModeLong(for report: Bench.Report) -> String {
        if report.tokensPerForward != nil {
            return "Block diffusion"
        }
        return report.speculative ? "Speculative (exact)" : "Standard greedy"
    }

    static func memoryArchitectureLabel(for specs: LLMSystemSpecs) -> String {
        if specs.unifiedMemory {
            return "Unified memory"
        }
        if let vram = specs.gpuMemoryBytes, vram > 0 {
            return "Dedicated VRAM"
        }
        return "System RAM"
    }

    private static func processMemoryColumnTitle(for specs: LLMSystemSpecs, compact: Bool = false) -> String {
        if specs.unifiedMemory {
            return compact ? "DIRTY RAM" : "DIRTY MEMORY"
        }
        return compact ? "RESIDENT RAM" : "RESIDENT MEMORY"
    }

    private static func processMemoryMarkdownLabel(for specs: LLMSystemSpecs) -> String {
        specs.unifiedMemory ? "Dirty memory" : "Resident memory"
    }

    private static func dirtyMemorySubline(for report: Bench.Report) -> String {
        if report.weightFileBytes > 0 {
            return "\(LLMMemory.formatBytes(report.weightFileBytes)) on disk (.antk)"
        }
        return memoryArchitectureLabel(for: report.system)
    }

    private static func compactSystemChipAndGPU(for specs: LLMSystemSpecs, maxChars: Int = 28) -> String {
        let full = specs.chipAndGPU
        if full.count <= maxChars {
            return full
        }
        return specs.compactChipAndGPU
    }

    private static func compactSpecFooter(for report: Bench.Report, maxChars: Int = 132) -> String {
        let full = report.system.compactSpecLine(weightFileBytes: report.weightFileBytes)
        if full.count <= maxChars {
            return full
        }
        var parts = [report.system.compactChipAndGPU, report.system.memorySummary, report.system.osAndArch]
        if report.weightFileBytes > 0 {
            parts.append("\(LLMMemory.formatBytes(report.weightFileBytes)) .antk")
        }
        parts.append(report.system.software)
        return fit(parts.joined(separator: " · "), maxChars: maxChars)
    }

    // MARK: - Markdown Renderer

    static func renderMarkdown(
        report: Bench.Report,
        edition: LLMEdition,
        reproduceCmd: String
    ) -> String {
        var lines: [String] = []
        let headlineHW = report.system.pillSummary(backend: report.backend)
        lines.append("**\(report.displayName)** (\(edition.rawValue)) · \(headlineHW)")
        lines.append("")
        lines.append("| Metric | Result |")
        lines.append("| --- | --- |")
        lines.append("| Write speed | **\(formatRate(report.tgTokPerSec)) tok/s** |")
        if let tpf = report.tokensPerForward, let steps = report.denoisingSteps {
            let canvasNote = report.canvasesCompleted.map { ", \($0) \($0 == 1 ? "canvas" : "canvases")" } ?? ""
            lines.append("| Diffusion | \(String(format: "%.1f", tpf)) tok/fwd (\(steps) steps\(canvasNote)) |")
        }
        lines.append("| Prompt read | \(formatRate(report.ppTokPerSec)) tok/s |")
        lines.append("| First token | \(formatLatency(report.ttftMs)) |")
        lines.append("| \(processMemoryMarkdownLabel(for: report.system)) | \(LLMMemory.formatBytes(report.peakDirtyMemoryBytes)) |")
        if report.weightFileBytes > 0 {
            lines.append("| Model on disk | \(LLMMemory.formatBytes(report.weightFileBytes)) (`.antk`) |")
        }

        let runsNote = report.runs == 1 ? "1 run" : "\(report.runs)-run avg"
        let chipLine = report.system.cpuCores > 0
            ? "\(report.system.chipAndGPU) (\(report.system.cpuCores)-core CPU)"
            : report.system.chipAndGPU
        lines.append("")
        lines.append("**System**")
        lines.append("- Chip / GPU: \(chipLine)")
        lines.append("- Memory: \(report.system.memorySummary)")
        lines.append("- OS / Arch: \(report.system.osAndArch)")
        lines.append("- Runtime: \(report.backend) · \(decodeModeLong(for: report)) · \(report.promptTokens) prompt / \(report.genTokens) decode · \(runsNote)")
        lines.append("- Software: \(report.system.software)")

        let measured = measuredComparisons(in: report)
        if !measured.isEmpty {
            lines.append("")
            lines.append("| Runtime | Write speed | Relative |")
            lines.append("| --- | --- | --- |")
            let bestOther = measured.dropFirst().compactMap(\.tgTokPerSec).max() ?? 0
            for (idx, row) in measured.enumerated() {
                guard let tg = row.tgTokPerSec else { continue }
                let rel: String
                if idx == 0, bestOther > 0 {
                    let mult = tg / bestOther
                    rel = mult >= 1.05 ? String(format: "**%.2fx faster**", mult) : "baseline"
                } else {
                    rel = "baseline"
                }
                let name = idx == 0 ? "**\(row.runtime)**" : row.runtime
                let speed = idx == 0 ? "**\(formatRate(tg)) tok/s**" : "\(formatRate(tg)) tok/s"
                lines.append("| \(name) | \(speed) | \(rel) |")
            }
        }

        lines.append("")
        lines.append("Reproduce: `\(reproduceCmd)`")
        lines.append("More at https://desertant.com")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Standalone SVG Renderer (1200x630, macOS / Linux / Windows)

    static func renderSVG(
        report: Bench.Report,
        edition: LLMEdition,
        reproduceCmd: String
    ) -> String {
        let sansFont = "'Inclusive Sans', 'Helvetica Neue', Helvetica, Arial, system-ui, sans-serif"
        let monoFont = "'JetBrains Mono', SFMono-Regular, ui-monospace, Menlo, monospace"

        let badgeText = edition.shortLabel
        let isSilver = edition == .desertAntSilver
        let badgeFill = isSilver ? hexTealTint : hexCreamDark
        let badgeStroke = isSilver ? hexTeal : hexBorderDefault
        let badgeInk = isSilver ? hexTeal : hexMist

        // Linux and Windows name the CPU and GPU at length, so long values are compacted and cut to fit.
        let pillText = fit(report.system.compactPillSummary(backend: report.backend, maxChars: 74), maxChars: 74)
        let hwText = escapeXML(pillText)
        let hwWidth = max(200, min(620, Int((Double(pillText.count) * 7.8).rounded()) + 32))
        let hwX = 1152 - hwWidth

        let titleEstWidth = Int(Double(report.displayName.count) * 26.5)
        let badgeX = min(980, 48 + titleEstWidth + 18)
        let badgeWidth = isSilver ? 82 : 106

        let decodeSub: String
        if let tpf = report.tokensPerForward, let steps = report.denoisingSteps {
            decodeSub = String(format: "%.1f tok/fwd · %d steps", tpf, steps)
        } else if report.speculative {
            decodeSub = "Speculative decode"
        } else {
            decodeSub = "Greedy decode"
        }

        let subtitle: String
        if let tpf = report.tokensPerForward, let steps = report.denoisingSteps {
            subtitle = "On-device block diffusion · \(edition.rawValue) · \(String(format: "%.1f", tpf)) tok/fwd across \(steps) steps"
        } else {
            let runNote = report.runs > 1 ? " · \(report.runs)-run avg" : ""
            subtitle = "On-device inference · \(edition.rawValue) · \(report.promptTokens) prompt / \(report.genTokens) decode tokens\(runNote)"
        }

        var svg: [String] = []
        svg.append("""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1200 630" width="1200" height="630">
          <defs>
            <style>
              .sans { font-family: \(sansFont); }
              .mono { font-family: \(monoFont); }
              .lockup { font-family: "Inclusive Sans", Helvetica, Arial, sans-serif; font-weight: 600; font-size: 32px; letter-spacing: -0.04em; fill: #0E1113; }
            </style>
          </defs>
          <rect width="1200" height="630" fill="\(hexCream)"/>
          <rect x="16" y="16" width="1168" height="598" rx="16" fill="\(hexCream)" stroke="\(hexHairline)" stroke-width="1.5"/>

          <!-- Official Desert Ant Labs brand lockup (mark.svg + Inclusive Sans wordmark, scaled to 240x32) -->
          <g transform="translate(48, 44) scale(0.842105)">
            <rect fill="#0E1113" fill-opacity="0.1" width="40" height="38" rx="9"/>
            <g fill="#0E1113"><path d="\(BrandLogo.markPath)"/></g>
            <text x="54" y="30" class="lockup">Desert Ant Labs</text>
          </g>

          <!-- Machine hardware pill -->
          <rect x="\(hwX)" y="44" width="\(hwWidth)" height="32" rx="8" fill="\(hexCreamDark)" stroke="\(hexHairline)" stroke-width="1"/>
          <text x="\(hwX + hwWidth / 2)" y="64" text-anchor="middle" class="mono" font-size="12.5" font-weight="500" fill="\(hexInk)">\(hwText)</text>

          <!-- Model title and edition badge -->
          <text x="48" y="148" class="sans" font-size="44" font-weight="700" letter-spacing="-1.2" fill="\(hexInk)">\(escapeXML(report.displayName))</text>
          <rect x="\(badgeX)" y="118" width="\(badgeWidth)" height="30" rx="8" fill="\(badgeFill)" stroke="\(badgeStroke)" stroke-width="1"/>
          <text x="\(badgeX + badgeWidth / 2)" y="138" text-anchor="middle" class="sans" font-size="14" font-weight="600" fill="\(badgeInk)">\(escapeXML(badgeText))</text>
          <text x="48" y="178" class="sans" font-size="15" font-weight="400" fill="\(hexMist)">\(escapeXML(subtitle))</text>

          <!-- Hero 4-column metric strip -->
          <rect x="48" y="206" width="1104" height="146" rx="14" fill="\(hexCardSurface)" stroke="\(hexHairline)" stroke-width="1.2"/>
          <line x1="354" y1="228" x2="354" y2="330" stroke="\(hexHairline)" stroke-width="1"/>
          <line x1="620" y1="228" x2="620" y2="330" stroke="\(hexHairline)" stroke-width="1"/>
          <line x1="886" y1="228" x2="886" y2="330" stroke="\(hexHairline)" stroke-width="1"/>

          <!-- Col 1: Write speed -->
          <text x="76" y="242" class="mono" font-size="12" font-weight="600" letter-spacing="1.2" fill="\(hexMist)">WRITE SPEED</text>
          <text x="76" y="296" class="sans" font-size="44" font-weight="700" letter-spacing="-1.2" fill="\(hexTeal)">\(escapeXML(formatRate(report.tgTokPerSec)))<tspan font-size="18" font-weight="500" letter-spacing="0" dx="6">tok/s</tspan></text>
          <text x="76" y="326" class="sans" font-size="13" fill="\(hexMist)">\(escapeXML(decodeSub))</text>

          <!-- Col 2: Prompt read -->
          <text x="382" y="242" class="mono" font-size="12" font-weight="600" letter-spacing="1.2" fill="\(hexMist)">PROMPT READ</text>
          <text x="382" y="294" class="sans" font-size="36" font-weight="700" letter-spacing="-0.8" fill="\(hexInk)">\(escapeXML(formatRate(report.ppTokPerSec)))<tspan font-size="16" font-weight="500" letter-spacing="0" fill="\(hexMist)" dx="6">tok/s</tspan></text>
          <text x="382" y="326" class="sans" font-size="13" fill="\(hexMist)">\(report.promptTokens) prompt tokens</text>

          <!-- Col 3: First token -->
          <text x="648" y="242" class="mono" font-size="12" font-weight="600" letter-spacing="1.2" fill="\(hexMist)">FIRST TOKEN</text>
          <text x="648" y="294" class="sans" font-size="36" font-weight="700" letter-spacing="-0.8" fill="\(hexInk)">\(escapeXML(formatLatency(report.ttftMs)))</text>
          <text x="648" y="326" class="sans" font-size="13" fill="\(hexMist)">Time to first token</text>

          <!-- Col 4: Process memory -->
          <text x="914" y="242" class="mono" font-size="12" font-weight="600" letter-spacing="1.2" fill="\(hexMist)">\(escapeXML(processMemoryColumnTitle(for: report.system)))</text>
          <text x="914" y="294" class="sans" font-size="36" font-weight="700" letter-spacing="-0.8" fill="\(hexInk)">\(escapeXML(LLMMemory.formatBytes(report.peakDirtyMemoryBytes)))</text>
          <text x="914" y="326" class="sans" font-size="13" fill="\(hexMist)">\(escapeXML(dirtyMemorySubline(for: report)))</text>
        """)

        let measured = measuredComparisons(in: report)
        if !measured.isEmpty {
            let maxTG = max(1.0, measured.compactMap(\.tgTokPerSec).max() ?? report.tgTokPerSec)
            let speedup = speedupLabel(for: report, measured: measured)
            svg.append("""
              <text x="48" y="384" class="mono" font-size="12" font-weight="600" letter-spacing="1.2" fill="\(hexMist)">RUNTIME COMPARISON</text>
              <text x="1152" y="384" text-anchor="end" class="sans" font-size="12" fill="\(hexMist)">Write speed (tok/s)</text>
            """)
            let barX = 258
            let barMaxW = 656
            for (idx, row) in measured.prefix(4).enumerated() {
                guard let tg = row.tgTokPerSec else { continue }
                let rowY = 402 + idx * 29
                let isOurs = idx == 0
                let ratio = max(0.04, min(1.0, tg / maxTG))
                let barW = Int((Double(barMaxW) * ratio).rounded())
                let barColor = isOurs ? hexTeal : hexRival
                let nameWeight = isOurs ? "600" : "400"
                let nameColor = isOurs ? hexInk : hexMist
                let valWeight = isOurs ? "700" : "500"
                let valColor = isOurs ? hexTeal : hexMist

                svg.append("""
                  <text x="48" y="\(rowY + 12)" class="sans" font-size="14.5" font-weight="\(nameWeight)" fill="\(nameColor)">\(escapeXML(row.runtime))</text>
                  <rect x="\(barX)" y="\(rowY)" width="\(barMaxW)" height="15" rx="5" fill="\(hexTrack)"/>
                  <rect x="\(barX)" y="\(rowY)" width="\(barW)" height="15" rx="5" fill="\(barColor)"/>
                  <text x="\(speedup != nil ? 1068 : 1152)" y="\(rowY + 12)" text-anchor="end" class="mono" font-size="13.5" font-weight="\(valWeight)" fill="\(valColor)">\(escapeXML(formatRate(tg))) tok/s</text>
                """)
                if isOurs, let badge = speedup {
                    svg.append("""
                      <rect x="1080" y="\(rowY - 4)" width="72" height="23" rx="6" fill="\(hexTealTint)"/>
                      <text x="1116" y="\(rowY + 12)" text-anchor="middle" class="mono" font-size="12.5" font-weight="700" fill="\(hexTeal)">\(escapeXML(badge))</text>
                    """)
                }
            }
            let specLine = compactSpecFooter(for: report, maxChars: 132)
            svg.append("""
              <text x="48" y="534" class="mono" font-size="12" font-weight="500" fill="\(hexMist)">\(escapeXML(specLine))</text>
            """)
        } else {
            let modelSizeVal = report.weightFileBytes > 0
                ? "\(LLMMemory.formatBytes(report.weightFileBytes)) on disk"
                : "Local .antk"
            let runtimeModeVal = "\(report.backend) · \(decodeModeShort(for: report))"
            let runsLabel = report.runs == 1 ? "1 timed run" : "\(report.runs) timed runs (avg)"
            let benchConfig = "\(report.promptTokens) prompt / \(report.genTokens) decode tok · temp 0"
            let sysChipLine = compactSystemChipAndGPU(for: report.system, maxChars: 28)

            svg.append("""
              <rect x="48" y="376" width="1104" height="146" rx="12" fill="\(hexCreamDark)" stroke="\(hexHairline)" stroke-width="1"/>
              <line x1="354" y1="394" x2="354" y2="462" stroke="\(hexHairline)" stroke-width="1"/>
              <line x1="620" y1="394" x2="620" y2="462" stroke="\(hexHairline)" stroke-width="1"/>
              <line x1="886" y1="394" x2="886" y2="462" stroke="\(hexHairline)" stroke-width="1"/>

              <text x="76" y="406" class="mono" font-size="11" font-weight="600" letter-spacing="1.1" fill="\(hexMist)">SYSTEM</text>
              <text x="76" y="432" class="sans" font-size="16" font-weight="600" fill="\(hexInk)">\(escapeXML(fit(sysChipLine, maxChars: 28)))</text>
              <text x="76" y="454" class="sans" font-size="12.5" fill="\(hexMist)">\(escapeXML(fit(report.system.systemDetail, maxChars: 34)))</text>

              <text x="382" y="406" class="mono" font-size="11" font-weight="600" letter-spacing="1.1" fill="\(hexMist)">OS / ARCH</text>
              <text x="382" y="432" class="sans" font-size="16" font-weight="600" fill="\(hexInk)">\(escapeXML(fit(report.system.os, maxChars: 24)))</text>
              <text x="382" y="454" class="sans" font-size="12.5" fill="\(hexMist)">\(escapeXML(report.system.arch))</text>

              <text x="648" y="406" class="mono" font-size="11" font-weight="600" letter-spacing="1.1" fill="\(hexMist)">MODEL SIZE</text>
              <text x="648" y="432" class="sans" font-size="16" font-weight="600" fill="\(hexInk)">\(escapeXML(modelSizeVal))</text>
              <text x="648" y="454" class="sans" font-size="12.5" fill="\(hexMist)">Memory-mapped .antk</text>

              <text x="914" y="406" class="mono" font-size="11" font-weight="600" letter-spacing="1.1" fill="\(hexMist)">RUNTIME / MODE</text>
              <text x="914" y="432" class="sans" font-size="16" font-weight="600" fill="\(hexInk)">\(escapeXML(fit(runtimeModeVal, maxChars: 24)))</text>
              <text x="914" y="454" class="sans" font-size="12.5" fill="\(hexMist)">\(escapeXML(runsLabel))</text>

              <line x1="76" y1="476" x2="1124" y2="476" stroke="\(hexHairline)" stroke-width="1"/>
              <text x="76" y="503" class="mono" font-size="12.5" font-weight="500" fill="\(hexMist)">\(escapeXML(fit(report.system.software, maxChars: 64)))</text>
              <text x="1124" y="503" text-anchor="end" class="mono" font-size="12.5" font-weight="500" fill="\(hexMist)">\(escapeXML(benchConfig))</text>
            """)
        }

        svg.append("""
          <!-- Footer -->
          <text x="48" y="584" class="mono" font-size="16" font-weight="500" letter-spacing="0.4" fill="\(hexMist)">desertant.com</text>
        </svg>
        """)
        return svg.joined(separator: "\n") + "\n"
    }

    /// The text, or its start and an ellipsis when it has more than `maxChars` characters.
    static func fit(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars, maxChars > 1 else { return text }
        return String(text.prefix(maxChars - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    private static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    // MARK: - Native CoreGraphics 2x Retina PNG Renderer (macOS, 2400x1260)

    #if os(macOS)
    static func renderPNG(
        report: Bench.Report,
        edition: LLMEdition,
        reproduceCmd: String
    ) throws -> Data {
        let scale: CGFloat = 2.0
        let width = logicalWidth
        let height = logicalHeight
        let pixelW = Int(CGFloat(width) * scale)
        let pixelH = Int(CGFloat(height) * scale)

        // Use exact sRGB so #FBFAF4 matches embedded official lockup-cream-2x.png pixel-for-pixel.
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RunError("Could not initialize graphics context for benchmark card.")
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high

        // Flip to top-left origin in 1200x630 logical coordinates at 2x Retina scale.
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: scale, y: -scale)

        let prevContext = NSGraphicsContext.current
        let nsContext = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.current = nsContext
        defer { NSGraphicsContext.current = prevContext }

        let cCream = color(hexCream)
        let cCard = color(hexCardSurface)
        let cCreamDark = color(hexCreamDark)
        let cTealTint = color(hexTealTint)
        let cHairline = NSColor(srgbRed: 14.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 0.12)
        let cBorderDefault = NSColor(srgbRed: 14.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 0.20)
        let cInk = color(hexInk)
        let cTeal = color(hexTeal)
        let cMist = color(hexMist)
        let cRival = color(hexRival)
        let cTrack = color(hexTrack)

        func fillRect(_ rect: CGRect, color: NSColor, radius: CGFloat = 0) {
            color.setFill()
            if radius > 0 {
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            } else {
                NSBezierPath(rect: rect).fill()
            }
        }

        func strokeRect(_ rect: CGRect, color: NSColor, lineWidth: CGFloat = 1, radius: CGFloat = 0) {
            color.setStroke()
            let path = radius > 0
                ? NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
                : NSBezierPath(rect: rect)
            path.lineWidth = lineWidth
            path.stroke()
        }

        func drawLine(from p1: CGPoint, to p2: CGPoint, color: NSColor, width: CGFloat = 1) {
            color.setStroke()
            let path = NSBezierPath()
            path.move(to: p1)
            path.line(to: p2)
            path.lineWidth = width
            path.stroke()
        }

        func sansFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
            if weight >= .semibold, let f = NSFont(name: "InclusiveSans-SemiBold", size: size) ?? NSFont(name: "Inclusive Sans", size: size) {
                return NSFontManager.shared.convert(f, toHaveTrait: weight >= .bold ? .boldFontMask : [])
            }
            if let f = NSFont(name: "Inclusive Sans", size: size) {
                return f
            }
            return NSFont.systemFont(ofSize: size, weight: weight)
        }

        func monoFont(size: CGFloat, weight: NSFont.Weight) -> NSFont {
            let candidates: [String] = weight >= .semibold
                ? ["JetBrainsMono-SemiBold", "JetBrainsMono-Bold", "JetBrains Mono"]
                : ["JetBrainsMono-Medium", "JetBrainsMono-Regular", "JetBrains Mono"]
            for name in candidates {
                if let f = NSFont(name: name, size: size) { return f }
            }
            return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        }

        @discardableResult
        func drawText(
            _ text: String,
            x: CGFloat,
            y: CGFloat,
            font: NSFont,
            color: NSColor,
            kern: CGFloat = 0,
            alignRight: Bool = false,
            centerX: Bool = false,
            maxWidth: CGFloat? = nil
        ) -> CGSize {
            var activeFont = font
            var displayString = text
            func makeAttr(_ s: String, _ f: NSFont) -> NSAttributedString {
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: f,
                    .foregroundColor: color,
                ]
                if kern != 0 {
                    attrs[.kern] = kern
                }
                return NSAttributedString(string: s, attributes: attrs)
            }
            var attr = makeAttr(displayString, activeFont)
            if let maxWidth, attr.size().width > maxWidth, activeFont.pointSize > 11 {
                let ratio = max(0.78, maxWidth / attr.size().width)
                let smaller = max(11.0, (activeFont.pointSize * ratio).rounded(.down))
                if let resized = NSFont(descriptor: activeFont.fontDescriptor, size: smaller) {
                    activeFont = resized
                    attr = makeAttr(displayString, activeFont)
                }
            }
            if let maxWidth, attr.size().width > maxWidth, displayString.count > 2 {
                var limit = displayString.count
                while limit > 2 && attr.size().width > maxWidth {
                    limit -= 1
                    displayString = fit(text, maxChars: limit)
                    attr = makeAttr(displayString, activeFont)
                }
            }
            let size = attr.size()
            let drawX: CGFloat
            if alignRight {
                drawX = x - size.width
            } else if centerX {
                drawX = x - size.width / 2
            } else {
                drawX = x
            }
            attr.draw(at: CGPoint(x: drawX, y: y))
            return size
        }

        // 1. Background (#FBFAF4 cream paper) and outer hairline frame
        fillRect(CGRect(x: 0, y: 0, width: width, height: height), color: cCream)
        strokeRect(CGRect(x: 16, y: 16, width: width - 32, height: height - 32), color: cHairline, lineWidth: 1.5, radius: 16)

        // 2. Official Desert Ant Labs brand lockup (`lockup-cream-2x.png` cropped to 570x76 -> 240x32)
        let lockupHeight: CGFloat = 32
        let lockupWidth: CGFloat = lockupHeight * CGFloat(BrandLogo.aspectRatio)
        let lockupRect = CGRect(x: 48, y: 44, width: lockupWidth, height: lockupHeight)
        if let lockupImage = BrandLogo.lockupCreamCGImage() {
            ctx.saveGState()
            ctx.translateBy(x: lockupRect.minX, y: lockupRect.maxY)
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(lockupImage, in: CGRect(x: 0, y: 0, width: lockupRect.width, height: lockupRect.height))
            ctx.restoreGState()
        } else {
            let ms: CGFloat = lockupHeight / 38.0
            let plateColor = NSColor(srgbRed: 14.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 0.10)
            fillRect(CGRect(x: lockupRect.minX, y: lockupRect.minY, width: 40 * ms, height: 38 * ms), color: plateColor, radius: 9 * ms)
            let cells: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                (17.9, 7.5, 4.2, 23.0),
                (9.5, 12.43, 4.2, 4.42),
                (26.3, 12.43, 4.2, 4.42),
                (13.7, 16.72, 4.2, 4.43),
                (22.1, 16.72, 4.2, 4.43),
                (9.5, 21.15, 4.2, 4.42),
                (26.3, 21.15, 4.2, 4.42),
            ]
            for (cx, cy, cw, ch) in cells {
                fillRect(
                    CGRect(x: lockupRect.minX + cx * ms, y: lockupRect.minY + cy * ms, width: cw * ms, height: ch * ms),
                    color: cInk
                )
            }
            drawText("Desert Ant Labs", x: lockupRect.minX + 54 * ms, y: lockupRect.minY + 1, font: sansFont(size: 27, weight: .semibold), color: cInk, kern: -1.08)
        }

        // Machine hardware pill (right-aligned, vertically flush with lockup at y=44..76)
        let pillText = fit(report.system.compactPillSummary(backend: report.backend, maxChars: 76), maxChars: 76)
        let hwFont = monoFont(size: 12.5, weight: .medium)
        let hwAttr = NSAttributedString(string: pillText, attributes: [.font: hwFont])
        let hwTextSize = hwAttr.size()
        let hwPillW = min(640, hwTextSize.width + 30)
        let hwPillRect = CGRect(x: 1152 - hwPillW, y: 44, width: hwPillW, height: 32)
        fillRect(hwPillRect, color: cCreamDark, radius: 8)
        strokeRect(hwPillRect, color: cHairline, lineWidth: 1, radius: 8)
        drawText(
            pillText,
            x: hwPillRect.midX,
            y: hwPillRect.midY - hwTextSize.height / 2,
            font: hwFont,
            color: cInk,
            centerX: true,
            maxWidth: hwPillW - 24
        )

        // 3. Model title, edition pill, and subtitle
        let titleFont = sansFont(size: 44, weight: .bold)
        let titleSize = drawText(report.displayName, x: 48, y: 104, font: titleFont, color: cInk, kern: -1.1)

        let isSilver = edition == .desertAntSilver
        let badgeFont = sansFont(size: 14, weight: .semibold)
        let badgeLabel = edition.shortLabel
        let badgeTextSize = NSAttributedString(string: badgeLabel, attributes: [.font: badgeFont]).size()
        let badgeW = badgeTextSize.width + 26
        let badgeRect = CGRect(
            x: min(1152 - badgeW, 48 + titleSize.width + 16),
            y: 118,
            width: badgeW,
            height: 30
        )
        fillRect(badgeRect, color: isSilver ? cTealTint : cCreamDark, radius: 8)
        strokeRect(badgeRect, color: isSilver ? cTeal : cBorderDefault, lineWidth: 1, radius: 8)
        drawText(
            badgeLabel,
            x: badgeRect.midX,
            y: badgeRect.midY - badgeTextSize.height / 2,
            font: badgeFont,
            color: isSilver ? cTeal : cMist,
            centerX: true
        )

        let subtitle: String
        if let tpf = report.tokensPerForward, let steps = report.denoisingSteps {
            subtitle = "On-device block diffusion · \(edition.rawValue) · \(String(format: "%.1f", tpf)) tok/fwd across \(steps) steps"
        } else {
            let runNote = report.runs > 1 ? " · \(report.runs)-run avg" : ""
            subtitle = "On-device inference · \(edition.rawValue) · \(report.promptTokens) prompt / \(report.genTokens) decode tokens\(runNote)"
        }
        drawText(subtitle, x: 48, y: 162, font: sansFont(size: 15, weight: .regular), color: cMist)

        // 4. Hero 4-column metric strip
        let stripRect = CGRect(x: 48, y: 206, width: 1104, height: 146)
        fillRect(stripRect, color: cCard, radius: 14)
        strokeRect(stripRect, color: cHairline, lineWidth: 1.2, radius: 14)

        let colStarts: [CGFloat] = [48, 354, 620, 886]
        for divX in colStarts.dropFirst() {
            drawLine(from: CGPoint(x: divX, y: 228), to: CGPoint(x: divX, y: 330), color: cHairline, width: 1)
        }

        let labelFont = monoFont(size: 12, weight: .semibold)
        let subFont = sansFont(size: 13, weight: .regular)

        // Col 1: Write speed (Hero in Dark Teal #1C525D)
        let c1X: CGFloat = 76
        drawText("WRITE SPEED", x: c1X, y: 228, font: labelFont, color: cMist, kern: 1.1)
        let tgValSize = drawText(
            formatRate(report.tgTokPerSec),
            x: c1X,
            y: 252,
            font: sansFont(size: 44, weight: .bold),
            color: cTeal,
            kern: -1.1
        )
        drawText(
            "tok/s",
            x: c1X + tgValSize.width + 6,
            y: 277,
            font: sansFont(size: 18, weight: .medium),
            color: cTeal
        )
        let decodeSub: String
        if let tpf = report.tokensPerForward, let steps = report.denoisingSteps {
            decodeSub = String(format: "%.1f tok/fwd · %d steps", tpf, steps)
        } else if report.speculative {
            decodeSub = "Speculative decode"
        } else {
            decodeSub = "Greedy decode"
        }
        drawText(decodeSub, x: c1X, y: 314, font: subFont, color: cMist)

        // Col 2: Prompt read
        let c2X: CGFloat = 382
        drawText("PROMPT READ", x: c2X, y: 228, font: labelFont, color: cMist, kern: 1.1)
        let ppValSize = drawText(
            formatRate(report.ppTokPerSec),
            x: c2X,
            y: 258,
            font: sansFont(size: 36, weight: .bold),
            color: cInk,
            kern: -0.8
        )
        drawText(
            "tok/s",
            x: c2X + ppValSize.width + 6,
            y: 277,
            font: sansFont(size: 16, weight: .medium),
            color: cMist
        )
        drawText("\(report.promptTokens) prompt tokens", x: c2X, y: 314, font: subFont, color: cMist)

        // Col 3: First token
        let c3X: CGFloat = 648
        drawText("FIRST TOKEN", x: c3X, y: 228, font: labelFont, color: cMist, kern: 1.1)
        drawText(
            formatLatency(report.ttftMs),
            x: c3X,
            y: 258,
            font: sansFont(size: 36, weight: .bold),
            color: cInk,
            kern: -0.8
        )
        drawText("Time to first token", x: c3X, y: 314, font: subFont, color: cMist)

        // Col 4: Process memory (+ exact .antk file size on disk)
        let c4X: CGFloat = 914
        drawText(processMemoryColumnTitle(for: report.system), x: c4X, y: 228, font: labelFont, color: cMist, kern: 1.1)
        drawText(
            LLMMemory.formatBytes(report.peakDirtyMemoryBytes),
            x: c4X,
            y: 258,
            font: sansFont(size: 36, weight: .bold),
            color: cInk,
            kern: -0.8
        )
        drawText(dirtyMemorySubline(for: report), x: c4X, y: 314, font: subFont, color: cMist)

        // 5. Lower section: Runtime comparison bars (+ compact specs) OR structured System Specs panel
        let measured = measuredComparisons(in: report)
        if !measured.isEmpty {
            let maxTG = max(1.0, measured.compactMap(\.tgTokPerSec).max() ?? report.tgTokPerSec)
            let speedup = speedupLabel(for: report, measured: measured)
            drawText("RUNTIME COMPARISON", x: 48, y: 371, font: labelFont, color: cMist, kern: 1.1)
            drawText("Write speed (tok/s)", x: 1152, y: 372, font: sansFont(size: 12, weight: .regular), color: cMist, alignRight: true)

            let barX: CGFloat = 258
            let barMaxW: CGFloat = 656
            let valueRightX: CGFloat = speedup != nil ? 1068 : 1152

            for (idx, row) in measured.prefix(4).enumerated() {
                guard let tg = row.tgTokPerSec else { continue }
                let rowY = CGFloat(400 + idx * 29)
                let isOurs = idx == 0
                let ratio = max(0.04, min(1.0, tg / maxTG))
                let barW = barMaxW * CGFloat(ratio)

                drawText(
                    row.runtime,
                    x: 48,
                    y: rowY - 2,
                    font: sansFont(size: 14.5, weight: isOurs ? .semibold : .regular),
                    color: isOurs ? cInk : cMist
                )
                fillRect(CGRect(x: barX, y: rowY, width: barMaxW, height: 15), color: cTrack, radius: 5)
                fillRect(CGRect(x: barX, y: rowY, width: barW, height: 15), color: isOurs ? cTeal : cRival, radius: 5)
                drawText(
                    "\(formatRate(tg)) tok/s",
                    x: valueRightX,
                    y: rowY - 1,
                    font: monoFont(size: 13.5, weight: isOurs ? .bold : .medium),
                    color: isOurs ? cTeal : cMist,
                    alignRight: true
                )
                if isOurs, let badge = speedup {
                    let pillRect = CGRect(x: 1080, y: rowY - 4, width: 72, height: 23)
                    fillRect(pillRect, color: cTealTint, radius: 6)
                    let bFont = monoFont(size: 12.5, weight: .bold)
                    let bSize = NSAttributedString(string: badge, attributes: [.font: bFont]).size()
                    drawText(badge, x: pillRect.midX, y: pillRect.midY - bSize.height / 2, font: bFont, color: cTeal, centerX: true)
                }
            }

            let specLine = compactSpecFooter(for: report, maxChars: 136)
            drawText(
                specLine,
                x: 48,
                y: 521,
                font: monoFont(size: 12, weight: .medium),
                color: cMist,
                maxWidth: 1104
            )
        } else {
            let metaRect = CGRect(x: 48, y: 376, width: 1104, height: 146)
            fillRect(metaRect, color: cCreamDark, radius: 12)
            strokeRect(metaRect, color: cHairline, lineWidth: 1, radius: 12)

            for divX in colStarts.dropFirst() {
                drawLine(from: CGPoint(x: divX, y: 394), to: CGPoint(x: divX, y: 462), color: cHairline, width: 1)
            }

            let metaLabelFont = monoFont(size: 11, weight: .semibold)
            let metaValFont = sansFont(size: 16, weight: .semibold)
            let metaSubFont = sansFont(size: 12.5, weight: .regular)

            let modelSizeVal = report.weightFileBytes > 0
                ? "\(LLMMemory.formatBytes(report.weightFileBytes)) on disk"
                : "Local .antk"
            let runtimeModeVal = "\(report.backend) · \(decodeModeShort(for: report))"
            let runsLabel = report.runs == 1 ? "1 timed run" : "\(report.runs) timed runs (avg)"
            let benchConfig = "\(report.promptTokens) prompt / \(report.genTokens) decode tok · temp 0"
            let sysChipLine = compactSystemChipAndGPU(for: report.system, maxChars: 28)

            let cols: [(x: CGFloat, maxW: CGFloat, key: String, val: String, sub: String)] = [
                (76, 266, "SYSTEM", sysChipLine, report.system.systemDetail),
                (382, 226, "OS / ARCH", report.system.os, report.system.arch),
                (648, 226, "MODEL SIZE", modelSizeVal, "Memory-mapped .antk"),
                (914, 218, "RUNTIME / MODE", runtimeModeVal, runsLabel),
            ]
            for col in cols {
                drawText(col.key, x: col.x, y: 394, font: metaLabelFont, color: cMist, kern: 1.0)
                drawText(col.val, x: col.x, y: 414, font: metaValFont, color: cInk, maxWidth: col.maxW)
                drawText(col.sub, x: col.x, y: 440, font: metaSubFont, color: cMist, maxWidth: col.maxW)
            }

            drawLine(from: CGPoint(x: 76, y: 476), to: CGPoint(x: 1124, y: 476), color: cHairline, width: 1)
            let footMetaFont = monoFont(size: 12.5, weight: .medium)
            drawText(report.system.software, x: 76, y: 491, font: footMetaFont, color: cMist, maxWidth: 520)
            drawText(benchConfig, x: 1124, y: 491, font: footMetaFont, color: cMist, alignRight: true)
        }

        // 6. Clean footer (URL only; reproducible CLI command lives in copied Markdown)
        drawText(
            "desertant.com",
            x: 48,
            y: 568,
            font: monoFont(size: 16, weight: .medium),
            color: cMist,
            kern: 0.4
        )

        guard let cgImage = ctx.makeImage() else {
            throw RunError("Could not rasterize benchmark card image.")
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw RunError("Could not create PNG encoder for benchmark card.")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw RunError("Could not encode PNG benchmark card.")
        }
        return mutableData as Data
    }

    static func renderMultiPNG(reports: [Bench.Report]) throws -> Data {
        let visible = Array(reports.prefix(8))
        let rowHeight: CGFloat = 52
        let tableTop: CGFloat = 192
        let width = logicalWidth
        let height = max(560, Int(tableTop + CGFloat(visible.count) * rowHeight + 112))
        let scale: CGFloat = 2.0
        let pixelW = Int(CGFloat(width) * scale)
        let pixelH = Int(CGFloat(height) * scale)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelW,
            height: pixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RunError("Could not initialize graphics context for scorecard.")
        }
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.interpolationQuality = .high
        ctx.translateBy(x: 0, y: CGFloat(pixelH))
        ctx.scaleBy(x: scale, y: -scale)

        let prevContext = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
        defer { NSGraphicsContext.current = prevContext }

        let cCream = color(hexCream)
        let cCreamDark = color(hexCreamDark)
        let cSurface = color(hexCardSurface)
        let cInk = color(hexInk)
        let cTeal = color(hexTeal)
        let cTealMid = color("#4f7c85")
        let cMist = color(hexMist)
        let cTrack = color(hexTrack)
        let cHairline = NSColor(srgbRed: 14.0/255.0, green: 17.0/255.0, blue: 19.0/255.0, alpha: 0.12)

        func fillRect(_ rect: CGRect, radius: CGFloat = 0, fill: NSColor, stroke: NSColor? = nil, lineWidth: CGFloat = 1) {
            let path = radius > 0 ? NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius) : NSBezierPath(rect: rect)
            fill.setFill()
            path.fill()
            if let stroke {
                stroke.setStroke()
                path.lineWidth = lineWidth
                path.stroke()
            }
        }

        func drawText(_ text: String, x: CGFloat, y: CGFloat, font: NSFont, color: NSColor, alignRight: Bool = false) {
            let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            let attr = NSAttributedString(string: text, attributes: attrs)
            let size = attr.size()
            let drawX = alignRight ? (x - size.width) : x
            attr.draw(at: NSPoint(x: drawX, y: y))
        }

        let sansBold36 = NSFont.systemFont(ofSize: 36, weight: .bold)
        let sansSemi16 = NSFont.systemFont(ofSize: 16, weight: .semibold)
        let sansReg15 = NSFont.systemFont(ofSize: 15, weight: .regular)
        let monoSemi11 = NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold)
        let monoReg11 = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let monoMed12 = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .medium)
        let monoReg13 = NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular)
        let monoBold14 = NSFont.monospacedSystemFont(ofSize: 14, weight: .bold)
        let monoMed16 = NSFont.monospacedSystemFont(ofSize: 16, weight: .medium)

        fillRect(CGRect(x: 0, y: 0, width: width, height: height), fill: cCream)
        fillRect(CGRect(x: 16, y: 16, width: width - 32, height: height - 32), radius: 16, fill: cCream, stroke: cHairline, lineWidth: 1.5)

        if let lockupData = Data(base64Encoded: BrandLogo.lockupCream2xBase64),
           let lockupImage = NSImage(data: lockupData) {
            lockupImage.draw(in: NSRect(x: 48, y: 44, width: 240, height: 32))
        } else {
            drawText("Desert Ant Labs", x: 48, y: 48, font: NSFont.systemFont(ofSize: 22, weight: .semibold), color: cInk)
        }

        let rawPill = visible.first.map { $0.system.compactPillSummary(backend: $0.backend, maxChars: 72) } ?? LLMMemory.hardwareSummary()
        var pillText = fit(rawPill, maxChars: 72)
        var pillSize = NSAttributedString(string: pillText, attributes: [.font: monoMed12]).size()
        let pillW = max(200, min(620, pillSize.width + 32))
        while pillSize.width > pillW - 24 && pillText.count > 4 {
            pillText = fit(rawPill, maxChars: pillText.count - 2)
            pillSize = NSAttributedString(string: pillText, attributes: [.font: monoMed12]).size()
        }
        let pillX = CGFloat(width) - 48 - pillW
        fillRect(CGRect(x: pillX, y: 44, width: pillW, height: 32), radius: 8, fill: cCreamDark, stroke: cHairline, lineWidth: 1)
        drawText(pillText, x: pillX + (pillW - pillSize.width) / 2, y: 52, font: monoMed12, color: cInk)

        drawText("Local LLM Scorecard", x: 48, y: 104, font: sansBold36, color: cInk)
        drawText("\(visible.count) cached \(visible.count == 1 ? "model" : "models") benchmarked on this machine · Ant Kernels", x: 48, y: 150, font: sansReg15, color: cMist)

        let memColTitle = visible.first.map { processMemoryColumnTitle(for: $0.system, compact: true) } ?? "DIRTY RAM"
        let cardH = CGFloat(visible.count) * rowHeight + 48
        fillRect(CGRect(x: 48, y: tableTop, width: 1104, height: cardH), radius: 14, fill: cSurface, stroke: cHairline, lineWidth: 1.2)
        drawText("MODEL", x: 76, y: tableTop + 16, font: monoSemi11, color: cMist)
        drawText("WRITE SPEED", x: 348, y: tableTop + 16, font: monoSemi11, color: cMist)
        drawText("PROMPT READ", x: 804, y: tableTop + 16, font: monoSemi11, color: cMist, alignRight: true)
        drawText("FIRST TOKEN", x: 954, y: tableTop + 16, font: monoSemi11, color: cMist, alignRight: true)
        drawText(memColTitle, x: 1124, y: tableTop + 16, font: monoSemi11, color: cMist, alignRight: true)

        cHairline.setStroke()
        let headerRule = NSBezierPath()
        headerRule.move(to: NSPoint(x: 76, y: tableTop + 38))
        headerRule.line(to: NSPoint(x: 1124, y: tableTop + 38))
        headerRule.lineWidth = 1
        headerRule.stroke()

        let maxTG = max(1.0, visible.map(\.tgTokPerSec).max() ?? 1.0)
        let barX: CGFloat = 348
        let barMaxW: CGFloat = 236

        for (idx, r) in visible.enumerated() {
            let rowY = tableTop + 48 + CGFloat(idx) * rowHeight
            let ratio = max(0.04, min(1.0, r.tgTokPerSec / maxTG))
            let barW = barMaxW * CGFloat(ratio)
            let isTop = idx == 0

            drawText(r.displayName, x: 76, y: rowY + 4, font: sansSemi16, color: cInk)
            drawText(r.edition, x: 76, y: rowY + 24, font: monoReg11, color: cMist)

            fillRect(CGRect(x: barX, y: rowY + 11, width: barMaxW, height: 14), radius: 4, fill: cTrack)
            fillRect(CGRect(x: barX, y: rowY + 11, width: barW, height: 14), radius: 4, fill: isTop ? cTeal : cTealMid)
            drawText("\(formatRate(r.tgTokPerSec)) tok/s", x: barX + barMaxW + 14, y: rowY + 9, font: monoBold14, color: isTop ? cTeal : cInk)
            drawText("\(formatRate(r.ppTokPerSec)) tok/s", x: 804, y: rowY + 10, font: monoReg13, color: cInk, alignRight: true)
            drawText(formatLatency(r.ttftMs), x: 954, y: rowY + 10, font: monoReg13, color: cInk, alignRight: true)
            drawText(LLMMemory.formatBytes(r.peakDirtyMemoryBytes), x: 1124, y: rowY + 10, font: monoReg13, color: cInk, alignRight: true)

            if idx + 1 < visible.count {
                let sep = NSBezierPath()
                sep.move(to: NSPoint(x: 76, y: rowY + rowHeight - 2))
                sep.line(to: NSPoint(x: 1124, y: rowY + rowHeight - 2))
                sep.lineWidth = 1
                cHairline.setStroke()
                sep.stroke()
            }
        }

        drawText("desertant.com", x: 48, y: CGFloat(height) - 52, font: monoMed16, color: cMist)

        guard let cgImage = ctx.makeImage() else {
            throw RunError("Could not rasterize multi-model scorecard.")
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw RunError("Could not create PNG encoder for scorecard.")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw RunError("Could not encode PNG scorecard.")
        }
        return mutableData as Data
    }

    private static func color(_ hex: String) -> NSColor {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return .black
        }
        let r = CGFloat((value >> 16) & 0xFF) / 255.0
        let g = CGFloat((value >> 8) & 0xFF) / 255.0
        let b = CGFloat(value & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
    }
    #endif

    // MARK: - Clipboard & Open Helpers

    @discardableResult
    static func copyToClipboard(_ text: String) -> Bool {
        let data = Data(text.utf8)
        #if os(macOS)
        return pipeToCommand("/usr/bin/pbcopy", arguments: [], input: data)
        #elseif os(Windows)
        return pipeToCommand("clip.exe", arguments: [], input: data)
        #else
        if let wl = Bench.findExecutable(named: ["wl-copy"]),
           pipeToCommand(wl, arguments: [], input: data) {
            return true
        }
        if let xclip = Bench.findExecutable(named: ["xclip"]),
           pipeToCommand(xclip, arguments: ["-selection", "clipboard"], input: data) {
            return true
        }
        if let xsel = Bench.findExecutable(named: ["xsel"]),
           pipeToCommand(xsel, arguments: ["--clipboard", "--input"], input: data) {
            return true
        }
        return false
        #endif
    }

    @discardableResult
    static func openFile(_ path: String) -> Bool {
        #if os(macOS)
        return runCommand("/usr/bin/open", arguments: [path])
        #elseif os(Linux)
        if let xdg = Bench.findExecutable(named: ["xdg-open"]) {
            return runCommand(xdg, arguments: [path])
        }
        return false
        #else
        return false
        #endif
    }

    private static func pipeToCommand(_ path: String, arguments: [String], input: Data) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let inPipe = Pipe()
        proc.standardInput = inPipe
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            inPipe.fileHandleForWriting.write(input)
            try? inPipe.fileHandleForWriting.close()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func runCommand(_ path: String, arguments: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            return proc.terminationStatus == 0
        } catch {
            return false
        }
    }
}
