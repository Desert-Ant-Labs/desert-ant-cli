import ArgumentParser
import Foundation

struct RenderCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "render",
        abstract: "Compile a Markdown report with charts and tables into a standalone offline HTML document."
    )

    @Argument(help: "Input Markdown file (.md) containing prose, tables, and ```canvas / ```viz / ```chart blocks.")
    var input: String

    @Option(name: [.short, .long], help: "Output HTML file path (defaults to <input>.html).")
    var output: String?

    @Option(name: .long, help: "Path to a JSON theme override file.")
    var theme: String?

    @Option(name: .long, help: "Theme mode: light (default paper), dark, or auto.")
    var preset: String?

    @Option(name: .long, help: "Chart palette: editorial, focus, sage, slate, terracotta, or mono.")
    var palette: String?

    @Option(name: .long, help: "Primary accent hex color (for example #2563eb).")
    var accent: String?

    @Option(name: .long, help: "Body and heading font family stack.")
    var font: String?

    @Option(name: .long, help: "Monospace font family for numerals and code.")
    var mono: String?

    @Option(name: .long, help: "Corner radius in pixels (0 to 24).")
    var radius: Double?

    @Option(name: .long, help: "Footer text shown at the bottom of the report.")
    var footer: String?

    @Flag(name: .long, help: "Open the generated HTML file in the default browser.")
    var open: Bool = false

    func run() throws {
        let inURL = URL(fileURLWithPath: input).standardizedFileURL
        guard FileManager.default.fileExists(atPath: inURL.path) else {
            throw ValidationError("Input file not found: \(input)")
        }
        let markdown = try String(contentsOf: inURL, encoding: .utf8)

        let outURL: URL
        if let output {
            outURL = URL(fileURLWithPath: output).standardizedFileURL
        } else {
            outURL = inURL.deletingPathExtension().appendingPathExtension("html")
        }

        let themeURL = theme.map { URL(fileURLWithPath: $0).standardizedFileURL }
        let overrides = AntCanvasBridge.ThemeOverrides(
            preset: preset,
            palette: palette,
            font: font,
            mono: mono,
            accent: accent,
            radius: radius,
            footer: footer
        )

        let html = try AntCanvasBridge.compileDocument(
            markdown: markdown,
            workspaceRoot: inURL.deletingLastPathComponent(),
            themeFile: themeURL,
            overrides: overrides
        )
        try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try html.write(to: outURL, atomically: true, encoding: .utf8)
        print("Wrote \(outURL.path) (\(ByteCountFormatter.string(fromByteCount: Int64(html.utf8.count), countStyle: .file)))")

        if open {
            #if os(macOS)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = [outURL.path]
            try? proc.run()
            #endif
        }
    }
}
