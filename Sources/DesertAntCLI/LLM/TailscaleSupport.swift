import Foundation

struct TailscaleNode: Equatable, Sendable {
    let ipv4: String
    let dnsName: String?
    let hostName: String?
    let ownerLogin: String?

    init(ipv4: String, dnsName: String?, hostName: String?, ownerLogin: String? = nil) {
        self.ipv4 = ipv4
        self.dnsName = dnsName
        self.hostName = hostName
        self.ownerLogin = ownerLogin
    }

    var preferredHost: String {
        dnsName ?? ipv4
    }

    var preferredExposure: ServeExposureChoice {
        (dnsName?.isEmpty == false) ? .tailscaleHTTPS : .tailscaleHTTP
    }

    var preferredAccessLabel: String {
        if let dns = dnsName, !dns.isEmpty {
            return "https://\(dns)"
        }
        return "http://\(ipv4)"
    }
}

enum ServeExposureChoice: Equatable, Sendable {
    case localOnly
    case tailscaleHTTPS
    case tailscaleHTTP

    var isTailscale: Bool {
        self != .localOnly
    }

    var cliFlag: String? {
        switch self {
        case .localOnly: return nil
        case .tailscaleHTTPS: return "--tailscale-https"
        case .tailscaleHTTP: return "--tailscale"
        }
    }
}

/// Non-blocking handle for an early Tailscale availability check.
/// Start it before interactive menus so `tailscale status --json` finishes while the user reads.
final class TailscaleProbe: @unchecked Sendable {
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var node: TailscaleNode?

    init(resolved: TailscaleNode?) {
        self.node = resolved
    }

    init(detector: @escaping @Sendable () -> TailscaleNode?) {
        group.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let detected = detector()
            guard let self else { return }
            self.lock.lock()
            self.node = detected
            self.lock.unlock()
            self.group.leave()
        }
    }

    /// Returns the detected node if the background probe finished within `maxWaitSeconds`, or `nil` otherwise.
    func result(maxWaitSeconds: Double = 0.15) -> TailscaleNode? {
        let clamped = max(0, maxWaitSeconds)
        guard group.wait(timeout: .now() + clamped) == .success else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return node
    }
}

final class TailscaleHTTPSProxy: @unchecked Sendable {
    let binaryPath: String
    let httpsPort: UInt16
    let publicURL: String
    private let lock = NSLock()
    private var active = true

    init(binaryPath: String, httpsPort: UInt16, publicURL: String) {
        self.binaryPath = binaryPath
        self.httpsPort = httpsPort
        self.publicURL = publicURL
    }

    func stop() {
        lock.lock()
        guard active else {
            lock.unlock()
            return
        }
        active = false
        lock.unlock()
        _ = TailscaleSupport.runProcess(
            binaryPath,
            arguments: ["serve", "--https=\(httpsPort)", "off"]
        )
    }

    deinit {
        stop()
    }
}

enum TailscaleSupport {
    private struct StatusPayload: Decodable {
        struct SelfNode: Decodable {
            let HostName: String?
            let DNSName: String?
            let TailscaleIPs: [String]?
            let UserID: Int64?
        }
        struct UserProfile: Decodable {
            let LoginName: String?
        }
        let BackendState: String?
        let TailscaleIPs: [String]?
        let `Self`: SelfNode?
        let User: [String: UserProfile]?
    }

    static func findBinary() -> String? {
        if let onPath = SearchPath.find("tailscale") {
            return onPath
        }
        let candidates = [
            "/usr/local/bin/tailscale",
            "/opt/homebrew/bin/tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/usr/bin/tailscale",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func parseStatusJSON(_ data: Data) throws -> TailscaleNode {
        let decoded: StatusPayload
        do {
            decoded = try JSONDecoder().decode(StatusPayload.self, from: data)
        } catch {
            throw RunError("Could not parse `tailscale status --json`: \(error.localizedDescription).")
        }
        if let state = decoded.BackendState, state.lowercased() != "running" {
            throw RunError("Tailscale is not connected (state: \(state)). Run `tailscale up` and retry.")
        }
        let ips = (decoded.TailscaleIPs ?? []) + (decoded.`Self`?.TailscaleIPs ?? [])
        guard let ipv4 = ips.first(where: { !$0.contains(":") && $0.contains(".") }) else {
            throw RunError("Tailscale is running but no IPv4 tailnet address was found. Run `tailscale up` and retry.")
        }
        let rawDNS = decoded.`Self`?.DNSName?.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let dns = (rawDNS?.isEmpty ?? true) ? nil : rawDNS
        let host = decoded.`Self`?.HostName
        let ownerLogin: String? = {
            guard let uid = decoded.`Self`?.UserID,
                  let raw = decoded.User?[String(uid)]?.LoginName?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased(),
                  !raw.isEmpty else {
                return nil
            }
            return raw
        }()
        return TailscaleNode(ipv4: ipv4, dnsName: dns, hostName: host, ownerLogin: ownerLogin)
    }

    static func detect(timeoutSeconds: Double? = nil) throws -> (binary: String, node: TailscaleNode) {
        guard let bin = findBinary() else {
            throw RunError("Tailscale CLI was not found. Install Tailscale from https://tailscale.com and run `tailscale up`.")
        }
        let result = runProcess(bin, arguments: ["status", "--json"], timeoutSeconds: timeoutSeconds)
        guard result.exitCode == 0, !result.stdout.isEmpty else {
            let detail = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            throw RunError("Could not read Tailscale status\(suffix). Make sure Tailscale is running.")
        }
        let node = try parseStatusJSON(result.stdout)
        return (bin, node)
    }

    /// Starts an asynchronous Tailscale check that never blocks startup.
    /// Returns an immediately resolved `nil` probe when the `tailscale` binary is absent.
    static func startBackgroundProbe(timeoutSeconds: Double = 2.0) -> TailscaleProbe {
        guard let bin = findBinary() else {
            return TailscaleProbe(resolved: nil)
        }
        return TailscaleProbe {
            let result = runProcess(bin, arguments: ["status", "--json"], timeoutSeconds: timeoutSeconds)
            guard result.exitCode == 0, !result.stdout.isEmpty else { return nil }
            return try? parseStatusJSON(result.stdout)
        }
    }

    static func isSSHSession(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["SSH_CONNECTION"] != nil
            || environment["SSH_TTY"] != nil
            || environment["SSH_CLIENT"] != nil
    }

    static func exposureChoices(
        for node: TailscaleNode,
        isSSH: Bool
    ) -> (choices: [PromptChoice<ServeExposureChoice>], defaultIndex: Int) {
        let tailnetChoice = PromptChoice(
            value: node.preferredExposure,
            title: "Tailnet",
            subtitle: "\(node.preferredAccessLabel) · no login"
        )
        let localChoice = PromptChoice(
            value: ServeExposureChoice.localOnly,
            title: "Local",
            subtitle: "127.0.0.1"
        )
        let choices = isSSH ? [tailnetChoice, localChoice] : [localChoice, tailnetChoice]
        return (choices, 0)
    }

    /// Asks whether to expose Web Chat over Tailscale when a connected node was detected.
    /// Returns `.localOnly` without prompting if Tailscale is unavailable or exposure is already configured.
    /// Returns `nil` only if the user cancels the prompt.
    static func promptInteractiveExposure(
        probe: TailscaleProbe,
        alreadyConfigured: Bool,
        isSSH: Bool = isSSHSession(),
        palette: Palette
    ) -> ServeExposureChoice? {
        switch promptInteractiveExposureStep(
            probe: probe,
            alreadyConfigured: alreadyConfigured,
            isSSH: isSSH,
            allowBack: false,
            palette: palette
        ) {
        case .selected(let choice): return choice
        case .back, .cancelled: return nil
        }
    }

    static func promptInteractiveExposureStep(
        probe: TailscaleProbe,
        alreadyConfigured: Bool,
        isSSH: Bool = isSSHSession(),
        allowBack: Bool = false,
        palette: Palette
    ) -> PromptOutcome<ServeExposureChoice> {
        guard !alreadyConfigured, let node = probe.result() else {
            return .selected(.localOnly)
        }
        Terminal.writeError("\n")
        let plan = exposureChoices(for: node, isSSH: isSSH)
        let outcome = TerminalPrompt.chooseStep(
            "Serve Web Chat on:",
            choices: plan.choices,
            defaultIndex: plan.defaultIndex,
            allowBack: allowBack,
            palette: palette
        )
        if case .back = outcome {
            // Erase the leading blank line emitted before this prompt.
            TerminalPrompt.erasePreviousSummary(lines: 1)
        }
        return outcome
    }

    static func startHTTPSProxy(
        binary: String,
        node: TailscaleNode,
        localPort: UInt16
    ) throws -> TailscaleHTTPSProxy {
        guard let dns = node.dnsName, !dns.isEmpty else {
            throw RunError("Tailscale MagicDNS is required for --tailscale-https. Use --tailscale for direct tailnet HTTP, or enable MagicDNS in the Tailscale admin console.")
        }
        let res = runProcess(
            binary,
            arguments: ["serve", "--bg", "--https=\(localPort)", "http://127.0.0.1:\(localPort)"]
        )
        guard res.exitCode == 0 else {
            let err = String(data: res.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown error"
            throw RunError("Could not start `tailscale serve` HTTPS proxy: \(err)")
        }
        return TailscaleHTTPSProxy(
            binaryPath: binary,
            httpsPort: localPort,
            publicURL: "https://\(dns):\(localPort)"
        )
    }

    @discardableResult
    static func runProcess(
        _ path: String,
        arguments: [String],
        timeoutSeconds: Double? = nil
    ) -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
            let stateLock = NSLock()
            var finished = false
            var timer: DispatchWorkItem?
            if let timeoutSeconds, timeoutSeconds > 0 {
                let item = DispatchWorkItem {
                    stateLock.lock()
                    let shouldTerminate = !finished && proc.isRunning
                    stateLock.unlock()
                    if shouldTerminate {
                        proc.terminate()
                    }
                }
                timer = item
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: item)
            }
            final class Box: @unchecked Sendable { var data = Data() }
            let errBox = Box()
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .utility).async {
                errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
                group.leave()
            }
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.wait()
            proc.waitUntilExit()
            stateLock.lock()
            finished = true
            stateLock.unlock()
            timer?.cancel()
            return (proc.terminationStatus, outData, errBox.data)
        } catch {
            return (-1, Data(), Data("\(error)".utf8))
        }
    }
}
