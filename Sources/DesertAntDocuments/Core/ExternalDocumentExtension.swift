import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Hardened external JSON-over-stdio extension (`protocolVersion: 1`).
///
/// Security invariants:
/// - Strict environment allowlist (no credentials, proxies, or dynamic loader injection vars).
/// - Bounded execution timeout, stdout/stderr byte caps, and zombie cleanup via `waitUntilExit()`.
/// - `planEdit` / `create` write only to a `0o700` isolated staging directory; the host verifies
///   regular-file type, symlink containment, and `maxFileBytes` before reading bytes.
public final class ExternalDocumentExtension: DocumentExtension, Sendable {
    public let descriptor: DocumentExtensionDescriptor
    public let manifestDirectory: URL
    public let command: [String]
    public let timeoutSeconds: Double
    public let policy: DocumentExtensionPolicy

    public init(
        descriptor: DocumentExtensionDescriptor,
        manifestDirectory: URL,
        command: [String],
        timeoutSeconds: Double = 30,
        policy: DocumentExtensionPolicy = .default
    ) {
        self.descriptor = descriptor
        self.manifestDirectory = manifestDirectory
        self.command = command
        self.timeoutSeconds = max(1, min(300, timeoutSeconds))
        self.policy = policy
    }

    public static func load(
        manifestURL: URL,
        isWorkspaceLocal: Bool,
        policy: DocumentExtensionPolicy = .default
    ) throws -> ExternalDocumentExtension {
        let vals = try? manifestURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        if vals?.isRegularFile == false {
            throw DocumentError("Extension manifest '\(manifestURL.path)' is not a regular file.")
        }
        if let sz = vals?.fileSize, sz > 256 * 1024 {
            throw DocumentError("Extension manifest '\(manifestURL.path)' exceeds 256 KB limit.")
        }
        let data = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(DocumentExtensionManifest.self, from: data)
        guard manifest.protocolVersion == 1 else {
            throw DocumentError("Unsupported extension manifest protocolVersion \(manifest.protocolVersion) in \(manifestURL.path).")
        }
        let cleanID = manifest.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanID.isEmpty else {
            throw DocumentError("Extension manifest missing non-empty 'id' in \(manifestURL.path).")
        }
        guard !cleanID.lowercased().hasPrefix("builtin.") else {
            throw DocumentError("External extension id '\(cleanID)' must not use reserved 'builtin.' prefix.")
        }
        guard !manifest.extensions.isEmpty else {
            throw DocumentError("Extension '\(cleanID)' must declare at least one file extension.")
        }
        guard !manifest.command.isEmpty else {
            throw DocumentError("Extension '\(cleanID)' must declare a non-empty 'command'.")
        }

        let dir = manifestURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let resolvedCommand = try resolveCommand(manifest.command, in: dir)
        let defaultPriority = isWorkspaceLocal ? 300 : 200
        let clampedPriority = max(1, min(500, manifest.priority ?? defaultPriority))
        let source: DocumentExtensionSource = isWorkspaceLocal
            ? .workspaceLocal(manifestPath: manifestURL.resolvingSymlinksInPath().path)
            : .userGlobal(manifestPath: manifestURL.resolvingSymlinksInPath().path)

        let descriptor = DocumentExtensionDescriptor(
            id: cleanID,
            name: manifest.name,
            version: manifest.version,
            summary: manifest.summary ?? "External document extension (\(manifest.extensions.joined(separator: ", ")))",
            extensions: manifest.extensions,
            capabilities: manifest.capabilities,
            priority: clampedPriority,
            source: source
        )
        return ExternalDocumentExtension(
            descriptor: descriptor,
            manifestDirectory: dir,
            command: resolvedCommand,
            timeoutSeconds: manifest.timeoutSeconds ?? policy.timeoutSeconds,
            policy: policy
        )
    }

    private static func isContained(_ childPath: String, inside parentDirPath: String) -> Bool {
        var parent = parentDirPath.replacingOccurrences(of: "\\", with: "/")
        while parent.count > 1 && parent.hasSuffix("/") { parent.removeLast() }
        let child = childPath.replacingOccurrences(of: "\\", with: "/")
        #if os(Windows)
        let p = parent.lowercased()
        let c = child.lowercased()
        return c == p || c.hasPrefix(p + "/")
        #else
        return child == parent || child.hasPrefix(parent + "/")
        #endif
    }

    private static func resolveCommand(_ raw: [String], in dir: URL) throws -> [String] {
        var resolved: [String] = []
        let canonicalDir = dir.resolvingSymlinksInPath().path
        for (idx, part) in raw.enumerated() {
            guard !part.isEmpty, !part.contains("\0") else {
                throw DocumentError("Extension command contains an empty or NUL argument.")
            }
            let components = part.split(whereSeparator: { $0 == "/" || $0 == "\\" })
            if components.contains("..") {
                throw DocumentError("Extension command argument '\(part)' must not traverse parent directories.")
            }
            let hasSep = part.contains("/") || part.contains("\\")
            let isAbsolute = part.hasPrefix("/") || part.hasPrefix("\\")
                || (part.count >= 2 && part[part.index(part.startIndex, offsetBy: 1)] == ":")
            if idx == 0 {
                if hasSep && !isAbsolute {
                    let rel = part.hasPrefix("./") || part.hasPrefix(".\\") ? String(part.dropFirst(2)) : part
                    let candidate = dir.appendingPathComponent(rel).resolvingSymlinksInPath()
                    guard isContained(candidate.path, inside: canonicalDir) else {
                        throw DocumentError("Extension executable '\(part)' escapes extension folder.")
                    }
                    resolved.append(candidate.path)
                } else {
                    resolved.append(part)
                }
            } else if !part.hasPrefix("-") && !isAbsolute {
                let candidate = dir.appendingPathComponent(part)
                let existsOrSymlink = FileManager.default.fileExists(atPath: candidate.path)
                    || ((try? FileManager.default.destinationOfSymbolicLink(atPath: candidate.path)) != nil)
                if existsOrSymlink {
                    let canonical = candidate.resolvingSymlinksInPath()
                    guard isContained(canonical.path, inside: canonicalDir) else {
                        throw DocumentError("Extension argument '\(part)' escapes extension folder via symlink.")
                    }
                    resolved.append(canonical.path)
                    continue
                }
                resolved.append(part)
            } else {
                resolved.append(part)
            }
        }
        return resolved
    }

    public func isAvailable() -> DocumentExtensionAvailability {
        #if !(os(macOS) || os(Linux) || os(Windows))
        return DocumentExtensionAvailability(available: false, backend: "stdio-plugin", note: "External stdio plugins are only supported on desktop platforms.")
        #else
        guard let exe = command.first, !exe.isEmpty else {
            return DocumentExtensionAvailability(available: false, backend: "stdio-plugin", note: "Empty command")
        }
        if exe.contains("/") || exe.contains("\\") {
            let ok = FileManager.default.isExecutableFile(atPath: exe)
            return DocumentExtensionAvailability(
                available: ok,
                backend: "stdio-plugin",
                note: ok ? nil : "Executable not found or not executable: \(exe)"
            )
        }
        let found = Self.findInPATH(exe) != nil
        return DocumentExtensionAvailability(
            available: found,
            backend: "stdio-plugin",
            note: found ? nil : "Command '\(exe)' not found on PATH"
        )
        #endif
    }

    public func outline(at url: URL) throws -> DocumentOutline {
        let resp: PluginResponse<DocumentOutline> = try invoke(method: "outline", path: url.path, params: [:])
        guard let result = resp.result else {
            throw DocumentError(resp.error ?? "Plugin '\(descriptor.id)' returned no outline.")
        }
        return result
    }

    public func read(at url: URL, request: DocumentReadRequest) throws -> DocumentReadResult {
        var params: [String: DocumentJSONValue] = [
            "maxBytes": .int(request.maxBytes),
            "includeFormulas": .bool(request.includeFormulas),
            "includeComments": .bool(request.includeComments),
            "includeTrackedChanges": .bool(request.includeTrackedChanges),
        ]
        if let s = request.section { params["section"] = .string(s) }
        if let o = request.offset { params["offset"] = .int(o) }
        if let l = request.limit { params["limit"] = .int(l) }
        let resp: PluginResponse<DocumentReadResult> = try invoke(method: "read", path: url.path, params: params)
        guard let result = resp.result else {
            throw DocumentError(resp.error ?? "Plugin '\(descriptor.id)' returned no read result.")
        }
        return result
    }

    public func search(at url: URL, query: DocumentSearchQuery) throws -> [DocumentSearchHit] {
        guard descriptor.capabilities.contains(.search) else {
            let readResult = try read(at: url, request: DocumentReadRequest(maxBytes: 512 * 1024))
            return DocumentSearchHelper.searchText(readResult.text, query: query, defaultSection: nil)
        }
        let params: [String: DocumentJSONValue] = [
            "query": .string(query.query),
            "caseSensitive": .bool(query.caseSensitive),
            "isRegex": .bool(query.isRegex),
            "maxMatches": .int(query.maxMatches),
        ]
        let resp: PluginResponse<[DocumentSearchHit]> = try invoke(method: "search", path: url.path, params: params)
        if let err = resp.error { throw DocumentError(err) }
        return resp.result ?? []
    }

    public func planEdit(
        at url: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions
    ) throws -> DocumentEditPlan {
        guard !policy.readOnly else {
            throw DocumentError("Extension '\(descriptor.id)' is running under read-only policy.")
        }
        return try invokeStagedMutation(method: "edit", targetURL: url, operations: operations, options: options, title: nil)
    }

    public func create(at url: URL, spec: DocumentCreateSpec) throws -> DocumentEditPlan {
        guard !policy.readOnly else {
            throw DocumentError("Extension '\(descriptor.id)' is running under read-only policy.")
        }
        return try invokeStagedMutation(method: "create", targetURL: url, operations: spec.operations, options: spec.options, title: spec.title)
    }

    public func validate(at url: URL) -> [DocumentValidationIssue] {
        guard descriptor.capabilities.contains(.validate) else { return [] }
        do {
            let resp: PluginResponse<[DocumentValidationIssue]> = try invoke(method: "validate", path: url.path, params: [:])
            return resp.result ?? []
        } catch {
            return [DocumentValidationIssue(severity: .warning, code: "plugin_error", message: error.localizedDescription)]
        }
    }

    public func diff(before: Data, after: Data, relativePath: String) -> DocumentSemanticDiff? {
        guard descriptor.capabilities.contains(.diff) else { return nil }
        do {
            let tempDir = try Self.makePrivateTempDirectory(prefix: "da-ext-diff-")
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let ext = (relativePath as NSString).pathExtension
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let leftURL = tempDir.appendingPathComponent("before\(suffix)")
            let rightURL = tempDir.appendingPathComponent("after\(suffix)")
            try before.write(to: leftURL)
            try after.write(to: rightURL)
            let params: [String: DocumentJSONValue] = [
                "beforePath": .string(leftURL.path),
                "afterPath": .string(rightURL.path),
                "relativePath": .string(relativePath),
            ]
            let resp: PluginResponse<DocumentSemanticDiff> = try invoke(method: "diff", path: rightURL.path, params: params)
            return resp.result
        } catch {
            return nil
        }
    }

    private static func makePrivateTempDirectory(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)\(UUID().uuidString)", isDirectory: true)
        #if os(Windows)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #else
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        #endif
        return dir
    }

    private struct StagedResult: Codable {
        let stagedPath: String
        let summary: String
        let diff: DocumentSemanticDiff?
        let warnings: [String]?
    }

    private func invokeStagedMutation(
        method: String,
        targetURL: URL,
        operations: [DocumentOperation],
        options: DocumentEditOptions,
        title: String?
    ) throws -> DocumentEditPlan {
        let stageDir = try Self.makePrivateTempDirectory(prefix: "da-ext-stage-")
        defer { try? FileManager.default.removeItem(at: stageDir) }

        let ext = targetURL.pathExtension
        let stagedFile = stageDir.appendingPathComponent("output" + (ext.isEmpty ? "" : ".\(ext)"))

        let enc = JSONEncoder()
        let opsData = try enc.encode(operations)
        let opsJSON = try JSONDecoder().decode(DocumentJSONValue.self, from: opsData)

        var params: [String: DocumentJSONValue] = [
            "stagedPath": .string(stagedFile.path),
            "operations": opsJSON,
            "trackChanges": .bool(options.trackChanges),
            "author": .string(options.author),
        ]
        if let title { params["title"] = .string(title) }

        let resp: PluginResponse<StagedResult> = try invoke(method: method, path: targetURL.path, params: params)
        guard let result = resp.result else {
            throw DocumentError(resp.error ?? "Plugin '\(descriptor.id)' failed to stage \(method).")
        }
        let resolvedStaged = URL(fileURLWithPath: result.stagedPath).resolvingSymlinksInPath()
        let canonicalStageDir = stageDir.resolvingSymlinksInPath().path
        guard Self.isContained(resolvedStaged.path, inside: canonicalStageDir),
              resolvedStaged.path != canonicalStageDir else {
            throw DocumentError("Plugin '\(descriptor.id)' returned a staged path outside its staging folder.")
        }
        // Verify regular file and size BEFORE reading into memory (blocks FIFO hangs and sparse-file OOMs).
        let attrs = try FileManager.default.attributesOfItem(atPath: resolvedStaged.path)
        let fileType = attrs[.type] as? FileAttributeType
        guard fileType == .typeRegular else {
            throw DocumentError("Plugin '\(descriptor.id)' staged output is not a regular file.")
        }
        let fileSize = (attrs[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize <= policy.maxFileBytes else {
            throw DocumentError("Plugin '\(descriptor.id)' output exceeded maxFileBytes (\(policy.maxFileBytes)).")
        }
        let bytes = try Data(contentsOf: resolvedStaged)
        guard bytes.count <= policy.maxFileBytes else {
            throw DocumentError("Plugin '\(descriptor.id)' output exceeded maxFileBytes (\(policy.maxFileBytes)).")
        }
        let fallbackDiff = DocumentSemanticDiff(
            relativePath: targetURL.lastPathComponent,
            format: descriptor.extensions.first ?? "document",
            summary: result.summary,
            unifiedText: result.summary
        )
        return DocumentEditPlan(
            proposedBytes: bytes,
            summary: result.summary,
            diff: result.diff ?? fallbackDiff,
            warnings: result.warnings ?? []
        )
    }

    // MARK: - Wire Execution

    private struct PluginRequest: Encodable {
        let protocolVersion: Int
        let method: String
        let path: String
        let params: [String: DocumentJSONValue]
    }

    private struct PluginResponse<T: Decodable>: Decodable {
        let ok: Bool?
        let result: T?
        let error: String?
    }

    private func invoke<T: Decodable>(
        method: String,
        path: String,
        params: [String: DocumentJSONValue]
    ) throws -> PluginResponse<T> {
        #if !(os(macOS) || os(Linux) || os(Windows))
        throw DocumentError("External stdio plugins are not supported on this platform.")
        #else
        guard let exe = command.first else {
            throw DocumentError("Extension '\(descriptor.id)' has no executable.")
        }
        let executablePath: String
        if exe.contains("/") || exe.contains("\\") {
            executablePath = exe
        } else if let found = Self.findInPATH(exe) {
            executablePath = found
        } else {
            throw DocumentError("Extension '\(descriptor.id)' executable '\(exe)' not found on PATH.")
        }

        let req = PluginRequest(protocolVersion: 1, method: method, path: path, params: params)
        let reqData = try JSONEncoder().encode(req)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = Array(command.dropFirst())
        process.currentDirectoryURL = manifestDirectory
        process.environment = Self.sanitizedEnvironment()

        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe

        #if !os(Windows)
        // Prevent SIGPIPE from killing the host if the plugin exits before reading stdin.
        signal(SIGPIPE, SIG_IGN)
        #endif

        try process.run()

        let maxStdoutBytes = max(4 * 1024 * 1024, min(policy.maxFileBytes, 32 * 1024 * 1024))
        let maxStderrBytes = 256 * 1024
        let outBox = BoundedDataBox(limit: maxStdoutBytes)
        let errBox = BoundedDataBox(limit: maxStderrBytes)
        let group = DispatchGroup()

        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.readBounded(from: outPipe.fileHandleForReading, into: outBox)
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            Self.readBounded(from: errPipe.fileHandleForReading, into: errBox)
            group.leave()
        }

        do {
            try inPipe.fileHandleForWriting.write(contentsOf: reqData)
            try inPipe.fileHandleForWriting.write(contentsOf: Data([0x0A]))
            try inPipe.fileHandleForWriting.close()
        } catch {
            try? inPipe.fileHandleForWriting.close()
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        var timedOut = false
        var overflowed = false
        while process.isRunning {
            if outBox.didOverflow {
                overflowed = true
                break
            }
            if Date() >= deadline {
                timedOut = true
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }

        if timedOut || overflowed {
            process.terminate()
            let graceDeadline = Date().addingTimeInterval(0.25)
            while process.isRunning && Date() < graceDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            #if !os(Windows)
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            #endif
            process.waitUntilExit()
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            _ = group.wait(timeout: .now() + 1.0)
            if overflowed {
                throw DocumentError("Extension '\(descriptor.id)' stdout exceeded \(maxStdoutBytes) byte limit on '\(method)'.")
            }
            throw DocumentError("Extension '\(descriptor.id)' timed out after \(Int(timeoutSeconds))s running '\(method)'.")
        }

        process.waitUntilExit()
        _ = group.wait(timeout: .now() + 2.0)
        if outBox.didOverflow {
            throw DocumentError("Extension '\(descriptor.id)' stdout exceeded \(maxStdoutBytes) byte limit on '\(method)'.")
        }
        let stdoutData = outBox.get()
        let stderrText = String(decoding: errBox.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        guard process.terminationStatus == 0 else {
            let detail = stderrText.isEmpty ? "exit \(process.terminationStatus)" : stderrText
            throw DocumentError("Extension '\(descriptor.id)' failed on '\(method)': \(detail)")
        }

        do {
            return try JSONDecoder().decode(PluginResponse<T>.self, from: stdoutData)
        } catch {
            let preview = String(decoding: stdoutData.prefix(240), as: UTF8.self)
            throw DocumentError("Extension '\(descriptor.id)' returned invalid JSON for '\(method)': \(preview)")
        }
        #endif
    }

    private static func readBounded(from handle: FileHandle, into box: BoundedDataBox) {
        while true {
            let chunk: Data
            do {
                guard let data = try handle.read(upToCount: 8192), !data.isEmpty else { break }
                chunk = data
            } catch {
                break
            }
            if !box.append(chunk) {
                try? handle.close()
                break
            }
        }
    }

    /// Strict environment allowlist so external plugins never inherit secrets, proxy credentials,
    /// or dynamic linker injection variables.
    private static func sanitizedEnvironment() -> [String: String] {
        let allowedExact: Set<String> = [
            "PATH", "HOME", "TMPDIR", "TEMP", "TMP", "LANG", "USER", "LOGNAME",
            "SYSTEMROOT", "COMSPEC", "PATHEXT", "WINDIR", "USERPROFILE",
        ]
        var env: [String: String] = [:]
        for (k, v) in ProcessInfo.processInfo.environment {
            let upper = k.uppercased()
            if allowedExact.contains(upper) || upper.hasPrefix("LC_") {
                env[k] = v
            }
        }
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["NO_COLOR"] = "1"
        return env
    }

    private static func findInPATH(_ name: String) -> String? {
        #if os(Windows)
        let sep: Character = ";"
        let exts = ["", ".exe"]
        #else
        let sep: Character = ":"
        let exts = [""]
        #endif
        let rawPath = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
        for dir in rawPath.split(separator: sep) {
            for ext in exts {
                let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent(name + ext).path
                if FileManager.default.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }
}

private final class BoundedDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var data = Data()
    private var overflowed = false

    init(limit: Int) { self.limit = limit }

    var didOverflow: Bool {
        lock.lock(); defer { lock.unlock() }
        return overflowed
    }

    func append(_ chunk: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if data.count + chunk.count > limit {
            overflowed = true
            return false
        }
        data.append(chunk)
        return true
    }

    func get() -> Data {
        lock.lock(); defer { lock.unlock() }
        return data
    }
}
