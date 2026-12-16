import ArgumentParser
import Foundation

struct Cache: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cache",
        abstract: "Show or clear the downloaded model cache."
    )

    enum Action: String, ExpressibleByArgument {
        case clean
        case clear
        case path
        case status
    }

    @Argument(help: "Optional action: clean (or clear) or path.")
    var action: Action?

    @Flag(name: .long, help: "Print only the cache directory.")
    var path = false

    @Flag(name: [.customLong("clean"), .customLong("clear")], help: "Delete every downloaded model.")
    var clean = false

    @Flag(name: .long, help: "Confirm --clean without the prompt.")
    var force = false

    @OptionGroup var options: GlobalOptions

    var wantsPath: Bool { path || action == .path }
    var wantsClean: Bool { clean || action == .clean || action == .clear }

    func validate() throws {
        if wantsPath && wantsClean {
            throw ValidationError("Pass either --path or --clean, not both.")
        }
    }

    struct Report: Encodable {
        let path: String
        let sizeBytes: Int64
        let size: String
        let freeDiskBytes: UInt64?
        let freeDisk: String?
        let downloaded: [String]
        let llms: [DownloadedLLMInfo]
    }

    func run() throws {
        let out = Output(options: options)
        let root = CacheLocation.root

        if wantsPath {
            print(root)
            return
        }

        if wantsClean {
            guard force else {
                if out.isJSON {
                    throw RunError("Refusing to delete \(root) without --force. Run again with --clean --force to confirm.")
                }
                out.warn("This deletes every downloaded model under \(root), a directory other Desert Ant apps share.")
                out.warn("Run again with --clean --force to confirm, or `\(Invocation.name) rm <model>` to delete one model.")
                throw ExitCode.failure
            }
            if FileManager.default.fileExists(atPath: root) {
                try FileManager.default.removeItem(atPath: root)
            }
            if out.isJSON { out.emit(["cleaned": true]) } else {
                out.line("\(out.palette.accent("cleaned"))  the cache is empty.")
            }
            return
        }

        let bytes = CacheLocation.sizeBytes
        let freeBytes = CacheLocation.freeDiskBytes
        let downloaded = CacheLocation.downloadedSpecialists
        let llms = CacheLocation.downloadedLLMs
        if out.isJSON {
            out.emit(Report(
                path: root,
                sizeBytes: bytes,
                size: CacheLocation.human(bytes),
                freeDiskBytes: freeBytes,
                freeDisk: freeBytes.map(LLMMemory.formatBytes),
                downloaded: downloaded,
                llms: llms
            ))
            return
        }

        let p = out.palette
        out.line()
        out.line("\(p.dim("path         "))\(root)")
        out.line("\(p.dim("cache size   "))\(CacheLocation.human(bytes))")
        if let freeBytes {
            let freeLabel = LLMMemory.formatBytes(freeBytes)
            let styled = freeBytes < 5 * 1_073_741_824 ? p.warn("\(freeLabel) free") : p.ok("\(freeLabel) free")
            out.line("\(p.dim("volume free  "))\(styled)")
        }
        out.line("\(p.dim("specialists  "))\(downloaded.isEmpty ? p.dim("none downloaded yet") : downloaded.joined(separator: ", "))")
        if llms.isEmpty {
            out.line("\(p.dim("llms         "))\(p.dim("none downloaded yet"))")
        } else {
            out.line("\(p.dim("llms         "))\(llms.count) ready")
            for item in llms {
                let size = item.sizeBytes > 0 ? LLMMemory.formatBytes(item.sizeBytes) : "-"
                let label = "\(item.id) (\(item.edition), \(size))"
                out.line("               \(p.model(label))  \(p.faint(item.path))")
            }
        }
        out.line()
    }
}
