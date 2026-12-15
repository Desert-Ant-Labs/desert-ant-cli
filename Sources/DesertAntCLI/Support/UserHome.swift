import Foundation

/// The home folder for files the CLI writes: $HOME when set, else the account's home.
/// NSHomeDirectory() reads the password database on Linux and ignores $HOME, so a run with
/// HOME pointed elsewhere (a container, a CI job, sudo -E) would write into the account's home.
/// Windows keeps the profile folder: Git Bash sets HOME to a POSIX path such as /c/Users/me.
func userHomeDirectory() -> String {
    #if !os(Windows)
    if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
        return home
    }
    #endif
    return NSHomeDirectory()
}
