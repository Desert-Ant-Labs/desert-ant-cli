import Foundation
import LLM

/// Does the check's work on files: it runs in a private copy of the folder, and only files that nobody touched
/// in the meantime get replaced, through the same scope, locks, approval, and undo as any other edit.
struct PrivateCopy: @unchecked Sendable {
    static let folderPrefix = "da-copy-"
    static let asideFolderPrefix = "da-aside-"
    static let asideManifestName = WorkspaceBatchApply.asideManifestName
    static let defaultMaxFileBytes = 4_000_000

    enum Stage: Equatable, Sendable { case answer, copy, finished }

    typealias ValueChange = HarnessEngine.ValueChange
    typealias UnsureItem = HarnessEngine.UnsureItem
    typealias MergeOutcome = HarnessEngine.MergeOutcome
    typealias CheckReason = HarnessEngine.CheckReason
    typealias BackgroundOutcome = HarnessEngine.BackgroundOutcome

    struct BackgroundCheckPlan: @unchecked Sendable {
        let files: [String]
        let copyRoot: URL
        let nextConvo: [LLMMessage]
    }

    let root: URL?
    let request: String
    let enabled: Bool
    let forceFallbackCopy: Bool
    private(set) var stage: Stage = .answer
    private(set) var hasOutsideEffects = false
    private(set) var didStartCheck = false
    private(set) var activeCopyRoot: URL? = nil
    private(set) var lastFiles: [String] = []
    private(set) var answerMessages: [LLMMessage] = []

    private var preTurnSnapshot: WorkspaceSnapshot?
    private var preTurnOverrides: [String: Data] = [:]
    private var answerTouchedPaths: Set<String> = []
    private(set) var skippedCopyPaths: Set<String> = []
    private(set) var lastCopyFailure: WorkspaceSnapshot.CopyFailure? = nil
    private var lastObservedDisk: [String: Data] = [:]
    private var touchedPaths: Set<String> = []
    private var deletedInCopy: Set<String> = []
    private var expectedDiskState: [String: Data] = [:]
    private var expectedAnswerDisk: [String: Data] = [:]
    private var tempWorkDirs: [URL] = []
    private var made: Set<String> = []
    private var targets: Set<String> = []
    private var aside: WorkspaceBatchApply.AsideBackup?
    private var checkedBeforeCurrentCall = false

    private static var temporaryFolders: [String] { WorkspaceBatchApply.temporaryFolders }

    private var answerFiles: [String: Data] = [:]
    private var answerReply = ""

    var activeRoot: URL? { activeCopyRoot ?? root }
    var isInCopy: Bool { stage == .copy }
    var trackedTempDirs: [URL] { tempWorkDirs }
    var baseWorkspaceSnapshot: WorkspaceSnapshot? { preTurnSnapshot }
    var capturedAnswerFiles: [String: Data] { answerFiles }
    var capturedAnswerReply: String { answerReply }
    var lastCopyFailureReason: CheckReason {
        (lastCopyFailure == .truncatedWorkspace || lastCopyFailure == .timedOut || lastCopyFailure == .diskFull) ? .tooBig : .failed
    }

    init(
        root: URL?,
        request: String,
        enabled: Bool,
        forceFallbackCopy: Bool = false
    ) {
        self.root = root
        self.request = request
        self.forceFallbackCopy = forceFallbackCopy
        self.enabled = enabled && root != nil
    }

    func refusal(for call: ParsedToolCall) -> String? {
        guard enabled, isInCopy else { return nil }
        switch call.name {
        case WorkspaceRunner.toolName:
            guard let folder = activeRoot,
                  case .object(let fields) = call.arguments,
                  case .string(let command)? = fields["command"] else {
                return "This command isn't possible during a verification attempt."
            }
            var effects = makeEffects(for: folder)
            if let reason = effects.reason(command) {
                return "This command isn't possible during a verification attempt: \(reason). Use the workspace tools or local Python with the standard library."
            }
            return nil
        case WorkspaceGit.toolName:
            if WorkspaceGit.isMutatingAction(in: call.arguments) {
                return "Mutating Git commands aren't possible during a verification attempt."
            }
            return nil
        case ContextArtifactStore.toolName, AntCanvasBridge.renderReportToolName:
            return nil
        case _ where SpecialistDispatcher.isTypedSpecialistTool(call.name):
            return nil
        case _ where call.name.hasPrefix("workspace_"):
            return nil
        default:
            return "The tool \(call.name) isn't possible during a verification attempt."
        }
    }

    mutating func setPreTurnSnapshot(_ snapshot: WorkspaceSnapshot) {
        if preTurnSnapshot == nil {
            preTurnSnapshot = snapshot
            resetTracking(from: snapshot)
        }
    }

    mutating func saveAnswerMessages(_ messages: [LLMMessage]) {
        if answerMessages.isEmpty {
            answerMessages = messages
        }
    }

    mutating func markFinished() {
        stage = .finished
    }

    func tempDirPaths() -> [String] {
        tempWorkDirs.flatMap { dir -> [String] in
            let p = dir.path
            let r = dir.resolvingSymlinksInPath().path
            return r == p ? [p] : [p, r]
        }
    }

    func readCopyFiles(
        snapshot: WorkspaceSnapshot,
        explicitPaths: [String]? = nil
    ) -> HarnessEngine.CopyFiles {
        let baseSnapshot = preTurnSnapshot ?? snapshot
        let currentRoot = activeCopyRoot ?? root
        let truncated = baseSnapshot.truncated || snapshot.truncated
        let copyTooBig = lastCopyFailure == .truncatedWorkspace || lastCopyFailure == .timedOut || lastCopyFailure == .diskFull

        if let explicitPaths {
            let filesByPath = currentRoot.flatMap { WorkspaceBatchApply.readFiles(explicitPaths, in: $0) } ?? [:]
            var counts: [String: Int] = [:]
            for (path, data) in filesByPath { counts[path] = data.count }
            return HarnessEngine.CopyFiles(
                hasOutsideEffects: hasOutsideEffects,
                truncated: truncated,
                changed: explicitPaths,
                touchedPaths: touchedPaths,
                baseFiles: baseSnapshot.files,
                fileByteCounts: counts,
                skippedPaths: skippedCopyPaths,
                filesByPath: filesByPath,
                copyTooBig: copyTooBig
            )
        }

        let changed: [String]
        var byteCounts: [String: Int] = [:]
        var filesByPath: [String: Data] = [:]
        if !truncated {
            let now = snapshot.currentFiles()
            changed = now.filter { snapshot.hasChanged($0) && (touchedPaths.isEmpty || touchedPaths.contains($0)) }.sorted()
            let maxBytes = Self.defaultMaxFileBytes
            var readable: [String] = []
            for file in changed {
                if let data = snapshot.current(file) {
                    byteCounts[file] = data.count
                    if data.count <= maxBytes && !skippedCopyPaths.contains(file) {
                        readable.append(file)
                    }
                }
            }
            if let currentRoot, !readable.isEmpty,
               let readMap = WorkspaceBatchApply.readFiles(readable, in: currentRoot) {
                filesByPath = readMap
            }
        } else {
            changed = []
        }

        return HarnessEngine.CopyFiles(
            hasOutsideEffects: hasOutsideEffects,
            truncated: truncated,
            changed: changed,
            touchedPaths: touchedPaths,
            baseFiles: baseSnapshot.files,
            fileByteCounts: byteCounts,
            skippedPaths: skippedCopyPaths,
            filesByPath: filesByPath,
            copyTooBig: copyTooBig
        )
    }

    mutating func startCheck(
        targets: [String],
        reply: String,
        answerMessages: [LLMMessage],
        snapshot: WorkspaceSnapshot,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?,
        preTurnOverrides: [String: Data]
    ) -> HarnessEngine.CheckStart {
        if !answerMessages.isEmpty {
            saveAnswerMessages(answerMessages)
        }
        guard enabled, let root, !targets.isEmpty else {
            return HarnessEngine.CheckStart(ok: false, copyRootPath: nil, answerFiles: [:], copyTooBig: false)
        }
        let baseSnapshot = preTurnSnapshot ?? snapshot
        preTurnSnapshot = baseSnapshot
        self.preTurnOverrides = preTurnOverrides
        self.answerTouchedPaths = Set(targets).union(touchedPaths)
        guard let captured = WorkspaceBatchApply.readFiles(targets, in: root),
              canCheck(targets, baseSnapshot: baseSnapshot, workspace: workspace, locks: locks),
              let copyRoot = makeCopy(from: baseSnapshot) else {
            let tooBig = lastCopyFailure == .truncatedWorkspace || lastCopyFailure == .timedOut || lastCopyFailure == .diskFull
            return HarnessEngine.CheckStart(ok: false, copyRootPath: nil, answerFiles: [:], copyTooBig: tooBig)
        }
        answerFiles = captured
        expectedAnswerDisk = captured
        answerReply = reply
        lastFiles = targets
        activeCopyRoot = copyRoot
        didStartCheck = true
        let copySnap = WorkspaceSnapshot(root: copyRoot)
        resetTracking(from: copySnap)
        stage = .copy
        return HarnessEngine.CheckStart(ok: true, copyRootPath: copyRoot.path, answerFiles: captured, copyTooBig: false)
    }

    mutating func makeNextCopy(
        snapshot: WorkspaceSnapshot
    ) -> (rootPath: String?, failureReason: String?) {
        let baseSnapshot = preTurnSnapshot ?? snapshot
        guard let copyRoot = makeCopy(from: baseSnapshot) else {
            stage = .finished
            return (nil, lastCopyFailureReason.rawValue)
        }
        activeCopyRoot = copyRoot
        let copySnap = WorkspaceSnapshot(root: copyRoot)
        resetTracking(from: copySnap)
        return (copyRoot.path, nil)
    }

    static func compareWorkbooks(_ pairs: [HarnessEngine.WorkbookPair]) -> [HarnessEngine.WorkbookDiffResult] {
        pairs.map { pair in
            HarnessEngine.WorkbookDiffResult(key: pair.key, cells: WorkspaceBatchApply.workbookCellDiff(pair.left, pair.right)?.map { row in
                HarnessEngine.WorkbookCell(cell: row.cell, left: row.left, right: row.right)
            })
        }
    }

    private mutating func resetTracking(from snapshot: WorkspaceSnapshot) {
        touchedPaths = []
        deletedInCopy = []
        expectedDiskState = [:]
        lastObservedDisk = [:]
        guard !snapshot.truncated, snapshot.files.count <= 400 else { return }
        for file in snapshot.currentFiles() {
            if let data = snapshot.current(file) {
                lastObservedDisk[file] = data
            }
        }
    }

    private func makeEffects(for folder: URL) -> OutsideEffects {
        var effects = OutsideEffects(root: folder, temporary: Self.temporaryFolders, made: made)
        effects.allowsTests = true
        return effects
    }

    mutating func willRun(name: String, arguments: ToolJSONValue) {
        guard enabled else { return }
        checkedBeforeCurrentCall = true
        targets = []
        switch name {
        case WorkspaceRunner.toolName:
            guard let folder = activeRoot,
                  case .object(let fields) = arguments,
                  case .string(let command)? = fields["command"] else {
                hasOutsideEffects = true
                return
            }
            var effects = makeEffects(for: folder)
            if effects.reason(command) != nil {
                hasOutsideEffects = true
            }
            targets = effects.targets
        case WorkspaceGit.toolName:
            if WorkspaceGit.isMutatingAction(in: arguments) {
                hasOutsideEffects = true
            }
        case ContextArtifactStore.toolName, AntCanvasBridge.renderReportToolName:
            break
        case _ where SpecialistDispatcher.isTypedSpecialistTool(name):
            break
        case _ where name.hasPrefix("workspace_"):
            break
        default:
            hasOutsideEffects = true
        }
    }

    mutating func recordToolCall(name: String, arguments: ToolJSONValue, failed: Bool, declined: Bool = false, snapshot: WorkspaceSnapshot) {
        guard enabled else { return }
        if !checkedBeforeCurrentCall {
            willRun(name: name, arguments: arguments)
        }
        checkedBeforeCurrentCall = false
        made.formUnion(targets.filter(OutsideEffects.exists))
        targets = []
        if declined {
            hasOutsideEffects = true
        }
        guard !failed else { return }

        if WorkspaceScope.isMutatingWorkspaceTool(name) {
            if case .object(let fields) = arguments, case .string(let rawPath)? = fields["path"], !rawPath.isEmpty {
                let norm = rawPath.hasPrefix("./") ? String(rawPath.dropFirst(2)) : rawPath
                if let data = snapshot.current(norm) {
                    touchedPaths.insert(norm)
                    expectedDiskState[norm] = data
                    lastObservedDisk[norm] = data
                }
            }
            return
        }

        guard name == WorkspaceRunner.toolName else {
            for file in snapshot.currentFiles() {
                if !touchedPaths.contains(file), let data = snapshot.current(file) {
                    lastObservedDisk[file] = data
                }
            }
            return
        }

        let base = preTurnSnapshot ?? snapshot
        guard !base.truncated else { return }
        let now = snapshot.currentFiles()
        for file in now {
            guard snapshot.hasChanged(file) || !base.files.contains(file) else { continue }
            guard let data = snapshot.current(file) else { continue }
            if lastObservedDisk[file] != data {
                touchedPaths.insert(file)
                expectedDiskState[file] = data
                lastObservedDisk[file] = data
            }
        }
        for file in base.files where !now.contains(file) {
            if lastObservedDisk[file] != nil {
                deletedInCopy.insert(file)
                expectedDiskState.removeValue(forKey: file)
                lastObservedDisk.removeValue(forKey: file)
            }
        }
        for file in touchedPaths where !now.contains(file) {
            expectedDiskState.removeValue(forKey: file)
            lastObservedDisk.removeValue(forKey: file)
        }
    }

    static func tempDirectory() -> URL {
        WorkspaceBatchApply.tempDirectory()
    }

    private mutating func putTemporaryFilesAside() throws {
        if aside == nil {
            let sorted = made.sorted()
            aside = try WorkspaceBatchApply.putAside(files: sorted, folderPrefix: Self.asideFolderPrefix)
            made = []
        }
        removeTemporaryFiles()
    }

    static func parsedPID(fromFolderName name: String) -> Int? {
        WorkspaceBatchApply.parsedPID(fromFolderName: name, prefixes: [folderPrefix, asideFolderPrefix])
    }

    static func isRunningDaProcess(_ pid: Int) -> Bool {
        WorkspaceBatchApply.isRunningDaProcess(pid)
    }

    static func cleanupStaleTempFolders(
        in tempDir: URL = PrivateCopy.tempDirectory(),
        minAgeSeconds: TimeInterval = 3_600,
        now: Date = Date(),
        isProcessAlive: (Int) -> Bool = PrivateCopy.isRunningDaProcess
    ) {
        WorkspaceBatchApply.cleanupStaleTempFolders(
            in: tempDir,
            prefixes: [folderPrefix, asideFolderPrefix],
            asidePrefix: asideFolderPrefix,
            minAgeSeconds: minAgeSeconds,
            now: now,
            isProcessAlive: isProcessAlive
        )
    }

    private mutating func removeTemporaryFiles() {
        WorkspaceBatchApply.removeFiles(Array(made))
        made = []
    }

    mutating func cleanup() {
        WorkspaceBatchApply.removeDirectories(tempWorkDirs)
        tempWorkDirs = []
        activeCopyRoot = nil
        guard let aside else { return }
        removeTemporaryFiles()
        WorkspaceBatchApply.restoreAside(aside)
        self.aside = nil
    }

    func canApply(
        _ winning: [String: Data],
        baseSnapshot: WorkspaceSnapshot,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?
    ) -> Bool {
        guard let root else { return false }
        return WorkspaceBatchApply.canApply(
            files: winning,
            in: root,
            baseSnapshot: baseSnapshot,
            expectedOnDisk: expectedAnswerDisk,
            skippedPaths: skippedCopyPaths,
            workspace: workspace,
            locks: locks
        )
    }

    func approvalAction(
        _ winning: [String: Data],
        changedFiles: [String],
        workspace: WorkspaceScope?
    ) -> ToolAction? {
        guard let root else { return nil }
        let filesToDiff = changedFiles.isEmpty ? winning.keys.sorted() : changedFiles.sorted()
        let label = HarnessEngine.formatFileSummary(filesToDiff)
        return WorkspaceBatchApply.previewAction(
            files: winning,
            changedFiles: changedFiles,
            in: root,
            workspace: workspace,
            toolName: "check",
            summaryPrefix: "Apply the check's correction to",
            scopePrefix: "check",
            filesLabel: label
        )
    }

    private mutating func makeCopy(
        from baseSnapshot: WorkspaceSnapshot,
        overlayFiles: [String: Data] = [:]
    ) -> URL? {
        lastCopyFailure = nil
        guard !baseSnapshot.truncated else {
            lastCopyFailure = .truncatedWorkspace
            return nil
        }
        do {
            try putTemporaryFilesAside()
        } catch {
            lastCopyFailure = .ioError(error.localizedDescription)
            return nil
        }
        switch WorkspaceBatchApply.makePrivateCopy(
            from: baseSnapshot,
            preTurnOverrides: preTurnOverrides,
            modifiedPaths: answerTouchedPaths,
            overlayFiles: overlayFiles,
            forceFallback: forceFallbackCopy,
            minFreeDiskBytes: nil,
            availableDiskBytesProvider: nil,
            folderPrefix: Self.folderPrefix
        ) {
        case .success(let copy):
            skippedCopyPaths.formUnion(copy.skippedPaths)
            tempWorkDirs.append(copy.url)
            return copy.url
        case .failure(let failure):
            lastCopyFailure = failure
            return nil
        }
    }

    private func canCheck(
        _ targets: [String],
        baseSnapshot: WorkspaceSnapshot,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?
    ) -> Bool {
        WorkspaceBatchApply.canStageTargets(
            targets,
            baseSnapshot: baseSnapshot,
            touchedPaths: touchedPaths,
            expectedOnDisk: expectedDiskState,
            workspace: workspace,
            locks: locks
        )
    }

    @discardableResult
    func apply(
        _ winning: [String: Data],
        baseSnapshot: WorkspaceSnapshot,
        workspace: WorkspaceScope?,
        locks: WorkspaceLockStore?,
        history: WorkspaceEditHistory? = nil,
        turnId: String? = nil,
        writeFile: (Data, URL) throws -> Void = { try WorkspaceScope.writeAtomically($0, to: $1) }
    ) -> Bool {
        guard let root else { return false }
        return WorkspaceBatchApply.apply(
            files: winning,
            in: root,
            baseSnapshot: baseSnapshot,
            expectedOnDisk: expectedAnswerDisk,
            skippedPaths: skippedCopyPaths,
            workspace: workspace,
            locks: locks,
            history: history,
            turnId: turnId,
            toolName: "check",
            historySummary: "corrected after the check",
            writeFile: writeFile
        )
    }
}
