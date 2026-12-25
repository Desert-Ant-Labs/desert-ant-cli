import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif os(Windows)
import WinSDK
#endif

/// The server a chat starts for itself when none is running, so that the model has the same tools and
/// checks with and without `da serve`. Nothing else finds it, and it stops when the chat ends.
final class PrivateServer: @unchecked Sendable {
    static let environmentKey = "DESERTANT_CHAT_SERVER"

    /// True inside the server that a chat started.
    static var isCurrentProcess: Bool { ProcessInfo.processInfo.environment[environmentKey] == "1" }

    private var arguments: [String]
    private let lock = NSLock()
    private var process: Process?
    /// The server reads this pipe and stops when it closes, also when the chat crashes.
    private var lifeline: Pipe?
    private var isReady = false
    private var isStopped = false
    /// A model that doesn't fit in memory would otherwise start over forever.
    private var restartsLeft = 5

    private init(arguments: [String]) { self.arguments = arguments }

    /// Only chats that work in a folder with Ant Stride need it. Diffusion models don't run behind a server here.
    static func isNeeded(for req: LLMRun.Request, useHarness: Bool = HarnessEngine.isHarnessEnabled) -> Bool {
        guard useHarness, req.conversational, !req.inProcess, req.connectedServer == nil, req.workspace != nil, req.modelPath == nil,
              let query = req.modelQuery, let entry = LLMCatalog.resolve(LLMCatalog.parseModelSpec(query).query) else { return false }
        return !entry.isDiffusion && Bundle.main.executablePath != nil
    }

    static func arguments(for req: LLMRun.Request, port: UInt16) -> [String] {
        var args = ["serve", req.modelQuery ?? "", "--host", "127.0.0.1", "--port", String(port), "--no-ui", "--no-open", "--no-dir", "--quiet"]
        args += ["--backend", req.backend.rawValue]
        if let edition = req.editionPreference { args += ["--edition", edition.rawValue] }
        if let context = req.context { args += ["--context", context.wireString] }
        if let dir = req.modelDir { args += ["--model-dir", dir] }
        if req.noSpec { args.append("--no-spec") }
        if !req.checkHardware { args.append("--no-hardware-check") }
        return args
    }

    /// Nil when the server can't start. The chat then loads the model itself, and reports what is wrong with it.
    static func start(for req: LLMRun.Request) async -> (server: PrivateServer, live: ServeDiscovery.LiveServer)? {
        guard let port = try? freePort() else { return nil }
        let server = PrivateServer(arguments: arguments(for: req, port: port))
        guard server.launch() else { return nil }
        let url = "http://127.0.0.1:\(port)"
        guard let health = await ServeDiscovery.waitForServer(
            baseURL: url,
            maxWaitSeconds: 1_800,
            pollIntervalMs: 50,
            isCancelled: { !server.isRunning },
            // Another program can take the port while the model loads.
            probe: { await ServeDiscovery.probeHealth(baseURL: $0, timeout: 0.8, requireDesertAntHeader: true) }
        ) else {
            server.stop()
            return nil
        }
        // From here on a crash restarts the server, so look once more after that is on.
        server.lock.withLock { server.isReady = true }
        guard server.isRunning else {
            server.stop()
            return nil
        }
        return (server, ServeDiscovery.makeLiveServer(url: url, displayURL: "", health: health, pid: server.processIdentifier))
    }

    private var processIdentifier: Int? { lock.withLock { process.map { Int($0.processIdentifier) } } }

    private func launch() -> Bool {
        let process = Process(), lifeline = Pipe()
        // A command that the chat runs must not inherit this end, or the server outlives the chat.
        #if os(Windows)
        _ = SetHandleInformation(lifeline.fileHandleForWriting._handle, DWORD(HANDLE_FLAG_INHERIT), 0)
        #else
        _ = fcntl(lifeline.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        #endif
        process.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? "")
        process.arguments = lock.withLock { arguments }
        process.environment = ProcessInfo.processInfo.environment.merging([Self.environmentKey: "1"]) { $1 }
        process.standardInput = lifeline
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [weak self] _ in self?.restart() }
        return lock.withLock {
            guard !isStopped, (try? process.run()) != nil else { return false }
            (self.process, self.lifeline) = (process, lifeline)
            return true
        }
    }

    /// Starts a server that crashed again on its own port. The chat waits for it as for any server that is away.
    private func restart() {
        let delay: Double? = lock.withLock {
            guard isReady, !isStopped, restartsLeft > 0 else { return nil }
            restartsLeft -= 1
            return Double(4 - restartsLeft)
        }
        guard let delay else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { _ = self.launch() }
    }

    /// True after the server stopped or exhausted all automatic restarts, so reconnect loops fail fast.
    var isPermanentlyStopped: Bool {
        lock.withLock { isStopped || (isReady && restartsLeft == 0 && !(process?.isRunning ?? false)) }
    }

    private static func freePort() throws -> UInt16 {
        try ServeSocket.startup()
        let fd = try ServeSocket.openListening(host: "127.0.0.1", port: 0)
        defer { ServeSocket.close(fd) }
        var address = sockaddr_in()
        #if os(Windows)
        var size = Int32(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: SOCKADDR.self, capacity: 1) { WinSDK.getsockname(fd, $0, &size) }
        }
        #else
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
        }
        #endif
        guard result == 0 else { throw RunError("Could not find a free local port.") }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Runs in the server. Ctrl+C in the terminal stops a reply, and the server has to survive that.
    static func stopWithChat() {
        #if os(Windows)
        // Without a handler, this makes the process ignore Ctrl+C.
        _ = SetConsoleCtrlHandler(nil, true)
        Thread.detachNewThread {
            let input = GetStdHandle(STD_INPUT_HANDLE)
            var byte: UInt8 = 0, count: DWORD = 0
            while ReadFile(input, &byte, 1, &count, nil), count > 0 {}
            ExitProcess(0)
        }
        #else
        setpgid(0, 0)
        Thread.detachNewThread {
            var byte: UInt8 = 0
            while true {
                let count = read(STDIN_FILENO, &byte, 1)
                if count == 0 || (count < 0 && errno != EINTR) { _exit(0) }
            }
        }
        #endif
    }

    private var isRunning: Bool { lock.withLock { process?.isRunning == true } }

    /// For a restart after `/context`.
    func setContext(_ context: LLMContextOption) {
        lock.withLock {
            if let flag = arguments.firstIndex(of: "--context") { arguments.removeSubrange(flag...flag + 1) }
            arguments += ["--context", context.wireString]
        }
    }

    /// Waits until the model is out of memory.
    func stopAndWait() async {
        stop()
        for _ in 0..<100 where isRunning { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func stop() {
        lock.withLock {
            isStopped = true
            try? lifeline?.fileHandleForWriting.close()
            lifeline = nil
        }
    }
}
