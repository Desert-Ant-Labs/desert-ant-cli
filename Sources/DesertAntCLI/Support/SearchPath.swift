import Foundation

enum SearchPath {
    static var current: String { variable("PATH") ?? "" }

    static func find(_ name: String, in path: String = current) -> String? {
        let fm = FileManager.default
        #if os(Windows)
        // A name with a PATHEXT extension runs, as cmd.exe decides it. npm installs npm.cmd beside
        // npm, a Unix script, so a name without an extension never matches as it is.
        let extensions = (variable("PATHEXT") ?? ".COM;.EXE;.BAT;.CMD").split(separator: ";").map { String($0).lowercased() }
        let suffixes = extensions.contains(where: name.lowercased().hasSuffix) ? [""] : extensions
        let runs: (String) -> Bool = { candidate in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: candidate, isDirectory: &isDir) && !isDir.boolValue
        }
        let separator: Character = ";"
        #else
        let suffixes = [""]
        let runs: (String) -> Bool = { candidate in
            var isDir: ObjCBool = false
            return fm.fileExists(atPath: candidate, isDirectory: &isDir) && !isDir.boolValue && fm.isExecutableFile(atPath: candidate)
        }
        let separator: Character = ":"
        #endif
        return path.split(separator: separator).lazy
            .flatMap { dir in suffixes.lazy.map { (String(dir) as NSString).appendingPathComponent(name + $0) } }
            .first(where: runs)
    }

    private static func variable(_ name: String) -> String? {
        let env = ProcessInfo.processInfo.environment
        #if os(Windows)
        // Windows spells it Path, and treats the name without regard to case.
        return env.first { $0.key.uppercased() == name }?.value
        #else
        return env[name]
        #endif
    }
}
