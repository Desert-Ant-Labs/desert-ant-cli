import Foundation

/// The home folder for files the CLI writes: $HOME when set, else the account's home.
/// NSHomeDirectory() reads the password database on Linux and ignores $HOME, so a run with
/// HOME pointed elsewhere (a container, a CI job, sudo -E) still wrote into the account's home.
func userHomeDirectory() -> String {
    if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
        return home
    }
    return NSHomeDirectory()
}
