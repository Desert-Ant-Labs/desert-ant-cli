@_spi(ClearBindings) import Clear
import Foundation

struct ClearRunner: ModelRunner {
    let id = "clear"
    let inputKind = RunInputKind.file
    let emits: String? = "file"
    let options = [
        RunOption(name: "output", help: "Where to write the result. By default, Clear adds _clear to the input's name."),
        RunOption(name: "force", help: "Replace an existing file instead of writing name-2.ext."),
    ]

    private let model = ClearRunner.makeModel()

    /// Core 7.0.0 pins Clear's weights at v0.4.0, a tag without the `ant/` files its
    /// runtime loads; v0.4.1 holds them with the same checksums. Drop this when core
    /// pins v0.4.1 itself.
    static let weightsRevision = "v0.4.1"

    static func makeModel() -> Clear {
        Clear(directory: nil, cacheRoot: CacheLocation.cacheRootOverride, revision: .exact(weightsRevision))
    }

    func isDownloaded() -> Bool { model.isDownloaded() }
    func download(_ progress: @escaping @Sendable (Double) -> Void) async throws {
        try await model.download(progress: progress)
    }

    struct Result: Encodable {
        let input: String
        let output: String
        let durationSec: Double
        let processingSec: Double
    }

    func run(_ input: String, arguments: RunArguments, out: Output) async throws {
        guard FileManager.default.fileExists(atPath: input) else {
            throw RunError("no file at \(input).")
        }
        let output = try Destination.resolve(
            requested: arguments["output"],
            default: Destination.sibling(of: input, suffix: "_clear",
                                         extension: MediaFormat.outputExtension(for: input, hasVideo: false)),
            input: input,
            force: arguments["force"] == "true"
        )

        let progress = Progress(palette: out.palette, quiet: out.options.quiet)
        let report: Clear.ProgressHandler = { p in
            switch p.phase {
            case .loadingModel: progress.update(nil, label: FirstLoad.label("clear"))
            case .analyzing: progress.update(p.fraction, label: "analyzing")
            case .enhancing: progress.update(p.fraction, label: "enhancing")
            }
        }
        #if canImport(AVFoundation)
        let result = try await model.enhance(path: input, to: output, progress: report)
        #else
        try Media.requireWriter(for: output)
        progress.update(nil, label: "reading audio")
        let channels = try await Media.decodeChannels(input, sampleRate: 48_000)
        let result = try await model.enhance(channels: channels, sampleRate: 48_000, progress: report)
        try Media.write(result.channels, sampleRate: result.sampleRate, to: output)
        #endif
        progress.finish()
        FirstLoad.done("clear")

        if out.isJSON {
            out.emit(Result(input: input, output: output,
                            durationSec: result.durationSec, processingSec: result.processingSec))
            return
        }
        out.line(output)
        // A warning, not a note, so it shows in a pipe too: the file is not the format asked for.
        if let note = MediaFormat.changeNote(from: input, to: output), !out.options.quiet { out.warn(note) }
        out.note("\(Format.spoken(result.durationSec)) of audio in \(Format.elapsed(result.processingSec)), "
                 + Format.realtime(material: result.durationSec, elapsed: result.processingSec) + ".")
    }
}
