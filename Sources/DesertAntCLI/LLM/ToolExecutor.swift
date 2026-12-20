import Foundation

/// Runs the tool calls a terminal turn makes. Both `da run` and `da chat` send every call
/// through `execute`, which asks `ToolPermissions` first whenever `action(for:)` says the call
/// reaches the network or changes a file. A new tool that does either declares its action
/// here, and the approval prompt, the session grants, and the refusal with no terminal apply
/// to it with no further work.
struct ToolExecutor {
    let specialists: Bool
    let workspace: WorkspaceScope?
    let web: Bool
    let permissions: ToolPermissions

    var isEmpty: Bool { !specialists && workspace == nil && !web }

    /// The tools offered to the model, in the order it sees them.
    func definitions() -> [ServeToolDefinition] {
        var defs: [ServeToolDefinition] = []
        if let workspace { defs += WorkspaceScope.toolDefinitions(for: workspace) }
        if web { defs.append(WebFetchTool.definition()) }
        if specialists { defs += SpecialistToolRegistry.definitions() }
        return defs
    }

    /// Names the parser accepts. Specialists also answer to their bare model id.
    func allowedToolNames() -> Set<String> {
        Set(definitions().map(\.name) + (specialists ? Array(Runners.all.keys) : []))
    }

    /// What a call would do that needs a yes, or nil when it only reads.
    /// Throws when the call can never run, such as a URL on the local network.
    func action(for call: ParsedToolCall) throws -> ToolAction? {
        switch call.name {
        case WebFetchTool.name:
            return try WebFetchTool.action(for: call)
        default:
            return nil
        }
    }

    /// Runs one call. `willRun` and `didRun` bracket the work itself, after any approval
    /// question, so a spinner never draws over the prompt.
    func execute(
        _ call: ParsedToolCall,
        willRun: () -> Void = {},
        didRun: () -> Void = {}
    ) async -> ToolExecutionResult {
        guard allowedToolNames().contains(call.name) else {
            return refusal(call, "The tool \(call.name) is not available in this session.")
        }
        do {
            if let action = try action(for: call) {
                let decision = permissions.authorize(action)
                if let message = decision.modelMessage {
                    return refusal(call, message, summary: decision.summary ?? message)
                }
            }
        } catch let error as WebFetchTool.FetchError {
            return refusal(call, error.message)
        } catch {
            return refusal(call, "\(error)")
        }

        willRun()
        defer { didRun() }
        if call.name == WebFetchTool.name {
            return await WebFetchTool.execute(
                call: call,
                permissions: permissions,
                beforePrompt: didRun,
                afterPrompt: willRun
            )
        }
        if let workspace, WorkspaceScope.isWorkspaceTool(call.name) {
            return workspace.execute(call: call)
        }
        if let workspace {
            return await SpecialistToolRegistry.executeScoped(
                call: call, workspace: workspace, uploadsDir: ServeUI.uploadsDirectory()
            )
        }
        return await SpecialistToolRegistry.execute(call: call, quiet: true)
    }

    private func refusal(_ call: ParsedToolCall, _ message: String, summary: String? = nil) -> ToolExecutionResult {
        let data = (try? JSONEncoder().encode(["error": message])) ?? Data("{}".utf8)
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: call.name,
            summary: summary ?? message,
            jsonPayload: String(decoding: data, as: UTF8.self),
            elapsedMs: 0,
            isError: true
        )
    }
}
