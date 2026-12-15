import Foundation

/// Another tool's JSON settings file that desertant adds one entry to.
enum JSONConfigFile {
    /// The file's top-level object, or an empty one when the file is missing or empty.
    /// Throws when the file holds anything else, so a write never replaces settings it
    /// could not read, such as a file another program is halfway through saving.
    static func loadObject(at path: String) throws -> [String: Any] {
        guard let data = FileManager.default.contents(atPath: path) else { return [:] }
        if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [:]
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RunError("\(path) is not a JSON object, so desertant left it unchanged. Fix the file and run the command again.")
        }
        return obj
    }
}
