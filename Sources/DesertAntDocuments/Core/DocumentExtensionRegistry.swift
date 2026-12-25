import Foundation

/// Persisted user configuration for enabling/disabling extensions and trusting workspace extensions.
public struct DocumentExtensionSettings: Codable, Equatable, Sendable {
    public var disabledIDs: [String]
    /// Canonical directory paths of explicitly trusted workspace-local extensions.
    public var trustedWorkspacePaths: [String]
    /// Optional SHA-256 integrity pins (canonical directory -> manifest + command digest) so
    /// modifying a trusted workspace extension's manifest requires re-trusting.
    public var trustedWorkspaceHashes: [String: String]?

    public init(
        disabledIDs: [String] = [],
        trustedWorkspacePaths: [String] = [],
        trustedWorkspaceHashes: [String: String]? = nil
    ) {
        self.disabledIDs = disabledIDs
        self.trustedWorkspacePaths = trustedWorkspacePaths
        self.trustedWorkspaceHashes = trustedWorkspaceHashes
    }
}

/// Snapshot of a registered extension for CLI inspection, doctor checks, and native UI.
public struct DocumentExtensionInfo: Codable, Equatable, Sendable, Identifiable {
    public var id: String { descriptor.id }
    public let descriptor: DocumentExtensionDescriptor
    public let enabled: Bool
    public let trusted: Bool
    public let availability: DocumentExtensionAvailability

    public init(
        descriptor: DocumentExtensionDescriptor,
        enabled: Bool,
        trusted: Bool,
        availability: DocumentExtensionAvailability
    ) {
        self.descriptor = descriptor
        self.enabled = enabled
        self.trusted = trusted
        self.availability = availability
    }
}

/// Thread-safe registry that discovers, prioritizes, and dispatches both built-in Swift extensions
/// and external JSON-over-stdio plugins.
public final class DocumentExtensionRegistry: @unchecked Sendable {
    public static let shared = DocumentExtensionRegistry()

    private let lock = NSLock()
    private var builtInExtensions: [any DocumentExtension]
    private let globalExtensionsDirectory: URL?
    private let settingsFileURL: URL?

    public init(
        builtIns: [any DocumentExtension]? = nil,
        globalExtensionsDirectory: URL? = nil,
        settingsFileURL: URL? = nil,
        discoverGlobalExtensions: Bool = true,
        persistSettings: Bool = true
    ) {
        self.builtInExtensions = builtIns ?? Self.defaultBuiltIns()
        let configRoot = Self.defaultConfigRoot()
        if discoverGlobalExtensions {
            self.globalExtensionsDirectory = globalExtensionsDirectory
                ?? configRoot?.appendingPathComponent("extensions", isDirectory: true)
        } else {
            self.globalExtensionsDirectory = globalExtensionsDirectory
        }
        if persistSettings {
            self.settingsFileURL = settingsFileURL
                ?? configRoot?.appendingPathComponent("extensions.json")
        } else {
            self.settingsFileURL = settingsFileURL
        }
    }

    /// Creates an isolated in-memory registry (ideal for sandboxed native apps and unit tests).
    public static func inMemory(builtIns: [any DocumentExtension]? = nil) -> DocumentExtensionRegistry {
        DocumentExtensionRegistry(
            builtIns: builtIns,
            globalExtensionsDirectory: nil,
            settingsFileURL: nil,
            discoverGlobalExtensions: false,
            persistSettings: false
        )
    }

    public static func defaultBuiltIns() -> [any DocumentExtension] {
        [
            SpreadsheetExtension(),
            WordExtension(),
            SlidesExtension(),
            PDFExtension(),
        ]
    }

    private static func defaultConfigRoot() -> URL? {
        #if os(Windows)
        if let appData = ProcessInfo.processInfo.environment["APPDATA"], !appData.isEmpty {
            return URL(fileURLWithPath: appData, isDirectory: true).appendingPathComponent("desertant", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("desertant", isDirectory: true)
        #elseif os(macOS) || os(Linux)
        if let xdg = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !xdg.isEmpty {
            return URL(fileURLWithPath: xdg, isDirectory: true).appendingPathComponent("desertant", isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("desertant", isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("desertant", isDirectory: true)
        #endif
    }

    /// Registers an additional in-process Swift extension (useful for native apps or unit tests).
    public func register(_ ext: any DocumentExtension) {
        lock.lock()
        defer { lock.unlock() }
        builtInExtensions.removeAll { $0.descriptor.id == ext.descriptor.id }
        builtInExtensions.append(ext)
    }

    // MARK: - Settings Persistence (Lock-Protected)

    public func loadSettings() -> DocumentExtensionSettings {
        lock.lock()
        defer { lock.unlock() }
        return loadSettingsLocked()
    }

    public func saveSettings(_ settings: DocumentExtensionSettings) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveSettingsLocked(settings)
    }

    private func loadSettingsLocked() -> DocumentExtensionSettings {
        guard let url = settingsFileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(DocumentExtensionSettings.self, from: data) else {
            return DocumentExtensionSettings()
        }
        return decoded
    }

    private func saveSettingsLocked(_ settings: DocumentExtensionSettings) throws {
        guard let url = settingsFileURL else { return }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(settings)
        try data.write(to: url, options: .atomic)
        #if !os(Windows)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        #endif
    }

    public func setEnabled(_ id: String, enabled: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        var settings = loadSettingsLocked()
        if enabled {
            settings.disabledIDs.removeAll { $0 == id }
        } else if !settings.disabledIDs.contains(id) {
            settings.disabledIDs.append(id)
            settings.disabledIDs.sort()
        }
        try saveSettingsLocked(settings)
    }

    public func trustWorkspaceExtension(at manifestOrDir: URL) throws -> String {
        let canonical = canonicalExtensionDirectory(for: manifestOrDir)
        let manifestURL = URL(fileURLWithPath: canonical, isDirectory: true).appendingPathComponent("extension.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw DocumentError("No extension.json manifest found in '\(canonical)'.")
        }
        // Validate manifest parses cleanly before trusting.
        _ = try ExternalDocumentExtension.load(manifestURL: manifestURL, isWorkspaceLocal: true)
        let digest = Self.manifestFingerprint(manifestURL: manifestURL)

        lock.lock()
        defer { lock.unlock() }
        var settings = loadSettingsLocked()
        if !settings.trustedWorkspacePaths.contains(canonical) {
            settings.trustedWorkspacePaths.append(canonical)
            settings.trustedWorkspacePaths.sort()
        }
        var hashes = settings.trustedWorkspaceHashes ?? [:]
        hashes[canonical] = digest
        settings.trustedWorkspaceHashes = hashes
        try saveSettingsLocked(settings)
        return canonical
    }

    public func untrustWorkspaceExtension(at manifestOrDir: URL) throws {
        let canonical = canonicalExtensionDirectory(for: manifestOrDir)
        lock.lock()
        defer { lock.unlock() }
        var settings = loadSettingsLocked()
        settings.trustedWorkspacePaths.removeAll { $0 == canonical }
        settings.trustedWorkspaceHashes?.removeValue(forKey: canonical)
        try saveSettingsLocked(settings)
    }

    private func canonicalExtensionDirectory(for url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath()
        if resolved.lastPathComponent == "extension.json" {
            return resolved.deletingLastPathComponent().path
        }
        return resolved.path
    }

    private func isWorkspaceTrusted(manifestPath: String, settings: DocumentExtensionSettings) -> Bool {
        let manifestURL = URL(fileURLWithPath: manifestPath).resolvingSymlinksInPath()
        let dir = manifestURL.deletingLastPathComponent().resolvingSymlinksInPath().path
        #if os(Windows)
        let matchedKey = settings.trustedWorkspacePaths.first { $0.caseInsensitiveCompare(dir) == .orderedSame }
        #else
        let matchedKey = settings.trustedWorkspacePaths.contains(dir) ? dir : nil
        #endif
        guard let key = matchedKey else { return false }
        if let pinned = settings.trustedWorkspaceHashes?[key] {
            return pinned == Self.manifestFingerprint(manifestURL: manifestURL)
        }
        return true
    }

    /// Computes a deterministic SHA-256 fingerprint of `extension.json` (plus any local command script inside the dir).
    private static func manifestFingerprint(manifestURL: URL) -> String {
        var material = (try? Data(contentsOf: manifestURL)) ?? Data()
        if let ext = try? ExternalDocumentExtension.load(manifestURL: manifestURL, isWorkspaceLocal: true) {
            let dirPath = ext.manifestDirectory.path
            for part in ext.command {
                if part.hasPrefix(dirPath + "/"), let scriptBytes = try? Data(contentsOf: URL(fileURLWithPath: part)) {
                    material.append(0)
                    material.append(scriptBytes)
                }
            }
        }
        return PureSHA256.hex(material)
    }

    // MARK: - Discovery & Resolution

    /// Lists all discovered extensions (built-in, user-global, and workspace-local) with status metadata.
    public func listExtensions(workspaceRoot: URL? = nil) -> [DocumentExtensionInfo] {
        let settings = loadSettings()
        let disabled = Set(settings.disabledIDs)

        let all = allDiscoveredExtensions(workspaceRoot: workspaceRoot)
        return all.map { ext in
            let isTrusted: Bool
            switch ext.descriptor.source {
            case .builtIn, .userGlobal:
                isTrusted = true
            case .workspaceLocal(let manifestPath):
                isTrusted = isWorkspaceTrusted(manifestPath: manifestPath, settings: settings)
            }
            let isEnabled = !disabled.contains(ext.descriptor.id)
            let availability = isTrusted ? ext.isAvailable() : DocumentExtensionAvailability(
                available: false,
                backend: "untrusted-workspace-plugin",
                note: "Workspace extension is not trusted (or changed since last trusted)."
            )
            return DocumentExtensionInfo(
                descriptor: ext.descriptor,
                enabled: isEnabled,
                trusted: isTrusted,
                availability: availability
            )
        }
    }

    /// Returns all active, enabled, trusted, and available handlers matching `fileExtension` and `capability`,
    /// ordered by `(priority DESC, id ASC)`.
    public func handlers(
        forExtension rawExt: String,
        capability: DocumentCapabilities,
        workspaceRoot: URL? = nil
    ) -> [any DocumentExtension] {
        let extLower = rawExt.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        guard !extLower.isEmpty else { return [] }
        let settings = loadSettings()
        let disabled = Set(settings.disabledIDs)

        return allDiscoveredExtensions(workspaceRoot: workspaceRoot).filter { ext in
            let d = ext.descriptor
            guard !disabled.contains(d.id) else { return false }
            guard d.extensions.contains(extLower) else { return false }
            guard d.capabilities.contains(capability) else { return false }
            if case .workspaceLocal(let manifestPath) = d.source {
                guard isWorkspaceTrusted(manifestPath: manifestPath, settings: settings) else { return false }
            }
            return ext.isAvailable().available
        }
    }

    /// Returns the highest-priority handler for a file URL and capability.
    public func handler(
        for url: URL,
        capability: DocumentCapabilities,
        workspaceRoot: URL? = nil
    ) -> (any DocumentExtension)? {
        handlers(forExtension: url.pathExtension, capability: capability, workspaceRoot: workspaceRoot).first
    }

    /// Returns the set of all file extensions currently handled by at least one active extension with `capability`.
    public func supportedExtensions(
        capability: DocumentCapabilities = .read,
        workspaceRoot: URL? = nil
    ) -> Set<String> {
        let infos = listExtensions(workspaceRoot: workspaceRoot)
        var out: Set<String> = []
        for info in infos where info.enabled && info.trusted && info.availability.available && info.descriptor.capabilities.contains(capability) {
            out.formUnion(info.descriptor.extensions)
        }
        return out
    }

    /// Looks up a single extension by exact ID. By default enforces enabled and workspace-trust gates.
    public func extensionByID(
        _ id: String,
        workspaceRoot: URL? = nil,
        includeUntrusted: Bool = false
    ) -> (any DocumentExtension)? {
        let settings = loadSettings()
        let disabled = Set(settings.disabledIDs)
        return allDiscoveredExtensions(workspaceRoot: workspaceRoot).first { ext in
            guard ext.descriptor.id == id else { return false }
            if !includeUntrusted {
                guard !disabled.contains(ext.descriptor.id) else { return false }
                if case .workspaceLocal(let manifestPath) = ext.descriptor.source {
                    guard isWorkspaceTrusted(manifestPath: manifestPath, settings: settings) else { return false }
                }
            }
            return true
        }
    }

    private func allDiscoveredExtensions(workspaceRoot: URL?) -> [any DocumentExtension] {
        lock.lock()
        var list: [any DocumentExtension] = builtInExtensions
        lock.unlock()

        if let globalDir = globalExtensionsDirectory {
            list.append(contentsOf: discoverExternal(in: globalDir, isWorkspaceLocal: false))
        }
        if let wsRoot = workspaceRoot {
            let localDir = wsRoot
                .appendingPathComponent(".desertant", isDirectory: true)
                .appendingPathComponent("extensions", isDirectory: true)
            list.append(contentsOf: discoverExternal(in: localDir, isWorkspaceLocal: true))
        }

        // Sort deterministically: highest priority first, then lexicographical ID.
        list.sort { a, b in
            if a.descriptor.priority != b.descriptor.priority {
                return a.descriptor.priority > b.descriptor.priority
            }
            return a.descriptor.id < b.descriptor.id
        }
        return list
    }

    private func discoverExternal(in directory: URL, isWorkspaceLocal: Bool) -> [any DocumentExtension] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var loaded: [any DocumentExtension] = []
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let manifestURL = child.appendingPathComponent("extension.json")
            guard fm.fileExists(atPath: manifestURL.path) else { continue }
            if let ext = try? ExternalDocumentExtension.load(manifestURL: manifestURL, isWorkspaceLocal: isWorkspaceLocal) {
                loaded.append(ext)
            }
        }
        return loaded
    }
}
