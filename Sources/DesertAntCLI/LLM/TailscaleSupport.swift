import Foundation

struct TailscaleNode: Equatable, Sendable {
    let ipv4: String
    let dnsName: String?
    let hostName: String?

    var preferredHost: String {
        dnsName ?? ipv4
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
        }
        let BackendState: String?
        let TailscaleIPs: [String]?
        let `Self`: SelfNode?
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
        return TailscaleNode(ipv4: ipv4, dnsName: dns, hostName: host)
    }

    static func detect() throws -> (binary: String, node: TailscaleNode) {
        guard let bin = findBinary() else {
            throw RunError("Tailscale CLI was not found. Install Tailscale from https://tailscale.com and run `tailscale up`.")
        }
        let result = runProcess(bin, arguments: ["status", "--json"])
        guard result.exitCode == 0, !result.stdout.isEmpty else {
            let detail = String(data: result.stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let suffix = detail.isEmpty ? "" : " (\(detail))"
            throw RunError("Could not read Tailscale status\(suffix). Make sure Tailscale is running.")
        }
        let node = try parseStatusJSON(result.stdout)
        return (bin, node)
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
    static func runProcess(_ path: String, arguments: [String]) -> (exitCode: Int32, stdout: Data, stderr: Data) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do {
            try proc.run()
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
            return (proc.terminationStatus, outData, errBox.data)
        } catch {
            return (-1, Data(), Data("\(error)".utf8))
        }
    }
}
