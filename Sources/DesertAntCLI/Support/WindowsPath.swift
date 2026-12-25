#if os(Windows)
import WinSDK

extension String {
    /// This path for a direct Windows call. Those stop at 260 characters unless the path starts with `\\?\`
    /// (or `\\?\UNC\` for UNC paths), which requires a normalized absolute path with backslashes.
    var widePath: [UInt16] {
        let backslash = replacing("/", with: #"\"#)
        guard backslash.utf16.count >= 240, !backslash.hasPrefix(#"\\?\"#) else {
            return Array(utf16) + [0]
        }
        let isUNC = backslash.hasPrefix(#"\\"#)
        let isDriveAbsolute: Bool = {
            guard backslash.count >= 3 else { return false }
            let first = backslash[backslash.startIndex]
            let second = backslash[backslash.index(after: backslash.startIndex)]
            let third = backslash[backslash.index(backslash.startIndex, offsetBy: 2)]
            return first.isASCII && first.isLetter && second == ":" && third == "\\"
        }()
        guard isDriveAbsolute || isUNC else { return Array(utf16) + [0] }
        let components = backslash.split(separator: "\\")
        guard !components.contains(".") && !components.contains("..") else { return Array(utf16) + [0] }
        let prefixed = isUNC ? (#"\\?\UNC\"# + backslash.dropFirst(2)) : (#"\\?\"# + backslash)
        return Array(prefixed.utf16) + [0]
    }
}
#endif
