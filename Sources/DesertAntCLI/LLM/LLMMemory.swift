import Foundation
import LLM
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if os(macOS)
import IOKit
import Metal
#endif

struct LLMSystemSpecs: Encodable, Sendable, Equatable {
    let chip: String
    let cpuCores: Int
    let gpu: String?
    let gpuCores: Int?
    let totalMemoryBytes: UInt64
    let unifiedMemory: Bool
    let gpuMemoryBytes: UInt64?
    let os: String
    let arch: String
    let software: String

    var chipAndGPU: String {
        if let gpuCores, gpuCores > 0 {
            return "\(chip) · \(gpuCores)-core GPU"
        }
        if let gpu, !gpu.isEmpty, gpu.caseInsensitiveCompare(chip) != .orderedSame {
            return "\(chip) · \(gpu)"
        }
        if cpuCores > 0 {
            return "\(chip) · \(cpuCores)-core CPU"
        }
        return chip
    }

    /// Shorter chip and GPU label for tight card columns and header pills.
    var compactChipAndGPU: String {
        let shortChip = LLMMemory.compactChipName(chip)
        if let gpuCores, gpuCores > 0 {
            return "\(shortChip) · \(gpuCores)-core GPU"
        }
        if let gpu, !gpu.isEmpty, gpu.caseInsensitiveCompare(shortChip) != .orderedSame {
            var shortGPU = LLMMemory.compactGPUName(gpu, short: true)
            if shortChip.lowercased().hasPrefix("amd "), shortGPU.lowercased().hasPrefix("amd ") {
                shortGPU = String(shortGPU.dropFirst(4))
            } else if shortChip.lowercased().hasPrefix("intel "), shortGPU.lowercased().hasPrefix("intel ") {
                shortGPU = String(shortGPU.dropFirst(6))
            }
            return "\(shortChip) · \(shortGPU)"
        }
        if cpuCores > 0 {
            return "\(shortChip) · \(cpuCores)-core CPU"
        }
        return shortChip
    }

    var memorySummary: String {
        let total = LLMMemory.formatBytes(totalMemoryBytes)
        if unifiedMemory {
            return "\(total) unified"
        }
        if let vram = gpuMemoryBytes, vram > 0 {
            return "\(total) RAM · \(LLMMemory.formatBytes(vram)) VRAM"
        }
        return "\(total) RAM"
    }

    var systemDetail: String {
        if unifiedMemory, cpuCores > 0 {
            return "\(memorySummary) · \(cpuCores)-core CPU"
        }
        return memorySummary
    }

    var osAndArch: String {
        "\(os) · \(arch)"
    }

    func pillSummary(backend: String) -> String {
        var parts = [chipAndGPU, memorySummary]
        if !backend.isEmpty {
            parts.append(backend)
        }
        return parts.joined(separator: " · ")
    }

    func compactPillSummary(backend: String, maxChars: Int = 72) -> String {
        let full = pillSummary(backend: backend)
        if full.count <= maxChars {
            return full
        }
        var parts = [compactChipAndGPU, memorySummary]
        if !backend.isEmpty {
            parts.append(backend)
        }
        return parts.joined(separator: " · ")
    }

    func compactSpecLine(weightFileBytes: UInt64) -> String {
        var parts = [chipAndGPU, memorySummary, osAndArch]
        if weightFileBytes > 0 {
            parts.append("\(LLMMemory.formatBytes(weightFileBytes)) .antk")
        }
        parts.append(software)
        return parts.joined(separator: " · ")
    }

    static func current(
        capabilities: LLMDeviceCapabilities = .current(),
        software: String = LLMMemory.softwareSummary()
    ) -> LLMSystemSpecs {
        let rawChip = LLMMemory.rawChipName()
        let chip = LLMMemory.compactChipName(rawChip)
        let cpuCores = ProcessInfo.processInfo.processorCount
        let totalMem = capabilities.totalMemoryBytes > 0
            ? capabilities.totalMemoryBytes
            : LLMMemory.physicalMemoryBytes

        var gpuName = capabilities.gpuDeviceName
        var gpuCores: Int? = nil
        var unified = false
        var gpuMem = capabilities.gpuMemoryBytes

        #if os(macOS)
        if let device = MTLCreateSystemDefaultDevice() {
            if gpuName == nil || gpuName?.isEmpty == true {
                gpuName = device.name
            }
            unified = device.hasUnifiedMemory
        }
        gpuCores = LLMMemory.appleGPUCoreCount()
        if unified {
            gpuMem = nil
        }
        #endif

        // An integrated GPU on Vulkan has no video memory of its own: the figure core plans against is system memory.
        let sharedGPU = capabilities.vulkanSharesSystemMemory && !capabilities.hasCUDA
        if sharedGPU {
            gpuMem = nil
        }

        if !unified && !capabilities.hasMetal {
            if let existing = gpuName, !existing.isEmpty {
                gpuName = LLMMemory.compactGPUName(existing)
            }
            let needsName = gpuName == nil || gpuName?.isEmpty == true
            let needsVRAM = !sharedGPU && (gpuMem == nil || gpuMem == 0)
            if needsName || needsVRAM {
                let probed = LLMMemory.probedDiscreteGPU()
                if needsName, let pName = probed.name, !pName.isEmpty {
                    gpuName = LLMMemory.compactGPUName(pName)
                }
                if needsVRAM {
                    if LLMMemory.isIntegratedOrSoftwareGPU(gpuName: gpuName, rawCPUName: rawChip) {
                        gpuMem = nil
                    } else if let vram = probed.vramBytes, vram > 0,
                              LLMMemory.gpuVendorsCompatible(primary: gpuName, probed: probed.name) {
                        gpuMem = vram
                    }
                }
            }
            if gpuMem == 0 {
                gpuMem = nil
            }
        }

        return LLMSystemSpecs(
            chip: chip,
            cpuCores: cpuCores,
            gpu: gpuName,
            gpuCores: gpuCores,
            totalMemoryBytes: totalMem,
            unifiedMemory: unified,
            gpuMemoryBytes: gpuMem,
            os: LLMMemory.osVersionString(),
            arch: LLMMemory.architecture(),
            software: software
        )
    }
}

enum LLMMemory {
    private static let gib: UInt64 = 1_073_741_824

    static func softwareSummary() -> String {
        "Desert Ant SDK \(Version.core)"
    }

    /// Current active memory footprint (`phys_footprint` on macOS, `RssAnon + RssShmem` on Linux).
    /// Excludes clean file-backed mmap pages so mapped `.antk` weights are not counted as dirty memory.
    static func currentDirtyBytes() -> UInt64 {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
        #elseif os(Linux)
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else { return 0 }
        return linuxDirtyBytes(fromProcStatus: status)
        #else
        return 0
        #endif
    }

    /// Total resident physical memory (`VmRSS` on Linux, nil on platforms without a separate RSS figure).
    static func currentRSSBytes() -> UInt64? {
        currentMemorySnapshot().rssBytes
    }

    /// Reads active dirty memory and (on Linux) total `VmRSS` in one `/proc/self/status` read.
    static func currentMemorySnapshot() -> (dirtyBytes: UInt64, rssBytes: UInt64?) {
        #if os(Linux)
        guard let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) else {
            return (0, nil)
        }
        let dirty = linuxDirtyBytes(fromProcStatus: status)
        let rss = linuxRSSBytes(fromProcStatus: status)
        return (dirty, rss > 0 ? rss : nil)
        #else
        return (currentDirtyBytes(), nil)
        #endif
    }

    /// Reads anonymous + shared resident memory (`RssAnon + RssShmem`) from `/proc/<pid>/status`, in bytes,
    /// leaving out clean file-backed `RssFile` pages from mapped `.antk` weights.
    /// Falls back to `VmRSS:` only when neither `RssAnon:` nor `RssShmem:` is present.
    static func linuxDirtyBytes(fromProcStatus status: String) -> UInt64 {
        var anonShmemKiB: UInt64 = 0
        var sawAnonOrShmem = false
        var vmRSSKiB: UInt64 = 0
        for line in status.split(separator: "\n") {
            if line.hasPrefix("RssAnon:") || line.hasPrefix("RssShmem:") {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 2, let value = UInt64(fields[1]) {
                    anonShmemKiB += value
                    sawAnonOrShmem = true
                }
            } else if line.hasPrefix("VmRSS:") {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 2, let value = UInt64(fields[1]) {
                    vmRSSKiB = value
                }
            }
        }
        let kib = sawAnonOrShmem ? anonShmemKiB : vmRSSKiB
        return kib * 1024
    }

    /// Reads total resident memory (`VmRSS`, falling back to `RssAnon + RssFile + RssShmem`)
    /// from `/proc/<pid>/status`, in bytes.
    static func linuxRSSBytes(fromProcStatus status: String) -> UInt64 {
        var vmRSSKiB: UInt64 = 0
        var sumKiB: UInt64 = 0
        for line in status.split(separator: "\n") {
            if line.hasPrefix("VmRSS:") {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 2, let value = UInt64(fields[1]) {
                    vmRSSKiB = value
                }
            } else if line.hasPrefix("RssAnon:") || line.hasPrefix("RssFile:") || line.hasPrefix("RssShmem:") {
                let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                if fields.count >= 2, let value = UInt64(fields[1]) {
                    sumKiB += value
                }
            }
        }
        let kib = vmRSSKiB > 0 ? vmRSSKiB : sumKiB
        return kib * 1024
    }

    static var physicalMemoryBytes: UInt64 {
        ProcessInfo.processInfo.physicalMemory
    }

    static func chipName() -> String {
        compactChipName(rawChipName())
    }

    static func rawChipName() -> String {
        #if canImport(Darwin)
        var size: Int = 0
        if sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 {
                let len = buf.firstIndex(of: 0) ?? buf.count
                let raw = String(decoding: buf.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty { return raw }
            }
        }
        return "Apple Silicon"
        #elseif os(Linux)
        if let text = try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8) {
            // x86 names the CPU in "model name". Arm has none, and a board such as a
            // Raspberry Pi names itself in "Model" or "Hardware" instead.
            var fields: [String: String] = [:]
            for line in text.split(separator: "\n") {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespacesAndNewlines)
                if fields[key] == nil, !value.isEmpty { fields[key] = value }
            }
            for key in ["model name", "model", "hardware"] {
                if let value = fields[key], !value.allSatisfy(\.isNumber) { return value }
            }
        }
        if let model = try? String(contentsOfFile: "/sys/firmware/devicetree/base/model", encoding: .utf8) {
            let value = model.trimmingCharacters(in: CharacterSet(charactersIn: "\0").union(.whitespacesAndNewlines))
            if !value.isEmpty { return value }
        }
        return "Host CPU"
        #elseif os(Windows)
        if let id = ProcessInfo.processInfo.environment["PROCESSOR_IDENTIFIER"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return id
        }
        return "Host CPU"
        #else
        return "Host CPU"
        #endif
    }

    /// Trims CPU brand noise such as `"(R)"`, `"(TM)"`, a `"13th Gen "` prefix, `" 16-Core Processor"`,
    /// clock speeds, and trailing APU `" w/ Radeon ..."` clauses, keeping the chip model name.
    static func compactChipName(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "(R)", with: "")
            .replacingOccurrences(of: "(r)", with: "")
            .replacingOccurrences(of: "(TM)", with: "")
            .replacingOccurrences(of: "(tm)", with: "")
            .replacingOccurrences(of: "\u{00AE}", with: "")
            .replacingOccurrences(of: "\u{2122}", with: "")

        let patterns = [
            #"^(?i)\d+(?:st|nd|rd|th)\s+Gen\s+"#,
            #"(?i)\s+\d+-Core\s+Processor.*$"#,
            #"(?i)\s+w/\s+.*$"#,
            #"(?i)\s+with\s+Radeon.*$"#,
            #"(?i)\s+(?:CPU\s+)?@\s*[0-9.]+\s*[GM]Hz.*$"#,
            #"(?i)\s+CPU$"#,
            #"(?i)\s+Processor$"#,
        ]
        for pattern in patterns {
            s = s.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }
        let collapsed = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : collapsed
    }

    /// Strips Vulkan driver suffixes such as `"(RADV PHOENIX)"`. With `short`, also shortens
    /// `"NVIDIA GeForce "` to `"NVIDIA "` and `"AMD Radeon "` to `"Radeon "`.
    static func compactGPUName(_ raw: String, short: Bool = false) -> String {
        var s = raw
            .replacingOccurrences(of: "(R)", with: "")
            .replacingOccurrences(of: "(r)", with: "")
            .replacingOccurrences(of: "(TM)", with: "")
            .replacingOccurrences(of: "(tm)", with: "")
            .replacingOccurrences(of: "\u{00AE}", with: "")
            .replacingOccurrences(of: "\u{2122}", with: "")

        let driverPatterns = [
            #"(?i)\s*\((?:RADV|NVK|ANV|LLVM\b|MESA)[^)]*\)"#,
            #"(?i)\s+Graphics$"#,
        ]
        s = s.replacingOccurrences(of: driverPatterns[0], with: "", options: .regularExpression)
        // Strip trailing " Graphics" when preceded by a model token (e.g. "Radeon 780M Graphics"),
        // while preserving bare "Intel UHD Graphics" or "AMD Radeon Graphics".
        if s.range(of: #"(?i)(?:Radeon|Arc|Iris|GeForce|RTX|GTX)\s+\S+\s+Graphics$"#, options: .regularExpression) != nil {
            s = s.replacingOccurrences(of: driverPatterns[1], with: "", options: .regularExpression)
        }
        if short {
            s = s.replacingOccurrences(of: "NVIDIA GeForce ", with: "NVIDIA ")
            s = s.replacingOccurrences(of: "AMD Radeon ", with: "Radeon ")
        }
        let collapsed = s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.isEmpty ? raw.trimmingCharacters(in: .whitespacesAndNewlines) : collapsed
    }

    private static let cachedDiscreteGPU: (name: String?, vramBytes: UInt64?) = probeDiscreteGPUUncached()

    /// Cached discrete GPU name and dedicated VRAM fallback on Linux and Windows.
    static func probedDiscreteGPU() -> (name: String?, vramBytes: UInt64?) {
        cachedDiscreteGPU
    }

    static func parseNvidiaSmiCSV(_ output: String) -> (name: String?, vramBytes: UInt64?) {
        var bestName: String? = nil
        var bestVRAM: UInt64 = 0
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: ",", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard let name = parts.first, !name.isEmpty else { continue }
            var vram: UInt64 = 0
            if parts.count >= 2 {
                let digits = parts[1].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? parts[1]
                if let mib = UInt64(digits), mib > 0 {
                    vram = mib * 1_048_576
                }
            }
            if bestName == nil || vram > bestVRAM {
                bestName = name
                bestVRAM = vram
            }
        }
        return (bestName, bestVRAM > 0 ? bestVRAM : nil)
    }

    private static func probeDiscreteGPUUncached() -> (name: String?, vramBytes: UInt64?) {
        #if os(Linux)
        let nvidia = queryNvidiaSmi()
        let sysfs = queryLinuxSysfsVRAM()
        if let nvVRAM = nvidia.vramBytes, nvVRAM >= (sysfs.vramBytes ?? 0) {
            return nvidia
        }
        if let sysVRAM = sysfs.vramBytes, sysVRAM > 0 {
            return (sysfs.name ?? nvidia.name, sysVRAM)
        }
        if nvidia.name != nil {
            return nvidia
        }
        return sysfs
        #elseif os(Windows)
        return queryNvidiaSmi()
        #else
        return (nil, nil)
        #endif
    }

    #if os(Linux)
    private static func queryLinuxSysfsVRAM() -> (name: String?, vramBytes: UInt64?) {
        let drmRoot = "/sys/class/drm"
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: drmRoot) else {
            return (nil, nil)
        }
        let cards = entries.filter { name in
            guard name.hasPrefix("card") else { return false }
            let suffix = name.dropFirst(4)
            return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
        }.sorted()

        let cpuHasAPURadeon = rawChipName().range(of: #"(?i)\bw/\s*Radeon\b|\bwith\s+Radeon\b"#, options: .regularExpression) != nil
        var amdCardCount = 0
        for card in cards {
            let vendorPath = "\(drmRoot)/\(card)/device/vendor"
            if let v = (try? String(contentsOfFile: vendorPath, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               v == "0x1002" {
                amdCardCount += 1
            }
        }

        var bestVRAM: UInt64 = 0
        var bestName: String? = nil
        for card in cards {
            let devDir = "\(drmRoot)/\(card)/device"
            let vramPath = "\(devDir)/mem_info_vram_total"
            guard let raw = try? String(contentsOfFile: vramPath, encoding: .utf8),
                  let bytes = UInt64(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  bytes >= 2 * gib else {
                continue
            }
            let vendor = (try? String(contentsOfFile: "\(devDir)/vendor", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            // An AMD APU with a single Radeon DRM node shares system RAM; its BIOS UMA carveout is not separate VRAM.
            if vendor == "0x1002", cpuHasAPURadeon, amdCardCount <= 1 {
                continue
            }
            let prodName = (try? String(contentsOfFile: "\(devDir)/product_name", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let prodName, !prodName.isEmpty, isIntegratedOrSoftwareGPU(gpuName: prodName, rawCPUName: rawChipName()) {
                continue
            }
            if bytes > bestVRAM {
                bestVRAM = bytes
                if let prodName, !prodName.isEmpty {
                    bestName = prodName
                }
            }
        }
        return (bestName, bestVRAM > 0 ? bestVRAM : nil)
    }
    #endif

    #if os(Linux) || os(Windows)
    private static func queryNvidiaSmi() -> (name: String?, vramBytes: UInt64?) {
        let fm = FileManager.default
        var binary: String? = SearchPath.find("nvidia-smi", in: SearchPath.current)
        #if os(Linux)
        if binary == nil {
            for candidate in ["/usr/bin/nvidia-smi", "/usr/local/bin/nvidia-smi"] where fm.isExecutableFile(atPath: candidate) {
                binary = candidate
                break
            }
        }
        #elseif os(Windows)
        if binary == nil {
            let sysRoot = ProcessInfo.processInfo.environment["SystemRoot"] ?? #"C:\Windows"#
            let candidates = [
                sysRoot + #"\System32\nvidia-smi.exe"#,
                #"C:\Program Files\NVIDIA Corporation\NVSMI\nvidia-smi.exe"#,
            ]
            for candidate in candidates where fm.fileExists(atPath: candidate) {
                binary = candidate
                break
            }
        }
        #endif
        guard let exe = binary else { return (nil, nil) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: exe)
        proc.arguments = ["--query-gpu=name,memory.total", "--format=csv,noheader,nounits"]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice

        final class OutputBox: @unchecked Sendable {
            var data = Data()
        }
        let box = OutputBox()
        let done = DispatchSemaphore(value: 0)
        do {
            try proc.run()
        } catch {
            return (nil, nil)
        }
        DispatchQueue.global(qos: .utility).async {
            box.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            done.signal()
        }
        if done.wait(timeout: .now() + 1.5) == .timedOut {
            proc.terminate()
            return (nil, nil)
        }
        guard proc.terminationStatus == 0,
              let text = String(data: box.data, encoding: .utf8) else {
            return (nil, nil)
        }
        return parseNvidiaSmiCSV(text)
    }
    #endif

    static func isIntegratedOrSoftwareGPU(gpuName: String?, rawCPUName: String) -> Bool {
        guard let gpuName, !gpuName.isEmpty else { return false }
        let lower = gpuName.lowercased()
        let swTokens = [
            "llvmpipe", "lavapipe", "microsoft basic render", "swiftshader",
            "radv phoenix", "radv rembrandt", "radv raphael", "radv renoir",
            "radv cezanne", "radv vangogh", "radv strix", "radv gfx1103",
            "intel uhd", "intel(r) uhd", "iris xe", "iris plus",
        ]
        if swTokens.contains(where: { lower.contains($0) }) {
            return true
        }
        // Mobile / APU Radeon models like Radeon 780M, 760M, 680M, 890M, 880M, 8060S, 8050S.
        if gpuName.range(of: #"(?i)\bRadeon\s+(?:\d{3}M|80[56]0S)\b"#, options: .regularExpression) != nil {
            return true
        }
        // A bare integrated name such as "AMD Radeon Graphics" or "Intel Graphics", with no RX, PRO,
        // Instinct, or W-series identifier.
        if lower == "amd radeon graphics" || lower == "radeon graphics" || lower == "intel graphics" || lower == "intel(r) graphics" {
            return true
        }
        if let wRange = rawCPUName.range(of: #"(?i)\bw/\s+"#, options: .regularExpression) {
            let apuPart = compactGPUName(String(rawCPUName[wRange.upperBound...])).lowercased()
            if !apuPart.isEmpty, lower.contains(apuPart) {
                return true
            }
        }
        return false
    }

    fileprivate static func gpuVendorsCompatible(primary: String?, probed: String?) -> Bool {
        guard let primary, !primary.isEmpty, let probed, !probed.isEmpty else {
            return true
        }
        func vendor(of s: String) -> String? {
            let l = s.lowercased()
            if l.contains("nvidia") || l.contains("geforce") || l.contains("rtx") || l.contains("quadro") || l.contains("tesla") {
                return "nvidia"
            }
            if l.contains("amd") || l.contains("radeon") || l.contains("instinct") {
                return "amd"
            }
            if l.contains("intel") || l.contains("arc") {
                return "intel"
            }
            return nil
        }
        if let v1 = vendor(of: primary), let v2 = vendor(of: probed) {
            return v1 == v2
        }
        return true
    }

    #if os(macOS)
    static func appleGPUCoreCount() -> Int? {
        guard let matching = IOServiceMatching("AGXAccelerator") else { return nil }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            if let prop = IORegistryEntryCreateCFProperty(
                service,
                "gpu-core-count" as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? NSNumber {
                let count = prop.intValue
                if count > 0 { return count }
            }
        }
        return nil
    }
    #endif

    static func osVersionString() -> String {
        #if os(macOS)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        if v.patchVersion > 0 {
            return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
        }
        return "macOS \(v.majorVersion).\(v.minorVersion)"
        #elseif os(Linux)
        if let text = try? String(contentsOfFile: "/etc/os-release", encoding: .utf8) {
            for line in text.split(separator: "\n") where line.hasPrefix("PRETTY_NAME=") {
                let raw = String(line.dropFirst("PRETTY_NAME=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"' \t\r"))
                if !raw.isEmpty { return raw }
            }
        }
        return "Linux"
        #elseif os(Windows)
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "Windows \(v.majorVersion).\(v.minorVersion)"
        #else
        return ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }

    static func architecture() -> String {
        #if canImport(Darwin) || canImport(Glibc)
        var info = utsname()
        if uname(&info) == 0 {
            let machineSize = MemoryLayout.size(ofValue: info.machine)
            let machine = withUnsafePointer(to: &info.machine) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: machineSize) { cstr in
                    String(cString: cstr)
                }
            }.trimmingCharacters(in: .whitespacesAndNewlines)
            if !machine.isEmpty { return machine }
        }
        #endif
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    static func hardwareSummary(backend: String? = nil) -> String {
        let specs = LLMSystemSpecs.current()
        if specs.unifiedMemory {
            var parts = [specs.chip, formatBytes(specs.totalMemoryBytes)]
            if let backend, !backend.isEmpty {
                parts.append(backend)
            }
            return parts.joined(separator: "  ·  ")
        }

        var parts = [specs.chip]
        if let gpu = specs.gpu, !gpu.isEmpty, gpu.caseInsensitiveCompare(specs.chip) != .orderedSame {
            var cleanGPU = compactGPUName(gpu)
            if specs.chip.lowercased().hasPrefix("amd "), cleanGPU.lowercased().hasPrefix("amd ") {
                cleanGPU = String(cleanGPU.dropFirst(4))
            } else if specs.chip.lowercased().hasPrefix("intel "), cleanGPU.lowercased().hasPrefix("intel ") {
                cleanGPU = String(cleanGPU.dropFirst(6))
            }
            parts.append(cleanGPU)
        }
        parts.append(specs.memorySummary)
        if let backend, !backend.isEmpty {
            parts.append(backend)
        }
        return parts.joined(separator: "  ·  ")
    }

    static func formatBytes(_ bytes: UInt64) -> String {
        let gib = Double(bytes) / 1_073_741_824.0
        if gib >= 10.0 {
            let rounded = (gib * 10).rounded() / 10
            if rounded.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int(rounded))GB"
            }
            return String(format: "%.1fGB", rounded)
        }
        if gib >= 1.0 {
            return String(format: "%.1fGB", gib)
        }
        let mib = Double(bytes) / 1_048_576.0
        if mib >= 1.0 {
            return String(format: "%.0fMB", mib)
        }
        let kib = Double(bytes) / 1024.0
        if kib >= 1.0 {
            return String(format: "%.0fKB", kib)
        }
        return "\(bytes)B"
    }
}
