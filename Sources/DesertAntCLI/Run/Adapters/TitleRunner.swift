#if TITLE || os(Linux) || os(Windows)
import Foundation
import Title

// Apple runs MLX in a build made with DESERTANT_MLX=1. Linux and Windows use the
// LiteRT-LM bundle through the same core `Titles` API.

struct TitleRunner: ModelRunner {
    let id = "title"
    let inputKind = RunInputKind.text

    func isDownloaded() -> Bool { TitleModel.isAvailable() }
    func download(_ progress: @escaping @Sendable (Double) -> Void) async throws {
        _ = try await TitleModel.resolve { progress($0.fraction) }
    }

    struct Document: Encodable {
        let title: String
        let description: String
    }

    func run(_ input: String, arguments: RunArguments, out: Output) async throws {
        let progress = Progress(palette: out.palette, quiet: out.options.quiet)
        progress.update(nil, label: FirstLoad.label("title"))
        let stored = try await TitleModel.resolve { _ in }
        let titles = try await Titles(directory: URL(fileURLWithPath: stored.rootPath))
        progress.update(nil, label: "writing")
        let card = try await titles.describe(input)
        progress.finish()
        FirstLoad.done("title")

        if out.isJSON {
            out.emit(Document(title: card.title, description: card.description))
            return
        }
        out.line(out.palette.bold(card.title))
        out.line(card.description)
    }
}
#endif
