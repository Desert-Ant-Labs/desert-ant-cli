import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Watches parent directories of integration files (`locks.json`, `permissions.json`,
/// global `permissions.json`, and `commands/` skill folders) so external client writes
/// propagate to a running `da chat` session and `status/<pid>.json` within 250ms.
///
/// Combines OS directory notifications (`DispatchSource.makeFileSystemObjectSource` / `kqueue`
/// on Apple platforms) with a lightweight fallback stamp poll for Linux/Windows or newly created
/// directories (such as `.desertant/commands` created after startup).
final class IntegrationFileWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.desertant.integration.watcher", qos: .utility)
    private let lock = NSLock()
    private var watchedDirs: [String] = []
    private var watchedFiles: [String] = []
    private var lastStamps: [String: IntegrationFileIO.FileStamp] = [:]
    private var onChange: @Sendable () -> Void
    private var debounceWork: DispatchWorkItem?
    private var pollTimer: DispatchSourceTimer?
    private var stopped = false

    #if canImport(Darwin)
    private var sources: [DispatchSourceFileSystemObject] = []
    #endif

    init(
        directories: [String],
        files: [String],
        pollIntervalSeconds: TimeInterval = 0.25,
        onChange: @escaping @Sendable () -> Void
    ) {
        self.watchedDirs = Array(Set(directories.filter { !$0.isEmpty })).sorted()
        self.watchedFiles = Array(Set(files.filter { !$0.isEmpty })).sorted()
        self.onChange = onChange
        for path in self.watchedFiles {
            self.lastStamps[path] = IntegrationFileIO.fileStamp(at: path)
        }
        for dir in self.watchedDirs {
            self.lastStamps[dir] = IntegrationFileIO.fileStamp(at: dir)
        }
        start(pollIntervalSeconds: pollIntervalSeconds)
    }

    deinit {
        stop()
    }

    func updateTargets(directories: [String], files: [String]) {
        queue.async { [weak self] in
            guard let self, !self.isStopped() else { return }
            self.teardownSources()
            self.lock.withLock {
                self.watchedDirs = Array(Set(directories.filter { !$0.isEmpty })).sorted()
                self.watchedFiles = Array(Set(files.filter { !$0.isEmpty })).sorted()
                self.lastStamps.removeAll()
                for path in self.watchedFiles {
                    self.lastStamps[path] = IntegrationFileIO.fileStamp(at: path)
                }
                for dir in self.watchedDirs {
                    self.lastStamps[dir] = IntegrationFileIO.fileStamp(at: dir)
                }
            }
            self.installDirectorySources()
        }
    }

    /// Synchronous stamp check callers can run immediately before any edit or approval check
    /// so even a file modified milliseconds ago never uses stale cached state.
    @discardableResult
    func checkNow() -> Bool {
        let changed: Bool = lock.withLock {
            var dirty = false
            for path in watchedFiles {
                let stamp = IntegrationFileIO.fileStamp(at: path)
                if lastStamps[path] != stamp {
                    lastStamps[path] = stamp
                    dirty = true
                }
            }
            for dir in watchedDirs {
                let stamp = IntegrationFileIO.fileStamp(at: dir)
                if lastStamps[dir] != stamp {
                    lastStamps[dir] = stamp
                    dirty = true
                }
            }
            return dirty
        }
        if changed {
            onChange()
        }
        return changed
    }

    func stop() {
        let timerToCancel: DispatchSourceTimer? = lock.withLock {
            stopped = true
            debounceWork?.cancel()
            debounceWork = nil
            let t = pollTimer
            pollTimer = nil
            return t
        }
        timerToCancel?.cancel()
        teardownSources()
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func start(pollIntervalSeconds: TimeInterval) {
        queue.async { [weak self] in
            guard let self, !self.isStopped() else { return }
            self.installDirectorySources()
        }
        let interval = max(0.10, pollIntervalSeconds)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(40))
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopped() else { return }
            _ = self.checkNow()
        }
        lock.withLock {
            pollTimer = timer
        }
        timer.resume()
    }

    private func scheduleDebouncedCheck() {
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped() else { return }
            _ = self.checkNow()
        }
        lock.withLock {
            debounceWork?.cancel()
            debounceWork = work
        }
        queue.asyncAfter(deadline: .now() + 0.04, execute: work)
    }

    private func installDirectorySources() {
        #if canImport(Darwin)
        let dirs = lock.withLock { watchedDirs }
        var created: [DispatchSourceFileSystemObject] = []
        for dir in dirs {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let src = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd,
                eventMask: [.write, .rename, .extend, .delete, .attrib],
                queue: queue
            )
            src.setEventHandler { [weak self] in
                self?.scheduleDebouncedCheck()
            }
            src.setCancelHandler {
                close(fd)
            }
            created.append(src)
        }
        let shouldCancel = lock.withLock { () -> Bool in
            if stopped { return true }
            sources.append(contentsOf: created)
            return false
        }
        if shouldCancel {
            for src in created { src.cancel() }
        } else {
            for src in created { src.resume() }
        }
        #endif
    }

    private func teardownSources() {
        #if canImport(Darwin)
        let toCancel: [DispatchSourceFileSystemObject] = lock.withLock {
            let current = sources
            sources.removeAll()
            return current
        }
        for src in toCancel {
            src.cancel()
        }
        #endif
    }
}

/// Thread-safe coordinator that watches `locks.json`, workspace `permissions.json`, global
/// `permissions.json`, and `commands/` folders, reconciling external edits cleanly into
/// `ToolPermissions`, `WorkspaceLockStore`, and `ChatStatusFile.Writer` within 250ms.
final class LiveIntegrationCoordinator: @unchecked Sendable {
    struct ReconciledState: Sendable {
        let globalPerms: PermissionStore.GlobalSettings
        let projectPerms: PermissionStore.ProjectSettings
        let diskAutoEditChanged: Bool
        let diskAutoEditValue: Bool
        let locks: [WorkspaceLock]
        let skills: [SkillRegistry.Skill]
    }

    private let stateLock = NSLock()
    private let reloadLock = NSLock()
    private var workspace: WorkspaceScope?
    private var lockStore: WorkspaceLockStore
    private let toolPermissions: ToolPermissions
    private let statusWriter: ChatStatusFile.Writer
    private let globalPermissionsURL: URL
    private let globalCommandsDir: URL
    private var lastDiskAutoEdit: Bool
    private var pendingDiskAutoEditChange: Bool? = nil
    private var latestGlobalPerms: PermissionStore.GlobalSettings
    private var latestProjectPerms: PermissionStore.ProjectSettings
    private var latestSkills: [SkillRegistry.Skill]
    private var watcher: IntegrationFileWatcher?
    private var onReconcile: (@Sendable (ReconciledState) -> Void)?

    init(
        workspace: WorkspaceScope?,
        lockStore: WorkspaceLockStore,
        toolPermissions: ToolPermissions,
        statusWriter: ChatStatusFile.Writer,
        initialGlobalPerms: PermissionStore.GlobalSettings,
        initialProjectPerms: PermissionStore.ProjectSettings,
        initialSkills: [SkillRegistry.Skill],
        globalPermissionsURL: URL = PermissionStore.globalFile,
        globalCommandsDir: URL = APIKey.file.deletingLastPathComponent().appendingPathComponent("commands", isDirectory: true),
        pollIntervalSeconds: TimeInterval = 0.25,
        onReconcile: (@Sendable (ReconciledState) -> Void)? = nil
    ) {
        self.workspace = workspace
        self.lockStore = lockStore
        self.toolPermissions = toolPermissions
        self.statusWriter = statusWriter
        self.globalPermissionsURL = globalPermissionsURL
        self.globalCommandsDir = globalCommandsDir
        self.lastDiskAutoEdit = initialProjectPerms.autoEdit
        self.latestGlobalPerms = initialGlobalPerms
        self.latestProjectPerms = initialProjectPerms
        self.latestSkills = initialSkills
        self.onReconcile = onReconcile

        let (dirs, files) = Self.targetPaths(
            workspace: workspace,
            globalPermissionsURL: globalPermissionsURL,
            globalCommandsDir: globalCommandsDir
        )
        self.watcher = IntegrationFileWatcher(
            directories: dirs,
            files: files,
            pollIntervalSeconds: pollIntervalSeconds
        ) { [weak self] in
            self?.reloadAndApply(consumePendingAutoEdit: false)
        }
    }

    deinit {
        stop()
    }

    func updateWorkspace(_ workspace: WorkspaceScope?, lockStore: WorkspaceLockStore, projectPerms: PermissionStore.ProjectSettings) {
        stateLock.withLock {
            self.workspace = workspace
            self.lockStore = lockStore
            self.latestProjectPerms = projectPerms
            self.lastDiskAutoEdit = projectPerms.autoEdit
            self.pendingDiskAutoEditChange = nil
        }
        let (dirs, files) = Self.targetPaths(
            workspace: workspace,
            globalPermissionsURL: globalPermissionsURL,
            globalCommandsDir: globalCommandsDir
        )
        watcher?.updateTargets(directories: dirs, files: files)
    }

    func recordCLIAutoEditWrite(_ diskAutoEdit: Bool) {
        stateLock.withLock {
            self.lastDiskAutoEdit = diskAutoEdit
            self.pendingDiskAutoEditChange = nil
        }
    }

    func stop() {
        let w = stateLock.withLock { () -> IntegrationFileWatcher? in
            let current = watcher
            watcher = nil
            return current
        }
        w?.stop()
    }

    /// Performs an immediate serialized reload from disk and consumes any pending external
    /// `permissions.json.autoEdit` toggle (whether detected earlier by the background watcher
    /// or just now), so `ChatREPL` always reconciles `autoEditEnabled`/`activeMode` cleanly.
    @discardableResult
    func syncNow() -> ReconciledState {
        return reloadAndApply(consumePendingAutoEdit: true)
    }

    @discardableResult
    func reloadAndApply(consumePendingAutoEdit: Bool = false) -> ReconciledState {
        reloadLock.lock()
        defer { reloadLock.unlock() }

        let (ws, store, prevDiskAutoEdit, priorPending, callback) = stateLock.withLock {
            (workspace, lockStore, lastDiskAutoEdit, pendingDiskAutoEditChange, onReconcile)
        }

        let newGlobal = PermissionStore.loadGlobal(from: globalPermissionsURL)
        let newProject = ws.map { PermissionStore.loadProject(in: $0) } ?? PermissionStore.ProjectSettings()
        let newLocks = store.reload()
        let newSkills = SkillRegistry.loadAll(workspace: ws)
        let diskAutoEditChangedNow = newProject.autoEdit != prevDiskAutoEdit
        let effectiveAutoEditChanged = diskAutoEditChangedNow || (consumePendingAutoEdit && priorPending != nil)
        let effectiveAutoEditValue = diskAutoEditChangedNow ? newProject.autoEdit : (priorPending ?? newProject.autoEdit)

        stateLock.withLock {
            latestGlobalPerms = newGlobal
            latestProjectPerms = newProject
            latestSkills = newSkills
            if diskAutoEditChangedNow {
                lastDiskAutoEdit = newProject.autoEdit
                pendingDiskAutoEditChange = consumePendingAutoEdit ? nil : newProject.autoEdit
            } else if consumePendingAutoEdit {
                pendingDiskAutoEditChange = nil
            }
        }

        toolPermissions.setProjectRules(newProject.rules, canSave: ws != nil)
        let effectiveWebAlways = newGlobal.alwaysAllowWeb || newProject.allowWeb
        toolPermissions.setAlwaysAllowWeb(effectiveWebAlways)

        // Update autoEdit/mode from permissions.json ONLY when permissions.json.autoEdit changed
        // on disk so unrelated client edits (such as updating protectedPaths) never clobber a
        // session-only `/auto-edit on` setting.
        var updatedAutoEdit: Bool? = nil
        var updatedAutoEditScope: String? = nil
        var updatedMode: String? = nil
        if diskAutoEditChangedNow, let ws, ws.writable {
            let curSnap = statusWriter.currentSnapshot()
            let curMode = curSnap.mode ?? "ask"
            if newProject.autoEdit {
                toolPermissions.setAutoEdit(true)
                updatedAutoEdit = true
                updatedAutoEditScope = "project"
                if curMode != HarnessMode.plan.rawValue {
                    updatedMode = HarnessMode.autoEdit.rawValue
                }
            } else {
                toolPermissions.setAutoEdit(false)
                updatedAutoEdit = false
                updatedAutoEditScope = "off"
                if curMode == HarnessMode.autoEdit.rawValue {
                    updatedMode = HarnessMode.ask.rawValue
                }
            }
        }

        let ruleStrings = newProject.rules.map(\.displayString)
        statusWriter.updateMetadata(
            autoEdit: updatedAutoEdit,
            autoEditScope: updatedAutoEditScope,
            mode: updatedMode,
            webAlwaysAllow: effectiveWebAlways,
            projectAllowCount: ruleStrings.count,
            projectAllowRules: ruleStrings,
            protectedPaths: newProject.protectedPaths,
            locks: newLocks.map(ChatStatusFile.StatusLock.from),
            skills: SkillRegistry.summaries(for: newSkills)
        )

        let reconciled = ReconciledState(
            globalPerms: newGlobal,
            projectPerms: newProject,
            diskAutoEditChanged: effectiveAutoEditChanged,
            diskAutoEditValue: effectiveAutoEditValue,
            locks: newLocks,
            skills: newSkills
        )
        callback?(reconciled)
        return reconciled
    }

    private static func targetPaths(
        workspace: WorkspaceScope?,
        globalPermissionsURL: URL,
        globalCommandsDir: URL
    ) -> (dirs: [String], files: [String]) {
        var dirs: [String] = [
            globalPermissionsURL.deletingLastPathComponent().path,
            globalCommandsDir.path,
        ]
        var files: [String] = [globalPermissionsURL.path]
        if let ws = workspace {
            dirs.append(ws.stateDirectory.path)
            files.append(ws.stateDirectory.appendingPathComponent("locks.json").path)
            files.append(ws.stateDirectory.appendingPathComponent("permissions.json").path)
            let projectCmds = ws.rootURL
                .appendingPathComponent(".desertant", isDirectory: true)
                .appendingPathComponent("commands", isDirectory: true)
            dirs.append(projectCmds.path)
            if !FileManager.default.fileExists(atPath: projectCmds.path) {
                dirs.append(ws.rootURL.path)
            }
        }
        return (dirs, files)
    }
}
