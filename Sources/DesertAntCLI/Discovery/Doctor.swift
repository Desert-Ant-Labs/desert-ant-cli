import ArgumentParser
import DesertAntDocuments
import Foundation
import LLM

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check hardware, backends, disk space, cache, and model readiness on this machine."
    )

    @OptionGroup var options: GlobalOptions

    static let lowDiskThresholdBytes: UInt64 = 5 * 1_073_741_824

    struct SystemInfo: Encodable, Equatable {
        let chip: String
        let cpuCores: Int
        let gpu: String?
        let gpuCores: Int?
        let totalMemoryBytes: UInt64
        let unifiedMemory: Bool
        let gpuMemoryBytes: UInt64?
        let os: String
        let arch: String
    }

    struct BackendsInfo: Encodable, Equatable {
        let metal: Bool
        let cuda: Bool
        let vulkan: Bool
        let cpu: Bool
        let coreml: Bool
        let ffmpeg: Bool
    }

    struct DiskInfo: Encodable, Equatable {
        let cachePath: String
        let cacheUsedBytes: Int64
        let freeDiskBytes: UInt64?
        var nonPurgeableFreeBytes: UInt64? = nil
        var reclaimableBytes: UInt64? = nil
        let lowDiskWarning: String?
    }

    struct LLMReadiness: Encodable, Equatable {
        let total: Int
        let fits: Int
        let tight: Int
        let tooLarge: Int
        /// Models neither on disk nor downloadable, left out of fits, tight and recommended.
        let unavailable: Int
        let downloaded: [String]
        let recommended: [String]
    }

    struct Report: Encodable {
        let system: SystemInfo
        let backends: BackendsInfo
        let disk: DiskInfo
        let downloadsDir: String
        let statusDir: String
        let schedulesFile: String
        let cronActiveDir: String
        let llmReadiness: LLMReadiness
        let downloaded: [String]
        let runnable: [String]
        let version: String
        let coreVersion: String
        let latest: String?
        let updateAvailable: Bool
        let updateCommand: String
        let models: Int
        let shipping: Int
        let apiKey: Bool
        let apiKeySource: APIKey.Source?
        let documentExtensions: [String]
    }

    static let hasCoreML: Bool = {
        #if canImport(CoreML)
        true
        #else
        false
        #endif
    }()

    static func buildReport(
        capabilities: LLMDeviceCapabilities = DiskSpaceCheck.unifiedCapabilities(),
        specs: LLMSystemSpecs? = nil,
        cachePath: String = CacheLocation.root,
        downloadsDir: String = DownloadState.defaultDirectory(),
        statusDir: String = ChatStatusFile.defaultDirectory(),
        schedulesFile: String = CronStore.defaultSchedulesFile.path,
        cronActiveDir: String = CronStore.activeDirectory().path,
        cacheUsedBytes: Int64 = CacheLocation.sizeBytes,
        freeDiskBytes: UInt64? = CacheLocation.freeDiskBytes,
        nonPurgeableFreeBytes: UInt64? = DiskSpaceCheck.nonPurgeableFreeBytes(atPath: CacheLocation.root),
        reclaimableBytes: UInt64? = nil,
        downloadedSpecialists: [String] = CacheLocation.downloadedSpecialists,
        downloadedLLMs: [String]? = nil,
        runnable: [String] = Runners.all.keys.sorted(),
        latest: String? = nil,
        updateCommand: String = Release.installSource.updateCommand,
        hasCoreML: Bool = Doctor.hasCoreML,
        hasFFmpeg: Bool = FFmpeg.tools != nil,
        apiKeySource: APIKey.Source? = APIKey.current?.source,
        documentExtensions: [String]? = nil
    ) -> Report {
        let resolvedSpecs = specs ?? LLMSystemSpecs.current(capabilities: capabilities)
        let m = Manifest.shared
        let shipping = m.models.filter(\.ships).count
        let newer = latest.map { Version.isNewer($0, than: Version.cli) } ?? false

        let resolvedFreeDisk = freeDiskBytes ?? capabilities.freeDiskBytes
        let lowWarning: String?
        if let missingMount = CacheLocation.unmountedVolumePath(for: cachePath) {
            lowWarning = "Configured model volume \(missingMount) is not mounted (\(cachePath)). Connect the drive or run `\(Invocation.name) cache location`."
        } else if let free = resolvedFreeDisk, free < lowDiskThresholdBytes {
            lowWarning = "Low disk space: only \(LLMMemory.formatBytes(free)) free on the cache volume (under 5GB). Free up space, run `\(Invocation.name) cache location`, or set DAL_CACHE_DIR."
        } else {
            lowWarning = nil
        }

        let localLLMs: [String]
        if let injected = downloadedLLMs {
            localLLMs = injected
        } else {
            localLLMs = Array(Set(CacheLocation.downloadedLLMs.map(\.id))).sorted()
        }

        var fitsCount = 0
        var tightCount = 0
        var tooLargeCount = 0
        var unavailableCount = 0
        var recommended: [String] = []

        for entry in LLMCatalog.all {
            let local = LLMCatalog.findLocal(for: entry)
            guard local != nil || entry.canDownload else {
                unavailableCount += 1
                continue
            }
            switch LLMCatalog.fit(for: entry, local: local, capabilities: capabilities).label {
            case .tooLarge: tooLargeCount += 1
            case .tight: tightCount += 1
            case .fits:
                fitsCount += 1
                recommended.append(entry.id)
            }
        }

        let system = SystemInfo(
            chip: resolvedSpecs.chip,
            cpuCores: resolvedSpecs.cpuCores,
            gpu: resolvedSpecs.gpu,
            gpuCores: resolvedSpecs.gpuCores,
            totalMemoryBytes: resolvedSpecs.totalMemoryBytes,
            unifiedMemory: resolvedSpecs.unifiedMemory,
            gpuMemoryBytes: resolvedSpecs.gpuMemoryBytes,
            os: resolvedSpecs.os,
            arch: resolvedSpecs.arch
        )
        let backends = BackendsInfo(
            metal: capabilities.hasMetal,
            cuda: capabilities.hasCUDA,
            vulkan: capabilities.hasVulkan,
            cpu: true,
            coreml: hasCoreML,
            ffmpeg: hasFFmpeg
        )
        let resolvedReclaimable = reclaimableBytes ?? CachePruner.scan(cacheRoot: cachePath).reclaimableBytes
        let disk = DiskInfo(
            cachePath: cachePath,
            cacheUsedBytes: cacheUsedBytes,
            freeDiskBytes: resolvedFreeDisk,
            nonPurgeableFreeBytes: nonPurgeableFreeBytes,
            reclaimableBytes: resolvedReclaimable,
            lowDiskWarning: lowWarning
        )
        let readiness = LLMReadiness(
            total: LLMCatalog.all.count,
            fits: fitsCount,
            tight: tightCount,
            tooLarge: tooLargeCount,
            unavailable: unavailableCount,
            downloaded: localLLMs,
            recommended: recommended
        )

        let activeDocExts = documentExtensions ?? DocumentExtensionRegistry.shared
            .listExtensions(workspaceRoot: nil)
            .filter { $0.enabled && $0.trusted && $0.availability.available }
            .map { "\($0.descriptor.id) (\($0.descriptor.extensions.map { ".\($0)" }.joined(separator: ", ")))" }

        return Report(
            system: system,
            backends: backends,
            disk: disk,
            downloadsDir: downloadsDir,
            statusDir: statusDir,
            schedulesFile: schedulesFile,
            cronActiveDir: cronActiveDir,
            llmReadiness: readiness,
            downloaded: downloadedSpecialists,
            runnable: runnable,
            version: Version.cli,
            coreVersion: Version.core,
            latest: latest,
            updateAvailable: newer,
            updateCommand: updateCommand,
            models: m.models.count,
            shipping: shipping,
            apiKey: apiKeySource != nil,
            apiKeySource: apiKeySource,
            documentExtensions: activeDocExts
        )
    }

    static func renderLines(for report: Report, palette p: Palette, width: Int = 80) -> [String] {
        var lines: [String] = []
        let ruleWidth = min(max(56, width), 84)

        func check(_ ok: Bool, _ label: String, note: String? = nil) -> String {
            let status = ok ? p.ok("ok") : p.dim("--")
            let suffix = note.map { "  \(p.faint($0))" } ?? ""
            return "  \(status)  \(label)\(suffix)"
        }

        func field(_ label: String, _ value: String) -> String {
            "  \(p.dim(label.padding(toLength: 13, withPad: " ", startingAt: 0)))\(value)"
        }

        let specs = LLMSystemSpecs(
            chip: report.system.chip,
            cpuCores: report.system.cpuCores,
            gpu: report.system.gpu,
            gpuCores: report.system.gpuCores,
            totalMemoryBytes: report.system.totalMemoryBytes,
            unifiedMemory: report.system.unifiedMemory,
            gpuMemoryBytes: report.system.gpuMemoryBytes,
            os: report.system.os,
            arch: report.system.arch,
            software: "Desert Ant SDK \(report.coreVersion)"
        )

        lines.append(p.heading("System"))
        lines.append(field("Hardware", specs.chipAndGPU))
        lines.append(field("Memory", specs.systemDetail))
        lines.append(field("Platform", specs.osAndArch))
        lines.append("")

        lines.append(p.heading("Backends"))
        lines.append(check(report.backends.metal, "Metal", note: report.backends.metal ? "Apple GPU" : nil))
        // An NVIDIA GPU without the CUDA library falls back to Vulkan (or CPU). Say so, so a
        // missing CUDA line does not read as a missing GPU.
        let nvidiaWithoutCUDA = !report.backends.cuda
            && (report.system.gpu ?? "").localizedCaseInsensitiveContains("nvidia")
        let fallbackBackend = report.backends.vulkan ? "Vulkan" : "CPU"
        #if os(Windows)
        let missingCUDANote = "NVIDIA GPU found without antcuda_llm.dll, so language models use \(fallbackBackend). Re-run install.ps1 to include CUDA"
        #else
        let missingCUDANote = "NVIDIA GPU found without libantcuda_llm.so, so language models use \(fallbackBackend). Run the install script again without DESERTANT_CUDA=0"
        #endif
        let cudaNote: String? = report.backends.cuda
            ? "NVIDIA GPU"
            : (nvidiaWithoutCUDA ? missingCUDANote : nil)
        lines.append(check(report.backends.cuda, "CUDA", note: cudaNote))
        lines.append(check(report.backends.vulkan, "Vulkan", note: report.backends.vulkan ? "Cross-platform GPU" : nil))
        lines.append(check(report.backends.cpu, "CPU", note: "SIMD fallback"))
        lines.append(check(report.backends.coreml, "Core ML", note: report.backends.coreml ? "Apple specialist models" : nil))
        #if !canImport(AVFoundation)
        lines.append(check(
            report.backends.ffmpeg,
            "ffmpeg",
            note: report.backends.ffmpeg ? "audio, video, and images" : "install with \(FFmpeg.installHint)"
        ))
        #else
        lines.append(check(report.backends.ffmpeg, "ffmpeg", note: report.backends.ffmpeg ? "installed" : "optional on macOS"))
        #endif
        lines.append("")

        let r = report.llmReadiness
        lines.append(p.heading("Language models"))
        let unavailable = r.unavailable > 0 ? ", \(p.dim("\(r.unavailable) not published"))" : ""
        let fitSummary = "\(p.ok("\(r.fits) fit")), \(p.warn("\(r.tight) tight")), \(p.dim("\(r.tooLarge) too large"))\(unavailable) of \(r.total) curated models"
        lines.append(field("Readiness", fitSummary))
        if r.downloaded.isEmpty, let first = r.recommended.first {
            lines.append(field("Downloaded", p.dim("none yet, run `\(Invocation.name) pull \(first)`")))
        } else if r.downloaded.isEmpty {
            lines.append(field("Downloaded", p.dim("none yet, run `\(Invocation.name) models` to see what fits")))
        } else {
            lines.append(field("Downloaded", "\(r.downloaded.count) ready: \(r.downloaded.joined(separator: ", "))"))
        }
        lines.append("")

        lines.append(p.heading("Specialist models"))
        lines.append(field("Runnable", "\(report.runnable.count) on this machine: \(report.runnable.joined(separator: ", "))"))
        lines.append(field("Downloaded", report.downloaded.isEmpty
            ? p.dim("none downloaded yet")
            : "\(report.downloaded.count) ready: \(report.downloaded.joined(separator: ", "))"))
        lines.append(field("Catalog", "\(report.models) models, \(report.shipping) with a live SDK"))
        lines.append("")

        if !report.documentExtensions.isEmpty {
            lines.append(p.heading("Document extensions"))
            lines.append(field("Active", "\(report.documentExtensions.count) ready: \(report.documentExtensions.joined(separator: "; "))"))
            lines.append("")
        }

        lines.append(p.heading("Disk and cache"))
        lines.append(field("Path", report.disk.cachePath))
        lines.append(field("Used", CacheLocation.human(report.disk.cacheUsedBytes)))
        if let free = report.disk.freeDiskBytes {
            let freeText = LLMMemory.formatBytes(free)
            let styled = report.disk.lowDiskWarning != nil ? p.warn("\(freeText) free") : p.ok("\(freeText) free")
            lines.append(field("Available", styled))
        }
        if let reclaimable = report.disk.reclaimableBytes, reclaimable > 0 {
            let recText = LLMMemory.formatBytes(reclaimable)
            lines.append(field("Reclaimable", "\(p.warn(recText)) \(p.faint("(run `\(Invocation.name) cache prune --yes`)"))"))
        }
        if let warning = report.disk.lowDiskWarning {
            lines.append("  \(p.warn(warning))")
        }
        lines.append("")

        lines.append(p.heading("Version"))
        lines.append(field("CLI / SDK", "desertant \(report.version), Desert Ant SDK \(report.coreVersion)"))
        if let latest = report.latest, report.updateAvailable {
            lines.append("  \(p.ok("\(latest) is out")). Run \(p.bold(report.updateCommand)).")
        } else if report.latest != nil {
            lines.append("  \(p.dim("up to date"))")
        } else {
            lines.append("  \(p.dim("could not check for a newer release"))")
        }
        lines.append("")

        lines.append(p.heading("API key"))
        switch report.apiKeySource {
        case .environment?: lines.append(check(true, "set, from DAL_API_KEY"))
        case .saved?: lines.append(check(true, "set, saved by `desertant auth login`"))
        case nil: lines.append(check(false, "not set. You only need an API key when you use our models in production."))
        }
        lines.append(p.rule(ruleWidth))
        lines.append("")
        return lines
    }

    func run() async throws {
        let out = Output(options: options)
        let latest = await Release.latest()
        let report = Self.buildReport(latest: latest)

        if out.isJSON {
            out.emit(report)
            return
        }

        Brand.header(out)
        for line in Self.renderLines(for: report, palette: out.palette, width: Terminal.columns) {
            out.line(line)
        }
    }
}
