#if os(Windows)
extension String {
    /// This path for a direct Windows call. Those stop at 260 characters unless the path starts with `\\?\`, which
    /// needs a drive letter and backslashes.
    var widePath: [UInt16] {
        let isAbsolute = dropFirst().first == ":"
        guard utf16.count >= 240, isAbsolute else { return Array(utf16) + [0] }
        return Array((#"\\?\"# + replacing("/", with: #"\"#)).utf16) + [0]
    }
}
#endif
