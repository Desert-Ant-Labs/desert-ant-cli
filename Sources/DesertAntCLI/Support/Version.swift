import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking  // URLSession lives here on Linux.
#endif

enum Version {
    static let cli = Embedded.version

    static var core: String { Manifest.shared.sdkVersion }

    static var full: String { "\(cli) (desert-ant-core \(core)\(StrideLibrary.version.map { ", ant-stride \($0)" } ?? ""))" }

    static func isNewer(_ candidate: String, than current: String) -> Bool {
        func parts(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "v")).split(separator: ".")
                .map { Int($0) ?? 0 }
        }
        let a = parts(candidate), b = parts(current)
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }
}

enum Release {
    static let repo = "Desert-Ant-Labs/desert-ant-cli"
    static let installScript = "https://raw.githubusercontent.com/\(repo)/main/install.sh"
    static let windowsInstallScript = "https://raw.githubusercontent.com/\(repo)/main/install.ps1"

    /// The latest release's version. The web page's redirect to the tag comes first: the
    /// API allows 60 requests an hour per address, which one office spends quickly.
    static func latest() async -> String? {
        if let tag = await latestFromRedirect() { return tag }
        return await latestFromAPI()
    }

    /// `/releases/latest` redirects to `/releases/tag/v1.2.3`.
    static func tag(fromReleaseURL url: URL?) -> String? {
        guard let url, url.pathComponents.count >= 2,
              url.pathComponents[url.pathComponents.count - 2] == "tag" else { return nil }
        let tag = url.lastPathComponent.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
        return tag.first?.isNumber == true ? tag : nil
    }

    private static func latestFromRedirect() async -> String? {
        guard let url = URL(string: "https://github.com/\(repo)/releases/latest") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.httpMethod = "HEAD"
        request.setValue("desert-ant-cli/\(Version.cli)", forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await URLSession.shared.data(for: request) else { return nil }
        return tag(fromReleaseURL: response.url)
    }

    private static func latestFromAPI() async -> String? {
        guard let url = URL(string: "https://api.github.com/repos/\(repo)/releases/latest") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("desert-ant-cli/\(Version.cli)", forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        return tag.trimmingCharacters(in: CharacterSet(charactersIn: "v"))
    }

    enum Source {
        case homebrew
        case mise
        case scoop
        case script(binDir: String)
        case source

        var updateCommand: String {
            switch self {
            case .homebrew: "brew upgrade desertant"
            case .mise: "mise upgrade ubi:\(Release.repo)"
            case .scoop: "scoop update desertant"
            case .script: "desertant update"
            case .source: "git pull && Tools/install"
            }
        }
    }

    static var installSource: Source {
        guard let exe = Bundle.main.executablePath else { return .source }
        let url = URL(fileURLWithPath: exe).resolvingSymlinksInPath()
        let path = url.path.replacingOccurrences(of: "\\", with: "/")
        if path.contains("/Cellar/") || path.contains("/homebrew/") || path.contains("/linuxbrew/") {
            return .homebrew
        }
        if path.contains("/mise/") { return .mise }
        // Resolving can turn Scoop's `current` junction into the version folder.
        if isScoop(path) || isScoop(exe.replacingOccurrences(of: "\\", with: "/")) { return .scoop }
        if path.contains("/.build/") { return .source }
        #if os(Windows)
        // install.ps1 puts the binary, da.exe, and the DLLs in one folder on PATH.
        return .script(binDir: url.deletingLastPathComponent().path)
        #else
        let bin = ProcessInfo.processInfo.environment["DESERTANT_BIN"]
            ?? (userHomeDirectory() as NSString).appendingPathComponent(".local/bin")
        return .script(binDir: bin)
        #endif
    }

    /// Scoop runs `desertant.exe` from `<root>/apps/desertant/current/` through a shim, where
    /// `current` is a junction to the version folder; the root moves with `SCOOP`. Every version
    /// folder also holds Scoop's `install.json` and `manifest.json`, which covers any root.
    static func isScoop(_ path: String, fileManager: FileManager = .default) -> Bool {
        let lower = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        guard lower.hasSuffix(".exe") else { return false }
        if lower.contains("/scoop/apps/") || lower.contains("/apps/desertant/current/") { return true }
        let dir = (path as NSString).deletingLastPathComponent
        return ["install.json", "manifest.json"].allSatisfy {
            fileManager.fileExists(atPath: (dir as NSString).appendingPathComponent($0))
        }
    }
}
