import Foundation

enum Invocation {
    static let name: String = {
        let raw = CommandLine.arguments.first.map { URL(fileURLWithPath: $0).lastPathComponent.lowercased() } ?? "desertant"
        return (raw == "da" || raw == "da.exe") ? "da" : "desertant"
    }()
}
