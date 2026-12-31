import Foundation

/// Runs the tool calls a terminal turn makes. Both `da run` and `da chat` send every call
/// through `execute`, which asks `ToolPermissions` first whenever `action(for:)` says the call
/// reaches the network or changes a file. A new tool that does either declares its action
/// here, and the approval prompt, the session grants, and the refusal with no terminal apply
/// to it with no further work.
struct ToolExecutor {
    let specialists: Bool
    let compactSpecialists: Bool
    let mode: HarnessMode
    let workspace: WorkspaceScope?
    let web: Bool
    let permissions: ToolPermissions
    let editHistory: WorkspaceEditHistory?
    let lockStore: WorkspaceLockStore?
    let artifactStore: ContextArtifactStore?
    let workboard: WorkspaceWorkboardStore?
    let scratchpad: ScratchpadStore?
    let allowedAttachmentPaths: Set<String>
    let commandTimeoutSeconds: Int
    let userText: String?

    init(
        specialists: Bool,
        compactSpecialists: Bool = true,
        mode: HarnessMode = .ask,
        workspace: WorkspaceScope?,
        web: Bool,
        permissions: ToolPermissions,
        editHistory: WorkspaceEditHistory? = nil,
        lockStore: WorkspaceLockStore? = nil,
        artifactStore: ContextArtifactStore? = nil,
        workboard: WorkspaceWorkboardStore? = nil,
        scratchpad: ScratchpadStore? = nil,
        allowedAttachmentPaths: Set<String> = [],
        commandTimeoutSeconds: Int = WorkspaceRunner.defaultTimeoutSeconds,
        userText: String? = nil
    ) {
        self.specialists = specialists
        self.compactSpecialists = compactSpecialists
        self.mode = mode
        self.workspace = workspace
        self.web = web
        self.permissions = permissions
        self.editHistory = editHistory
        self.lockStore = lockStore
        self.artifactStore = artifactStore
        self.workboard = workboard
        self.scratchpad = scratchpad
        self.allowedAttachmentPaths = allowedAttachmentPaths
        self.commandTimeoutSeconds = max(1, min(WorkspaceRunner.maxTimeoutSeconds, commandTimeoutSeconds))
        self.userText = userText
    }

    var isEmpty: Bool { !specialists && workspace == nil && !web && scratchpad == nil }

    /// The tools offered to the model, in the order it sees them.
    /// Uses progressive disclosure (`run_specialist`) by default so small local models see ~7 tools
    /// instead of 26, while keeping direct `desertant_<id>` names accepted in `allowedToolNames()`.
    func definitions(useHarness: Bool = HarnessEngine.isHarnessEnabled) -> [ServeToolDefinition] {
        let full = allDefinitions()
        return useHarness ? HarnessEngine.shortenedTools(full) : full
    }

    private func allDefinitions() -> [ServeToolDefinition] {
        var defs: [ServeToolDefinition] = []
        if let workspace {
            let wsDefs = WorkspaceScope.toolDefinitions(for: workspace)
            if mode == .plan {
                defs += wsDefs.filter { !WorkspaceScope.isMutatingWorkspaceTool($0.name) }
            } else {
                defs += wsDefs
                if workspace.writable {
                    defs.append(WorkspaceRunner.definition(for: workspace, defaultTimeoutSeconds: commandTimeoutSeconds))
                }
            }
        }
        if web {
            defs.append(WebSearchTool.definition())
            defs.append(WebFetchTool.definition())
        }
        if specialists {
            if compactSpecialists {
                let modalities = SpecialistDispatcher.detectModalities(workspace: workspace, userText: userText)
                if !modalities.isEmpty {
                    defs += SpecialistDispatcher.typedDefinitions(for: modalities)
                }
                defs.append(SpecialistDispatcher.definition())
            } else {
                defs += SpecialistToolRegistry.definitions()
            }
        }
        if let artifactStore, !artifactStore.list().isEmpty {
            defs.append(ContextArtifactStore.definition())
        }
        if workboard != nil {
            defs.append(WorkspaceWorkboardStore.definition())
        }
        if scratchpad != nil {
            defs.append(ScratchpadStore.toolDefinition())
        }
        return defs
    }

    /// Names the parser accepts. Specialists also answer to `run_specialist`, `desertant_<id>`, and bare ids.
    func allowedToolNames() -> Set<String> {
        var names = Set(allDefinitions().map(\.name))
        if let workspace, workspace.writable, mode != .plan {
            names.insert(AntCanvasBridge.renderReportToolName)
            names.insert(DocumentWorkspaceBridge.editToolName)
        }
        if artifactStore != nil {
            names.insert(ContextArtifactStore.toolName)
        }
        if workboard != nil {
            names.insert(WorkspaceWorkboardStore.toolName)
        }
        if scratchpad != nil {
            names.insert(ScratchpadStore.toolName)
        }
        if specialists {
            names.insert(SpecialistDispatcher.toolName)
            names.formUnion(SpecialistDispatcher.typedToolNames)
            for id in Runners.all.keys {
                names.insert(SpecialistToolRegistry.toolName(for: id))
                names.insert(id)
            }
        }
        return names
    }

    /// What a call would do that needs a yes, or nil when it only reads.
    /// Throws when the call can never run, such as a URL on the local network or an invalid edit.
    func action(for call: ParsedToolCall) throws -> ToolAction? {
        if WorkspaceScope.isMutatingWorkspaceTool(call.name) {
            guard let workspace else { return nil }
            return try workspace.planMutation(for: call, locks: lockStore)?.action
        }
        switch call.name {
        case WebSearchTool.name:
            return try WebSearchTool.action(for: call)
        case WebFetchTool.name:
            return try WebFetchTool.action(for: call)
        case WorkspaceGit.toolName:
            guard let workspace else { return nil }
            return try WorkspaceGit.approvalAction(for: call, in: workspace)
        case WorkspaceRunner.toolName:
            guard let workspace else { return nil }
            return try WorkspaceRunner.plan(call: call, in: workspace, defaultTimeoutSeconds: commandTimeoutSeconds).action
        default:
            let targetCall: ParsedToolCall
            if call.name == SpecialistDispatcher.toolName,
               case .call(let unwrapped) = SpecialistDispatcher.unwrap(call) {
                targetCall = unwrapped
            } else if let typed = SpecialistDispatcher.unwrapTyped(call),
                      case .call(let unwrapped) = typed {
                targetCall = unwrapped
            } else {
                targetCall = call
            }
            if let rawOut = HarnessMode.specialistWritePath(in: targetCall.arguments) {
                let location = workspace.map { " in \($0.displayName)" } ?? ""
                return ToolAction(
                    kind: .write,
                    tool: targetCall.name,
                    summary: "Write specialist output to \(rawOut)\(location)",
                    scope: rawOut,
                    forcePrompt: true,
                    warningLines: ["Specialist tool requested writing output file '\(rawOut)'."]
                )
            }
            return nil
        }
    }

    /// Runs one call. `willRun` and `didRun` bracket the work itself, after any approval
    /// question, so a spinner never draws over the prompt.
    func execute(
        _ call: ParsedToolCall,
        maxReadBytes: Int? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false },
        willRun: () -> Void = {},
        didRun: () -> Void = {}
    ) async -> ToolExecutionResult {
        // Rename arguments first, so the plan, lock, and approval checks all see the real path.
        let call = call.withStandardPathArgument()

        // Fail-closed Plan mode enforcement runs first so even if a model attempts a muted tool
        // during Plan mode, it gets a clear explanation to finish planning first.
        if mode == .plan, let blocked = HarnessMode.blockedReasonInPlanMode(for: call) {
            return refusal(call, blocked, summary: "paused in Plan mode", declined: true)
        }

        guard allowedToolNames().contains(call.name) else {
            let offered = definitions().map(\.name).joined(separator: ", ")
            let hint = offered.isEmpty ? "" : " Available tools: \(offered)."
            return refusal(call, "Unknown tool '\(call.name)'.\(hint)")
        }

        // Plan mutating workspace calls once so validation happens before prompting,
        // the exact diff is previewed, locks are checked, and TOCTOU pre-image bytes are verified before writing.
        var plannedMutation: WorkspaceScope.PlannedMutation?
        var plannedCommand: WorkspaceRunner.PlannedCommand?
        var unwrappedSpecialist: ParsedToolCall?
        let activeLocks = lockStore ?? workspace.map { WorkspaceLockStore(storageDirectory: $0.stateDirectory) }
        if call.name == SpecialistDispatcher.toolName {
            switch SpecialistDispatcher.unwrap(call) {
            case .call(let unwrapped):
                unwrappedSpecialist = unwrapped
            case .failure(let errorResult):
                return errorResult
            }
        } else if let typedResult = SpecialistDispatcher.unwrapTyped(call) {
            switch typedResult {
            case .call(let unwrapped):
                unwrappedSpecialist = unwrapped
            case .failure(let errorResult):
                return errorResult
            }
        }
        do {
            let pendingAction: ToolAction?
            if let workspace, WorkspaceScope.isMutatingWorkspaceTool(call.name) {
                do {
                    let mutation = try workspace.planMutation(for: call, locks: activeLocks)
                    plannedMutation = mutation
                    pendingAction = mutation?.action
                } catch let originalError {
                    if call.name == "workspace_edit_file",
                       workspace.writable,
                       LocalHelperClient.isApplyEnabled,
                       !isCancelled(),
                       LocalHelperClient.isEditMatchError("\(originalError)"),
                       let recoveredCall = await LocalHelperClient.recoverFailedEditCall(
                           call: call,
                           in: workspace,
                           errorMessage: "\(originalError)",
                           isCancelled: isCancelled
                       ),
                       let recoveredMutation = try? workspace.planMutation(for: recoveredCall, locks: activeLocks) {
                        plannedMutation = recoveredMutation
                        pendingAction = recoveredMutation.action
                    } else {
                        throw originalError
                    }
                }
            } else if let workspace, call.name == WorkspaceRunner.toolName {
                let cmdPlan = try WorkspaceRunner.plan(call: call, in: workspace, defaultTimeoutSeconds: commandTimeoutSeconds)
                plannedCommand = cmdPlan
                pendingAction = cmdPlan.action
            } else {
                // Validate workspace scoping on specialist writes before prompting the user.
                if SpecialistDispatcher.isCompoundTool(call.name) {
                    pendingAction = try SpecialistDispatcher.compoundApprovalAction(for: call, workspace: workspace)
                } else {
                    if let workspace, let spec = unwrappedSpecialist ?? (WorkspaceScope.isWorkspaceTool(call.name) ? nil : call),
                       HarnessMode.specialistWritePath(in: spec.arguments) != nil {
                        _ = try SpecialistToolRegistry.scoped(
                            call: spec,
                            workspace: workspace,
                            uploadsDir: ServeUI.uploadsDirectory(),
                            allowedFiles: allowedAttachmentPaths
                        )
                    }
                    pendingAction = try action(for: call)
                }
            }
            if let pendingAction {
                let decision = permissions.authorize(pendingAction, callId: call.id)
                if let message = decision.modelMessage {
                    return refusal(
                        call,
                        message,
                        summary: decision.summary ?? message,
                        declined: decision.isDeclined
                    )
                }
            }
        } catch let error as WebSearchTool.SearchError {
            return refusal(call, error.message)
        } catch let error as WebFetchTool.FetchError {
            return refusal(call, error.message)
        } catch {
            return refusal(call, "\(error)")
        }

        willRun()
        defer { didRun() }
        if call.name == ContextArtifactStore.toolName, let artifactStore {
            return artifactStore.execute(call)
        }
        if call.name == WorkspaceWorkboardStore.toolName, let workboard {
            return workboard.execute(call: call)
        }
        if call.name == ScratchpadStore.toolName, let scratchpad {
            return scratchpad.execute(call: call)
        }
        if call.name == WebSearchTool.name {
            return await WebSearchTool.execute(call: call)
        }
        if call.name == WebFetchTool.name {
            return await WebFetchTool.execute(
                call: call,
                permissions: permissions,
                beforePrompt: didRun,
                afterPrompt: willRun
            )
        }
        if let workspace, let plannedMutation {
            let res = workspace.executePlannedMutation(plannedMutation, toolName: call.name, locks: activeLocks)
            if !res.isError {
                let snap = editHistory?.record(mutation: plannedMutation, toolName: call.name, summary: res.summary)
                let meta = ChatTranscript.editMetadata(for: plannedMutation, snapshotId: snap?.id)
                return ToolExecutionResult(
                    toolName: res.toolName,
                    specialistID: res.specialistID,
                    summary: res.summary,
                    jsonPayload: res.jsonPayload,
                    elapsedMs: res.elapsedMs,
                    isError: res.isError,
                    declined: false,
                    editMetadata: meta
                )
            }
            return res
        }
        if let workspace, let plannedCommand {
            return WorkspaceRunner.execute(
                plan: plannedCommand,
                in: workspace,
                callName: call.name,
                maxOutputBytes: HarnessEngine.isHarnessEnabled ? maxReadBytes : nil,
                isCancelled: isCancelled
            )
        }
        if let workspace, WorkspaceScope.isWorkspaceTool(call.name) {
            return workspace.execute(call: call, locks: activeLocks, maxReadBytes: maxReadBytes)
        }
        if SpecialistDispatcher.isCompoundTool(call.name) {
            return await SpecialistDispatcher.executeCompound(call, workspace: workspace)
        }
        let specialistCall = unwrappedSpecialist ?? call
        if let workspace {
            return await SpecialistToolRegistry.executeScoped(
                call: specialistCall,
                workspace: workspace,
                uploadsDir: ServeUI.uploadsDirectory(),
                allowedFiles: allowedAttachmentPaths
            )
        }
        return await SpecialistToolRegistry.execute(call: specialistCall, quiet: true)
    }

    private func refusal(
        _ call: ParsedToolCall,
        _ message: String,
        summary: String? = nil,
        declined: Bool = false
    ) -> ToolExecutionResult {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = (try? encoder.encode(["error": message])) ?? Data("{}".utf8)
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: call.name,
            summary: summary ?? message,
            jsonPayload: String(decoding: data, as: UTF8.self),
            elapsedMs: 0,
            isError: true,
            declined: declined
        )
    }
}
