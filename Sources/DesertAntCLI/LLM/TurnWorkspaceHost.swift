import Foundation
import LLM

extension HarnessEngine.WorkspaceCheckState {
    static func capture(
        from snapshot: WorkspaceSnapshot,
        request: String,
        capturePassing: Bool,
        trackedPassing: Set<String>
    ) -> HarnessEngine.WorkspaceCheckState {
        let now = snapshot.currentFiles()
        let changed = Set(now.filter(snapshot.hasChanged))

        var passingEntries: [String: HarnessEngine.PassingEntry] = [:]
        if capturePassing {
            for file in now where snapshot[file] != nil || snapshot.hasChanged(file) {
                if let current = snapshot.current(file) {
                    passingEntries[file] = HarnessEngine.PassingEntry(
                        bytes: current,
                        existedInitially: snapshot[file] != nil
                    )
                }
            }
        }

        var passingCurrentBytes: [String: Data] = [:]
        for file in trackedPassing {
            if let current = snapshot.current(file) {
                passingCurrentBytes[file] = current
            }
        }

        var fileProblems: [String: [String]] = [:]
        for file in changed {
            if FileKind.isWorkbook(file), let url = snapshot.root?.appendingPathComponent(file) {
                let wbProblems = WorkspaceFileValidators.workbookProblems(at: url, beforeBytes: snapshot[file])
                if !wbProblems.isEmpty {
                    fileProblems[file] = wbProblems
                }
                continue
            }
            if let url = snapshot.root?.appendingPathComponent(file),
               DocumentWorkspaceBridge.isRichDocument(url: url, workspaceRoot: snapshot.root) {
                let docProblems = WorkspaceFileValidators.documentProblems(at: url, workspaceRoot: snapshot.root)
                if !docProblems.isEmpty {
                    fileProblems[file] = docProblems
                }
                continue
            }
            guard let after = snapshot.current(file) else { continue }
            let before = snapshot[file].map { String(decoding: $0, as: UTF8.self) } ?? ""
            let problems = WorkspaceFileValidators.newProblems(
                before: before,
                after: String(decoding: after, as: UTF8.self),
                path: file,
                workspaceRoot: snapshot.root
            )
            if !problems.isEmpty {
                fileProblems[file] = problems
            }
        }

        var referencedRuleTexts: [String: String] = [:]
        var docChars = 0
        let docCap = 44_000
        let sortedFiles = snapshot.files.sorted()
        // 1. Unchanged text files explicitly named in the request (used by cleanSpecPrompt & LastCheckAudit).
        for file in sortedFiles where !changed.contains(file) && FileKind.isText(file) && request.contains((file as NSString).lastPathComponent) {
            if let text = snapshot.text(of: file) {
                referencedRuleTexts[file] = text
                docChars += text.count
            }
        }
        // 2. Project convention & documentation files (root or docs/ .md/.txt/.rst), prioritized so
        // conventions/rules/style/guides ALWAYS load before area/reference docs.
        func docPriority(_ path: String) -> Int {
            let lower = path.lowercased()
            if lower.contains("convention") || lower.contains("rule") || lower.contains("contributing")
                || lower.contains("style") || lower.contains("guide") || lower.contains("checklist")
                || lower.contains("agents") || lower.contains("spec") || lower.contains("handbook") {
                return 0
            }
            if lower.contains("changelog") || lower.contains("readme") || lower.contains("release") {
                return 1
            }
            return 2
        }
        let docCandidates = sortedFiles.filter { file in
            guard referencedRuleTexts[file] == nil else { return false }
            let lower = file.lowercased()
            let isDocExt = lower.hasSuffix(".md") || lower.hasSuffix(".txt") || lower.hasSuffix(".rst")
            guard isDocExt else { return false }
            let depth = file.filter { $0 == "/" }.count
            guard depth == 0 || lower.hasPrefix("docs/") || lower.hasPrefix("doc/") || lower.hasPrefix("notes/") || lower.hasPrefix("rules/") || lower.hasPrefix("specs/") else { return false }
            if lower.contains(".env") || lower.contains("secret") || lower.contains("credential") || lower.contains("token") {
                return false
            }
            return true
        }.sorted { a, b in
            let pa = docPriority(a), pb = docPriority(b)
            if pa != pb { return pa < pb }
            return a < b
        }
        for file in docCandidates where docChars < docCap {
            if changed.contains(file) {
                // For modified docs (e.g. CHANGELOG.md, README.md), include top 60 lines from original
                // snapshot so header/formatting/ordering conventions remain visible.
                if let before = snapshot[file].map({ String(decoding: $0, as: UTF8.self) }) {
                    let header = before.components(separatedBy: "\n").prefix(60).joined(separator: "\n")
                    let trimmed = String(header.prefix(min(4_000, docCap - docChars)))
                    if !trimmed.isEmpty {
                        referencedRuleTexts["\(file) (header before edits)"] = trimmed
                        docChars += trimmed.count
                    }
                }
            } else if let text = snapshot.text(of: file), text.count <= 16_000 {
                let kept = String(text.prefix(min(10_000, docCap - docChars)))
                if !kept.isEmpty {
                    referencedRuleTexts[file] = kept
                    docChars += kept.count
                }
            }
        }

        return HarnessEngine.WorkspaceCheckState(
            currentFiles: now,
            changedFiles: changed,
            passingEntries: passingEntries,
            passingCurrentBytes: passingCurrentBytes,
            fileProblems: fileProblems,
            referencedRuleTexts: referencedRuleTexts
        )
    }

    static func currentBytes(for files: Set<String>, in snapshot: WorkspaceSnapshot) -> [String: Data] {
        var out: [String: Data] = [:]
        for file in files {
            if let current = snapshot.current(file) {
                out[file] = current
            }
        }
        return out
    }
}

/// Host-side workspace controller that fulfills `HarnessEngine.HostQuery` requests from
/// the compiled harness session using the CLI's `PrivateCopy`, `WorkspaceSnapshot`,
/// `WorkspaceScope`, `WorkspaceLockStore`, `WorkspaceEditHistory`, and `WorkspaceTempStaging`
/// without altering the order of any disk operations.
final class TurnWorkspaceHost: @unchecked Sendable {
    let workspace: WorkspaceScope?
    let locks: WorkspaceLockStore
    let editHistory: WorkspaceEditHistory
    let currentTurnId: String?
    let preTurnConvo: [LLMMessage]
    let preTurnStartIndex: Int

    var privateCopy: PrivateCopy
    var workspaceSnapshot: WorkspaceSnapshot
    var checkFolder: URL? = nil
    var transferredToBackground = false
    var pendingBgLaunch: (privateCopy: PrivateCopy, plan: PrivateCopy.BackgroundCheckPlan)? = nil
    var pendingCheckSkip: (files: [String], reason: PrivateCopy.CheckReason)? = nil
    var syncCheckEnd: HarnessEngine.SyncCheckEndRecord? = nil
    /// Asks before a check that runs inside the turn replaces files. Nil when nobody can answer.
    var approveCorrection: ((ToolAction) -> Bool)? = nil
    private(set) var correctionDeclined = false

    init(
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore,
        editHistory: WorkspaceEditHistory,
        currentTurnId: String?,
        request: String,
        checkEnabled: Bool,
        turnMode: HarnessMode,
        activeTier: BasicToolLoopGuard.ModelTier,
        preTurnConvo: [LLMMessage],
        preTurnStartIndex: Int
    ) {
        self.workspace = workspace
        self.locks = locks
        self.editHistory = editHistory
        self.currentTurnId = currentTurnId
        self.preTurnConvo = preTurnConvo
        self.preTurnStartIndex = preTurnStartIndex
        self.privateCopy = PrivateCopy(
            root: workspace?.rootURL,
            request: request,
            enabled: checkEnabled && turnMode != .plan && activeTier != .small && workspace?.writable == true
        )
        let snap = WorkspaceSnapshot(root: workspace?.rootURL)
        self.workspaceSnapshot = snap
        self.privateCopy.setPreTurnSnapshot(snap)
    }

    var initialSnapshotMetadata: HarnessEngine.SnapshotMetadata {
        HarnessEngine.SnapshotMetadata(
            initialFiles: workspaceSnapshot.files,
            truncated: workspaceSnapshot.truncated,
            initialSizes: workspaceSnapshot.initialSizes()
        )
    }

    var initialVerifiedEditedPaths: [String] {
        editHistory.changedPaths(forTurnId: currentTurnId)
    }

    func cleanupOnExit() {
        WorkspaceTempStaging.removeTempFolder(checkFolder)
        checkFolder = nil
        if !transferredToBackground {
            privateCopy.markFinished()
            privateCopy.cleanup()
        }
    }

    func handleQuery(_ query: HarnessEngine.HostQuery) -> HarnessEngine.HostQueryResult {
        switch query {
        case .checkToolSandbox(let call):
            return .toolSandboxRefusal(privateCopy.refusal(for: call.parsed()))

        case .willRunTool(let call):
            let parsed = call.parsed()
            privateCopy.willRun(name: parsed.name, arguments: parsed.arguments)
            return .ack

        case .recordTool(let call, let failed, let declined):
            let parsed = call.parsed()
            privateCopy.recordToolCall(
                name: parsed.name,
                arguments: parsed.arguments,
                failed: failed,
                declined: declined,
                snapshot: workspaceSnapshot
            )
            return .ack

        case .captureCheckState(let reqText, let capturePassing, let trackedPassing):
            let state = HarnessEngine.WorkspaceCheckState.capture(
                from: workspaceSnapshot,
                request: reqText,
                capturePassing: capturePassing,
                trackedPassing: Set(trackedPassing)
            )
            return .checkState(state)

        case .readPassingBytes(let files):
            return .fileBytes(HarnessEngine.WorkspaceCheckState.currentBytes(for: Set(files), in: workspaceSnapshot))

        case .stageScript(let filename, let content):
            if checkFolder == nil {
                checkFolder = WorkspaceTempStaging.createPrivateTempFolder(prefix: CLIHarnessFormatting.checkFolderPrefix)
            }
            guard let folder = checkFolder,
                  let file = WorkspaceTempStaging.writeTempFile(in: folder, name: filename, content: content) else {
                return .stagedScript(path: nil)
            }
            return .stagedScript(path: file.path)

        case .restoreFiles(let restorations):
            guard !restorations.isEmpty, let root = workspaceSnapshot.root else {
                return .restored(false)
            }
            let tuples = restorations.map { (relativePath: $0.relativePath, before: $0.before, current: $0.current) }
            let ok = WorkspaceTempStaging.restoreFiles(
                tuples,
                in: root,
                workspace: workspace,
                history: editHistory,
                toolName: "check",
                summary: "undo a check that broke the tests"
            )
            return .restored(ok)

        case .readCopyFiles(let explicitPaths):
            return .copyFiles(privateCopy.readCopyFiles(
                snapshot: workspaceSnapshot,
                explicitPaths: explicitPaths
            ))

        case .compareWorkbooks(let pairs):
            return .workbookDiffs(PrivateCopy.compareWorkbooks(pairs))

        case .makeCopy:
            let res = privateCopy.makeNextCopy(
                snapshot: workspaceSnapshot
            )
            return .copyMade(rootPath: res.rootPath, failureReason: res.failureReason)

        case .startCheck(let targets, let reply, let answerMessages):
            let preTurnOverrides = editHistory.preTurnBytesByPath(forTurnId: currentTurnId)
            return .checkStarted(privateCopy.startCheck(
                targets: targets,
                reply: reply,
                answerMessages: answerMessages.map(\.llmMessage),
                snapshot: workspaceSnapshot,
                workspace: workspace,
                locks: locks,
                preTurnOverrides: preTurnOverrides
            ))

        case .launchBackgroundCheck(let files, let copyRootPath, let nextConvo):
            let plan = PrivateCopy.BackgroundCheckPlan(
                files: files,
                copyRoot: URL(fileURLWithPath: copyRootPath),
                nextConvo: nextConvo.map(\.llmMessage)
            )
            pendingBgLaunch = (privateCopy: privateCopy, plan: plan)
            return .ack

        case .applyFiles(let files):
            let baseSnapshot = privateCopy.baseWorkspaceSnapshot ?? workspaceSnapshot
            if let approveCorrection {
                guard privateCopy.canApply(files, baseSnapshot: baseSnapshot, workspace: workspace, locks: locks) else {
                    return .filesApplied(false)
                }
                let changed = files.keys.filter { baseSnapshot.current($0) != files[$0] }
                if !changed.isEmpty, let action = privateCopy.approvalAction(files, changedFiles: changed, workspace: workspace),
                   !approveCorrection(action) {
                    correctionDeclined = true
                    return .filesApplied(false)
                }
            }
            let applied = privateCopy.apply(
                files,
                baseSnapshot: baseSnapshot,
                workspace: workspace,
                locks: locks,
                history: editHistory,
                turnId: currentTurnId
            )
            return .filesApplied(applied)

        case .recordCheckSummary(let syncEnd, let skipFiles, let skipReason, let endsCheck):
            if let syncEnd {
                syncCheckEnd = syncEnd
            }
            if let skipFiles, let skipReason, let reason = HarnessEngine.CheckReason(rawValue: skipReason) {
                pendingCheckSkip = (files: skipFiles, reason: reason)
            }
            if endsCheck {
                privateCopy.markFinished()
            }
            return .ack

        case .queryTempPaths:
            return .tempPaths(privateCopy.tempDirPaths())

        case .queryWorkspaceChanges(let paths, let limit):
            return .workspaceChanges(workspaceSnapshot.changes(in: paths, limit: limit))

        case .stepLimitChangedFiles:
            return .changedFiles(editHistory.changedPaths(forTurnId: currentTurnId))

        case .resetWorkspaceSnapshot(let rootPath):
            WorkspaceTempStaging.removeTempFolder(checkFolder)
            checkFolder = nil
            let nextRoot = rootPath.map { URL(fileURLWithPath: $0) } ?? workspace?.rootURL
            let nextSnap = WorkspaceSnapshot(root: nextRoot)
            workspaceSnapshot = nextSnap
            return .snapshotMetadata(HarnessEngine.SnapshotMetadata(
                initialFiles: nextSnap.files,
                truncated: nextSnap.truncated,
                initialSizes: nextSnap.initialSizes()
            ))

        case .cleanupCheckFolder:
            WorkspaceTempStaging.removeTempFolder(checkFolder)
            checkFolder = nil
            return .ack

        case .recordOutcome:
            return .ack
        }
    }
}
