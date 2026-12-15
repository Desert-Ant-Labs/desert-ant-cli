import Foundation

/// Points core at the CUDA language model library that `install.sh` puts beside the binary on
/// Linux machines with an NVIDIA GPU.
///
/// Core loads `libantcuda_llm.so` at run time from `ANT_CUDA_LLM_LIB`, then `LD_LIBRARY_PATH` and
/// the usual library folders, never from the binary's own folder. This only fills in
/// `ANT_CUDA_LLM_LIB` when it is unset and the file is there, so:
/// - a path the user set, or a library they installed system-wide with `LD_LIBRARY_PATH`, wins;
/// - a core that later searches the binary's folder itself finds the same file;
/// - a library whose ABI a newer core no longer accepts is refused by core, which runs on
///   Vulkan or the CPU as it does with no library at all.
enum CUDALibraryLocation {
    static let fileName = "libantcuda_llm.so"
    static let environmentKey = "ANT_CUDA_LLM_LIB"

    /// The path to hand core, or nil to leave the environment alone.
    static func path(
        environment: [String: String],
        executablePath: String?,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        if let set = environment[environmentKey], !set.isEmpty { return nil }
        if let paths = environment["LD_LIBRARY_PATH"] {
            for dir in paths.split(separator: ":") where fileExists("\(dir)/\(fileName)") {
                return nil
            }
        }
        guard let executablePath, !executablePath.isEmpty else { return nil }
        let dir = URL(fileURLWithPath: executablePath).resolvingSymlinksInPath().deletingLastPathComponent()
        let candidate = dir.appendingPathComponent(fileName).path
        return fileExists(candidate) ? candidate : nil
    }

    /// Run once at startup, before anything loads a language model.
    static func configure() {
        #if os(Linux)
        guard let found = path(
            environment: ProcessInfo.processInfo.environment,
            executablePath: Bundle.main.executablePath
        ) else { return }
        setenv(environmentKey, found, 0)
        #endif
    }
}
