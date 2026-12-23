import ArgumentParser
import Foundation

/// Resolves every canonical CLI and workspace integration path (`da paths --json [--dir <folder>]`)
/// so external clients never reimplement slugging, FNV-64 hashing, or platform case rules.
struct PathsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "paths",
        abstract: "Print canonical cache, config, status, session, and workspace state paths."
    )

    @Option(name: .long, help: "Working folder to resolve workspace state paths for (defaults to current directory).")
    var dir: String?

    @Flag(name: .customLong("no-dir"), help: "Return global paths only with workspace set to null.")
    var noDir = false

    @OptionGroup var options: GlobalOptions

    struct WorkspacePaths: Codable, Equatable, Sendable {
        let root: String
        let canonicalRoot: String
        let stateKey: String
        let stateDir: String
        let locksFile: String
        let permissionsFile: String
        let historyDir: String
        let historyIndexFile: String
        let historyBlobsDir: String
        let sessionFolderKey: String
        let sessionFolderDir: String
        let commandsDir: String
    }

    struct Report: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let cliVersion: String
        let platform: String
        let cacheDir: String
        let configDir: String
        let stateRootDir: String
        let statusDir: String
        let sessionsDir: String
        let serversDir: String
        let globalPermissionsFile: String
        let globalCommandsDir: String
        let workspace: WorkspacePaths?

        enum CodingKeys: String, CodingKey {
            case schemaVersion, cliVersion, platform, cacheDir, configDir, stateRootDir
            case statusDir, sessionsDir, serversDir, globalPermissionsFile, globalCommandsDir, workspace
        }

        // Explicitly emit `"workspace": null` when nil so JSON matches `paths.schema.json` required key.
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(schemaVersion, forKey: .schemaVersion)
            try c.encode(cliVersion, forKey: .cliVersion)
            try c.encode(platform, forKey: .platform)
            try c.encode(cacheDir, forKey: .cacheDir)
            try c.encode(configDir, forKey: .configDir)
            try c.encode(stateRootDir, forKey: .stateRootDir)
            try c.encode(statusDir, forKey: .statusDir)
            try c.encode(sessionsDir, forKey: .sessionsDir)
            try c.encode(serversDir, forKey: .serversDir)
            try c.encode(globalPermissionsFile, forKey: .globalPermissionsFile)
            try c.encode(globalCommandsDir, forKey: .globalCommandsDir)
            if let workspace {
                try c.encode(workspace, forKey: .workspace)
            } else {
                try c.encodeNil(forKey: .workspace)
            }
        }
    }

    static var currentPlatformName: String {
        #if os(macOS) || os(iOS) || os(tvOS) || os(visionOS)
        return "macos"
        #elseif os(Windows)
        return "windows"
        #else
        return "linux"
        #endif
    }

    static func resolve(
        dir: String? = nil,
        noDir: Bool = false,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Report {
        let cacheDir = DownloadState.cliCacheBaseDirectory(env: env)
        let configDir = APIKey.file.deletingLastPathComponent().path
        let stateRootDir = WorkspaceStateDirectory.rootDirectory().path
        let statusDir = ChatStatusFile.defaultDirectory(env: env)
        let sessionsDir = ChatSessionStore.defaultDirectory(env: env)
        let serversDir = ServeDiscovery.defaultRegistryDirectory(env: env)
        let globalPermissionsFile = PermissionStore.globalFile.path
        let globalCommandsDir = (configDir as NSString).appendingPathComponent("commands")

        let ws: WorkspacePaths? = {
            guard !noDir else { return nil }
            let rawDir: String
            if let dir, !dir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                rawDir = WorkspaceConfig.expandPath(dir)
            } else {
                rawDir = FileManager.default.currentDirectoryPath
            }
            let stdURL = URL(fileURLWithPath: rawDir, isDirectory: true).standardizedFileURL
            let canonicalURL = stdURL.resolvingSymlinksInPath().standardizedFileURL
            let stateDirURL = WorkspaceStateDirectory.url(for: canonicalURL)
            let stateKey = stateDirURL.lastPathComponent
            let historyDir = stateDirURL.appendingPathComponent("history", isDirectory: true)
            let sessionFolderKey = ChatTranscript.folderKey(for: canonicalURL.path)
            let sessionFolderDir = (sessionsDir as NSString).appendingPathComponent(sessionFolderKey)
            let commandsDir = canonicalURL
                .appendingPathComponent(".desertant", isDirectory: true)
                .appendingPathComponent("commands", isDirectory: true)
                .path
            return WorkspacePaths(
                root: stdURL.path,
                canonicalRoot: canonicalURL.path,
                stateKey: stateKey,
                stateDir: stateDirURL.path,
                locksFile: stateDirURL.appendingPathComponent("locks.json").path,
                permissionsFile: stateDirURL.appendingPathComponent("permissions.json").path,
                historyDir: historyDir.path,
                historyIndexFile: historyDir.appendingPathComponent("index.json").path,
                historyBlobsDir: historyDir.appendingPathComponent("blobs", isDirectory: true).path,
                sessionFolderKey: sessionFolderKey,
                sessionFolderDir: sessionFolderDir,
                commandsDir: commandsDir
            )
        }()

        return Report(
            schemaVersion: 1,
            cliVersion: Version.cli,
            platform: currentPlatformName,
            cacheDir: cacheDir,
            configDir: configDir,
            stateRootDir: stateRootDir,
            statusDir: statusDir,
            sessionsDir: sessionsDir,
            serversDir: serversDir,
            globalPermissionsFile: globalPermissionsFile,
            globalCommandsDir: globalCommandsDir,
            workspace: ws
        )
    }

    func validate() throws {
        if noDir && dir != nil {
            throw ValidationError("Pass either --dir or --no-dir, not both.")
        }
    }

    func run() throws {
        let out = Output(options: options)
        let report = Self.resolve(dir: dir, noDir: noDir)
        if out.isJSON {
            out.emit(report)
            return
        }
        let p = out.palette
        func row(_ label: String, _ value: String) {
            out.line("  \(p.dim(label.padding(toLength: 18, withPad: " ", startingAt: 0)))\(value)")
        }
        out.line()
        out.line(p.heading("Global paths"))
        row("Cache", report.cacheDir)
        row("Config", report.configDir)
        row("Status", report.statusDir)
        row("Sessions", report.sessionsDir)
        row("Servers", report.serversDir)
        row("Permissions", report.globalPermissionsFile)
        row("Global skills", report.globalCommandsDir)
        if let ws = report.workspace {
            out.line()
            out.line(p.heading("Workspace paths"))
            row("Root", ws.canonicalRoot)
            row("State dir", ws.stateDir)
            row("Locks", ws.locksFile)
            row("Permissions", ws.permissionsFile)
            row("History index", ws.historyIndexFile)
            row("Session folder", ws.sessionFolderDir)
            row("Project skills", ws.commandsDir)
        }
        out.line()
    }
}
