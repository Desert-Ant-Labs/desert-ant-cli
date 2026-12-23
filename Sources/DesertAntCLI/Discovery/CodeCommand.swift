import ArgumentParser
import Foundation
import LLM

enum CodeLanguage: String, CaseIterable, ExpressibleByArgument, Sendable {
    case swift
    case kotlin
    case js
    case python
    case curl

    /// The names people type for these languages, beside the canonical ones.
    init?(argument: String) {
        switch argument.lowercased() {
        case "swift": self = .swift
        case "kotlin", "kt": self = .kotlin
        case "js", "javascript", "ts", "typescript", "node": self = .js
        case "python", "py": self = .python
        case "curl", "sh", "shell", "bash": self = .curl
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .swift: "Swift"
        case .kotlin: "Kotlin"
        case .js: "TypeScript / JS"
        case .python: "Python"
        case .curl: "cURL"
        }
    }
}

struct GeneratedSDKSnippet: Equatable, Encodable, Sendable {
    let modelID: String
    let language: String
    let sdkVersion: String
    let install: String
    let code: String
}

enum SDKCodeGenerator {
    static func generateForLLM(
        entry: CuratedLLM,
        edition: LLMEdition = .desertAntSilver,
        language: CodeLanguage = .swift,
        systemPrompt: String? = nil,
        diffusion: LLMDiffusionOptions? = nil,
        samplePrompt: String = "Explain how memory-mapped weights speed up on-device inference."
    ) -> GeneratedSDKSnippet {
        let sdkVer = Manifest.shared.sdkVersion
        let safePrompt = escapeDoubleQuoted(samplePrompt)
        let serveTarget = edition == .desertAnt ? "\(entry.id) --standard" : entry.id

        switch language {
        case .swift:
            let rawSymbol = entry.swiftDescriptorSymbol ?? ".qwen35_4B"
            let symbol = rawSymbol.hasPrefix(".") ? String(rawSymbol.dropFirst()) : rawSymbol
            let modelRef = edition == .desertAnt ? ".\(symbol)Standard" : ".\(symbol)"
            let install = """
            // Package.swift
            .package(url: "https://github.com/Desert-Ant-Labs/desert-ant-core", from: "\(sdkVer)")
            // Target dependency:
            .product(name: "LLM", package: "desert-ant-core")
            """
            let code: String
            if entry.isDiffusion {
                let d = diffusion ?? LLMDiffusionOptions.default
                code = """
                import LLM

                let llm = try await LLM.load(\(modelRef))
                let session = try llm.makeSession()
                let diff = LLMDiffusionOptions(
                    canvasLength: \(d.canvasLength),
                    maxDenoisingSteps: \(d.maxDenoisingSteps),
                    entropyBound: \(String(format: "%.2f", d.entropyBound))
                )
                let options = LLMOptions(maxTokens: 2048, diffusion: diff)

                let result = try session.generate(
                    messages: [\(swiftMessagesArray(systemPrompt: systemPrompt, userPrompt: safePrompt))],
                    options: options,
                    onDiffusionStep: { event in
                        print("step \\(event.step)/\\(event.maxSteps) locked=\\(event.committedTokens.count) H=\\(event.meanEntropy)")
                        return true
                    }
                )
                print(result.text)
                """
            } else {
                code = """
                import LLM

                let llm = try await LLM.load(\(modelRef))
                let session = try llm.makeSession()
                let options = LLMOptions(maxTokens: 2048, temperature: 0)

                _ = try session.generate(
                    messages: [\(swiftMessagesArray(systemPrompt: systemPrompt, userPrompt: safePrompt))],
                    options: options
                ) { piece in
                    print(piece, terminator: "")
                    return true
                }
                """
            }
            return GeneratedSDKSnippet(modelID: entry.id, language: language.rawValue, sdkVersion: sdkVer, install: install, code: code)

        case .python:
            let install = "pip install openai   # start local server: da serve \(serveTarget)"
            let sysLine = systemPrompt.map { "        {\"role\": \"system\", \"content\": \"\(escapeDoubleQuoted($0))\"},\n" } ?? ""
            let extra = entry.isDiffusion ? ",\n    extra_body={\"include_diffusion_steps\": True}" : ""
            let code = """
            from openai import OpenAI

            client = OpenAI(base_url="http://127.0.0.1:\(ServeConfig.defaultPort)/v1", api_key="local")
            resp = client.chat.completions.create(
                model="\(entry.id)",
                messages=[
            \(sysLine)        {"role": "user", "content": "\(safePrompt)"},
                ],
                stream=True\(extra)
            )
            for chunk in resp:
                delta = chunk.choices[0].delta.content
                if delta:
                    print(delta, end="", flush=True)
            """
            return GeneratedSDKSnippet(modelID: entry.id, language: language.rawValue, sdkVersion: sdkVer, install: install, code: code)

        case .js:
            let install = "npm i openai   # start local server: da serve \(serveTarget)"
            let sysLine = systemPrompt.map { "    { role: \"system\", content: \"\(escapeDoubleQuoted($0))\" },\n" } ?? ""
            let code = """
            import OpenAI from "openai";

            const client = new OpenAI({ baseURL: "http://127.0.0.1:\(ServeConfig.defaultPort)/v1", apiKey: "local" });
            const stream = await client.chat.completions.create({
              model: "\(entry.id)",
              messages: [
            \(sysLine)    { role: "user", content: "\(safePrompt)" },
              ],
              stream: true,
            });
            for await (const chunk of stream) {
              process.stdout.write(chunk.choices[0]?.delta?.content ?? "");
            }
            """
            return GeneratedSDKSnippet(modelID: entry.id, language: language.rawValue, sdkVersion: sdkVer, install: install, code: code)

        case .kotlin:
            let install = """
            // build.gradle.kts
            implementation(platform("ai.desertant:bom:\(sdkVer)"))
            implementation("ai.desertant:llm")
            """
            let code = """
            import ai.desertant.llm.LLM
            import ai.desertant.llm.LLMMessage

            val llm = LLM.load("\(entry.id)")
            val reply = llm.generate(listOf(LLMMessage.user("\(safePrompt)")))
            println(reply.text)
            """
            return GeneratedSDKSnippet(modelID: entry.id, language: language.rawValue, sdkVersion: sdkVer, install: install, code: code)

        case .curl:
            let install = "# Start local server: da serve \(serveTarget)"
            let diffField = entry.isDiffusion ? ",\n    \"include_diffusion_steps\": true" : ""
            let code = """
            curl http://127.0.0.1:\(ServeConfig.defaultPort)/v1/chat/completions \\
              -H "Content-Type: application/json" \\
              -d '{
                "model": "\(entry.id)",
                "stream": true,
                "messages": [{"role": "user", "content": "\(safePrompt)"}]\(diffField)
              }'
            """
            return GeneratedSDKSnippet(modelID: entry.id, language: language.rawValue, sdkVersion: sdkVer, install: install, code: code)
        }
    }

    static func generateForSpecialist(
        meta: Model,
        language: CodeLanguage = .swift
    ) throws -> GeneratedSDKSnippet {
        let sdkVer = Manifest.shared.sdkVersion
        if language == .swift || language == .kotlin || language == .js {
            let target: SDKQuickstart.PlatformSDK = language == .swift ? .swift : (language == .kotlin ? .kotlin : .js)
            if let q = SDKQuickstart.snippet(forSpecialist: meta, sdk: target) {
                return GeneratedSDKSnippet(modelID: meta.id, language: language.rawValue, sdkVersion: sdkVer, install: q.install, code: q.code)
            }
            let available = SDKQuickstart.availableSDKs(forSpecialist: meta).map(\.rawValue)
            let hint = available.isEmpty ? "Use --lang python or --lang curl with `\(Invocation.name) serve`." : "Available SDKs: \(available.joined(separator: ", "))."
            throw RunError("\(meta.name) does not have a \(language.displayName) SDK yet. \(hint)")
        }
        let sampleArg = Runners.runner(for: meta.id)?.inputKind == .text
            ? #"{"text": "Call Anna on 06-12345678."}"#
            : #"{"path": "/path/to/input"}"#
        if language == .python {
            let code = """
            import requests

            resp = requests.post(
                "http://127.0.0.1:\(ServeConfig.defaultPort)/v1/specialists/\(meta.id)",
                json=\(sampleArg)
            )
            print(resp.json())
            """
            return GeneratedSDKSnippet(modelID: meta.id, language: language.rawValue, sdkVersion: sdkVer, install: "# Start local server: \(Invocation.name) serve", code: code)
        }
        let code = """
        curl -X POST http://127.0.0.1:\(ServeConfig.defaultPort)/v1/specialists/\(meta.id) \\
          -H "Content-Type: application/json" \\
          -d '\(sampleArg)'
        """
        return GeneratedSDKSnippet(modelID: meta.id, language: language.rawValue, sdkVersion: sdkVer, install: "# Start local server: \(Invocation.name) serve", code: code)
    }

    private static func swiftMessagesArray(systemPrompt: String?, userPrompt: String) -> String {
        if let sys = systemPrompt, !sys.isEmpty {
            return ".system(\"\(escapeDoubleQuoted(sys))\"), .user(\"\(userPrompt)\")"
        }
        return ".user(\"\(userPrompt)\")"
    }

    private static func escapeDoubleQuoted(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }
}

struct CodeCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "code",
        abstract: "Print copy-pasteable SDK code for any language model or specialist model."
    )

    @Argument(help: "Model id or alias (for example diffusion-gemma, qwen4, voz, redact).")
    var model: String?

    @Option(name: [.short, .long], help: "Target language: swift (default), kotlin, js (or ts), python, or curl.")
    var lang: CodeLanguage = .swift

    @Option(name: .long, help: "Edition of a language model: silver (default) or standard.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Print code for the standard Desert Ant edition instead of Desert Ant Silver.")
    var standard = false

    @Flag(name: .long, help: "Copy the generated snippet to the clipboard.")
    var copy = false

    @OptionGroup var global: GlobalOptions

    func run() throws {
        let out = Output(options: global)
        let p = out.palette

        var query = model
        if query == nil {
            if TerminalPrompt.isInteractive && !out.isJSON {
                let picked = ModelPicker.pickLLM(title: "Choose a model for SDK code", palette: p)
                try TerminalPrompt.throwIfInterrupted()
                guard let picked else { return }
                query = picked.id
            } else {
                throw RunError("Specify a model id (for example: `\(Invocation.name) code diffusion-gemma` or `\(Invocation.name) code redact --lang js`).")
            }
        }

        let snippet: GeneratedSDKSnippet
        if let entry = LLMCatalog.resolve(query!) {
            let suffixEdition = LLMCatalog.parseModelSpec(query!).edition
            let chosen = edition ?? (standard ? .standard : nil) ?? suffixEdition ?? entry.defaultEdition
            snippet = SDKCodeGenerator.generateForLLM(entry: entry, edition: chosen.edition, language: lang)
        } else if let specialist = Manifest.shared.model(query!.lowercased()) {
            snippet = try SDKCodeGenerator.generateForSpecialist(meta: specialist, language: lang)
        } else {
            let suggestions = LLMCatalog.suggestMatches(for: query!).map(\.id)
            let hint = suggestions.isEmpty ? "" : " Did you mean: \(suggestions.joined(separator: ", "))?"
            throw RunError("No model named \(query!).\(hint)")
        }

        let copied = copy ? LLMBenchShare.copyToClipboard(snippet.install + "\n\n" + snippet.code) : false

        if out.isJSON {
            out.emit(snippet)
            return
        }

        Brand.header(out)
        out.line("\(p.model(snippet.modelID))  \(p.dim(lang.displayName))  \(p.faint("SDK \(snippet.sdkVersion)"))")
        out.line(p.rule(min(max(60, Terminal.columns - 4), 84)))
        out.line()
        for line in snippet.install.split(separator: "\n", omittingEmptySubsequences: false) {
            out.line("  \(p.dim(String(line)))")
        }
        out.line()
        for line in snippet.code.split(separator: "\n", omittingEmptySubsequences: false) {
            out.line("  \(String(line))")
        }
        out.line()
        if copy {
            if copied {
                out.line("  \(p.ok("✓")) \(p.dim("Copied snippet to clipboard."))")
            } else {
                out.warn("Could not copy snippet to the clipboard.")
            }
            out.line()
        }
    }
}
