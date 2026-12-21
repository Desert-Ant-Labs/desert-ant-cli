import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// Thrown when an active model weight download is cancelled (for example via SIGTERM).
struct DownloadCancelledError: Error, CustomStringConvertible, Equatable {
    let model: String

    var description: String {
        "Download of \(model) was cancelled."
    }
}

/// Persistent download progress state files written atomically to
/// `~/.cache/desert-ant/downloads/<id>-<edition>.json` (or `<DESERTANT_CACHE>/downloads`)
/// so external tools such as Swarm can monitor downloads across SSH sessions and restarts.
enum DownloadState {
    enum Status: String, Codable, Equatable, Sendable {
        case downloading
        case verifying
        case done
        case failed
        case cancelled
    }

    struct Record: Codable, Equatable, Sendable {
        let model: String
        let edition: String
        let displayName: String
        var state: Status
        var completedBytes: Int64
        var totalBytes: Int64
        let pid: Int
        let startedAt: String
        var updatedAt: String
        var error: String?
    }

    /// Resolves the Desert Ant CLI runtime cache directory (`DESERTANT_CACHE` when set,
    /// otherwise `~/.cache/desert-ant`). Both `sessions` and `downloads` live under here.
    static func cliCacheBaseDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let raw = env["DESERTANT_CACHE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let expanded = WorkspaceConfig.expandPath(raw)
            var path = URL(fileURLWithPath: expanded).standardizedFileURL.path
            while path.count > 1 && (path.hasSuffix("/") || path.hasSuffix("\\")) {
                path.removeLast()
            }
            if !path.isEmpty { return path }
        }
        return (userHomeDirectory() as NSString).appendingPathComponent(".cache/desert-ant")
    }

    /// Directory where per-model download state JSON files are written, right beside `sessions`.
    static func defaultDirectory(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        (cliCacheBaseDirectory(env: env) as NSString).appendingPathComponent("downloads")
    }

    /// Normalizes edition strings to `"silver"` or `"standard"`.
    static func editionSlug(_ edition: LLMEditionPreference) -> String {
        edition.rawValue
    }

    static func filePath(
        model: String,
        edition: String,
        directory: String = defaultDirectory()
    ) -> String {
        let cleanModel = DownloadLock.sanitizeKey(model)
        let cleanEdition = DownloadLock.sanitizeKey(edition.lowercased())
        return (directory as NSString).appendingPathComponent("\(cleanModel)-\(cleanEdition).json")
    }

    static func formatISO8601(_ date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    static func parseISO8601(_ string: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = plain.date(from: string) { return d }
        let frac = ISO8601DateFormatter()
        frac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return frac.date(from: string)
    }

    static func read(
        model: String,
        edition: String,
        directory: String = defaultDirectory()
    ) -> Record? {
        let path = filePath(model: model, edition: edition, directory: directory)
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    @discardableResult
    static func write(
        _ record: Record,
        directory: String = defaultDirectory()
    ) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var data = try enc.encode(record)
            data.append(0x0A)
            let path = filePath(model: record.model, edition: record.edition, directory: directory)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Returns true if a process with `pid` currently exists on this machine.
    static func isProcessAlive(_ pid: Int) -> Bool {
        guard pid > 0 else { return false }
        #if os(Windows)
        guard let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid)) else {
            return false
        }
        defer { CloseHandle(handle) }
        var code: DWORD = 0
        guard GetExitCodeProcess(handle, &code) else { return false }
        return code == 259 // STILL_ACTIVE
        #elseif canImport(Darwin) || canImport(Glibc)
        if kill(pid_t(pid), 0) == 0 { return true }
        return errno == EPERM
        #else
        return false
        #endif
    }

    /// Returns a live download record when another running process is currently downloading
    /// this model + edition (ignoring stale records whose PID has exited).
    static func activeExternalDownload(
        model: String,
        edition: String,
        directory: String = defaultDirectory()
    ) -> Record? {
        guard let rec = read(model: model, edition: edition, directory: directory) else { return nil }
        guard rec.state == .downloading || rec.state == .verifying else { return nil }
        guard isProcessAlive(rec.pid) else { return nil }
        return rec
    }

    /// Thread-safe progress tracker for a single download. Throttles periodic progress writes
    /// to at most once every `throttleInterval` (default 500 ms), and writes state transitions
    /// immediately and atomically.
    final class Tracker: @unchecked Sendable {
        let model: String
        let edition: String
        let displayName: String
        let directory: String
        let pid: Int
        let throttleInterval: TimeInterval
        private let nowProvider: @Sendable () -> Date

        private let lock = NSLock()
        private let ioLock = NSLock()
        private let startedAt: String
        private var state: Status = .downloading
        private var completedBytes: Int64 = 0
        private var totalBytes: Int64
        private var error: String? = nil
        private var lastWriteAt: Date? = nil
        private var writeSeq: UInt64 = 0
        private var lastPersistedSeq: UInt64 = 0
        private var isTerminal = false
        private var onCancelHook: (@Sendable () -> Void)? = nil

        init(
            model: String,
            edition: String,
            displayName: String,
            totalBytes: Int64 = 0,
            directory: String = DownloadState.defaultDirectory(),
            pid: Int = Int(ProcessInfo.processInfo.processIdentifier),
            throttleInterval: TimeInterval = 0.5,
            nowProvider: @escaping @Sendable () -> Date = { Date() }
        ) {
            self.model = model
            self.edition = edition.lowercased()
            self.displayName = displayName
            self.totalBytes = max(0, totalBytes)
            self.directory = directory
            self.pid = pid
            self.throttleInterval = max(0, throttleInterval)
            self.nowProvider = nowProvider
            self.startedAt = DownloadState.formatISO8601(nowProvider())
        }

        var currentRecord: Record {
            lock.withLock { makeRecordLocked(at: nowProvider()) }
        }

        var isCancelled: Bool {
            lock.withLock { state == .cancelled }
        }

        func setCancelHook(_ hook: (@Sendable () -> Void)?) {
            lock.withLock { onCancelHook = hook }
        }

        private func persistIfLatest(_ record: Record, seq: UInt64) {
            ioLock.lock()
            defer { ioLock.unlock() }
            guard seq > lastPersistedSeq else { return }
            lastPersistedSeq = seq
            DownloadState.write(record, directory: directory)
        }

        func start() {
            let pending: (Record, UInt64)? = lock.withLock {
                guard !isTerminal else { return nil }
                let now = nowProvider()
                state = .downloading
                lastWriteAt = now
                writeSeq += 1
                return (makeRecordLocked(at: now), writeSeq)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
        }

        func update(completedBytes completed: Int64, totalBytes total: Int64) {
            let pending: (Record, UInt64)? = lock.withLock {
                guard !isTerminal else { return nil }
                completedBytes = max(0, completed)
                if total > 0 {
                    totalBytes = total
                }
                let now = nowProvider()
                let transitionedToVerifying: Bool
                if totalBytes > 0 && completedBytes >= totalBytes && state == .downloading {
                    state = .verifying
                    transitionedToVerifying = true
                } else {
                    transitionedToVerifying = false
                }
                if !transitionedToVerifying, let prev = lastWriteAt, now.timeIntervalSince(prev) < throttleInterval {
                    return nil
                }
                lastWriteAt = now
                writeSeq += 1
                return (makeRecordLocked(at: now), writeSeq)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
        }

        func markVerifying() {
            let pending: (Record, UInt64)? = lock.withLock {
                guard !isTerminal, state != .verifying else { return nil }
                let now = nowProvider()
                state = .verifying
                lastWriteAt = now
                writeSeq += 1
                return (makeRecordLocked(at: now), writeSeq)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
        }

        func finishDone(finalBytes: Int64 = 0) {
            let pending: (Record, UInt64)? = lock.withLock {
                guard !isTerminal else { return nil }
                isTerminal = true
                let now = nowProvider()
                state = .done
                if finalBytes > 0 {
                    totalBytes = max(totalBytes, finalBytes)
                    completedBytes = max(completedBytes, totalBytes)
                } else if totalBytes > 0 {
                    completedBytes = max(completedBytes, totalBytes)
                }
                error = nil
                lastWriteAt = now
                onCancelHook = nil
                writeSeq += 1
                return (makeRecordLocked(at: now), writeSeq)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
        }

        func finishFailed(_ message: String) {
            let pending: (Record, UInt64)? = lock.withLock {
                guard !isTerminal else { return nil }
                isTerminal = true
                let now = nowProvider()
                state = .failed
                error = message
                lastWriteAt = now
                onCancelHook = nil
                writeSeq += 1
                return (makeRecordLocked(at: now), writeSeq)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
        }

        func finishCancelled() {
            let (pending, hook): ((Record, UInt64)?, (@Sendable () -> Void)?) = lock.withLock {
                guard !isTerminal else { return (nil, nil) }
                isTerminal = true
                let now = nowProvider()
                state = .cancelled
                error = nil
                lastWriteAt = now
                let h = onCancelHook
                onCancelHook = nil
                writeSeq += 1
                return ((makeRecordLocked(at: now), writeSeq), h)
            }
            if let (rec, seq) = pending { persistIfLatest(rec, seq: seq) }
            hook?()
        }

        private func makeRecordLocked(at date: Date) -> Record {
            Record(
                model: model,
                edition: edition,
                displayName: displayName,
                state: state,
                completedBytes: completedBytes,
                totalBytes: totalBytes,
                pid: pid,
                startedAt: startedAt,
                updatedAt: DownloadState.formatISO8601(date),
                error: error
            )
        }
    }

    /// Process-wide registry of in-flight downloads so SIGTERM cancels them cleanly
    /// and writes `"state": "cancelled"` before exit.
    final class ActiveRegistry: @unchecked Sendable {
        static let shared = ActiveRegistry()

        private let lock = NSLock()
        private var trackers: [ObjectIdentifier: Tracker] = [:]
        private var externalSignalOwner = false
        #if !os(Windows)
        private var sigTermSource: DispatchSourceSignal?
        #endif

        /// Called by long-running hosts (`da serve`) that manage their own SIGTERM loop
        /// and explicitly call `cancelAll()` on shutdown.
        func setExternalSignalOwner(_ owned: Bool) {
            lock.withLock {
                externalSignalOwner = owned
                #if !os(Windows)
                if owned, let src = sigTermSource {
                    sigTermSource = nil
                    src.cancel()
                }
                #endif
            }
        }

        func register(_ tracker: Tracker) {
            lock.withLock {
                trackers[ObjectIdentifier(tracker)] = tracker
                #if !os(Windows)
                if !externalSignalOwner && sigTermSource == nil {
                    signal(SIGTERM, SIG_IGN)
                    let src = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global(qos: .userInteractive))
                    src.setEventHandler { [weak self] in
                        self?.handleStandaloneSIGTERM()
                    }
                    sigTermSource = src
                    src.resume()
                }
                #endif
            }
        }

        func unregister(_ tracker: Tracker) {
            lock.withLock {
                trackers.removeValue(forKey: ObjectIdentifier(tracker))
                #if !os(Windows)
                if trackers.isEmpty, let src = sigTermSource {
                    sigTermSource = nil
                    src.cancel()
                    if !externalSignalOwner {
                        signal(SIGTERM, SIG_DFL)
                    }
                }
                #endif
            }
        }

        /// Marks every in-flight download as cancelled (writing its JSON state file immediately)
        /// and triggers its cancellation hook.
        func cancelAll() {
            let active: [Tracker] = lock.withLock { Array(trackers.values) }
            for tracker in active {
                tracker.finishCancelled()
            }
        }

        #if !os(Windows)
        private func handleStandaloneSIGTERM() {
            cancelAll()
            // Give the cancelled async task a brief window to unwind and release locks;
            // exit with standard 128 + SIGTERM (143) if network I/O is slow to unwind.
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.5) {
                Foundation.exit(143)
            }
        }
        #endif
    }

    /// Runs an async download operation tied to `tracker` so SIGTERM writes `"cancelled"`
    /// immediately and cancels the underlying async task cleanly.
    static func runTracked<T: Sendable>(
        tracker: Tracker,
        operation: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let task = Task {
            try await operation()
        }
        tracker.setCancelHook {
            task.cancel()
        }
        ActiveRegistry.shared.register(tracker)
        defer {
            tracker.setCancelHook(nil)
            ActiveRegistry.shared.unregister(tracker)
        }
        return try await withTaskCancellationHandler {
            do {
                let value = try await task.value
                if tracker.isCancelled {
                    throw DownloadCancelledError(model: tracker.displayName)
                }
                return value
            } catch is CancellationError {
                tracker.finishCancelled()
                throw DownloadCancelledError(model: tracker.displayName)
            } catch {
                if tracker.isCancelled {
                    throw DownloadCancelledError(model: tracker.displayName)
                }
                throw error
            }
        } onCancel: {
            tracker.finishCancelled()
            task.cancel()
        }
    }
}
