import Foundation

enum LLMFileAttachments {
    struct LoadedFile: Equatable {
        let displayPath: String
        let content: String
        let byteCount: Int
        let truncated: Bool
    }

    /// Cap each attached file at 128KB (~32K tokens) so a giant file cannot stall prefill.
    static let maxBytesPerFile = 131_072

    static func load(paths: [String], maxBytes: Int = maxBytesPerFile) throws -> [LoadedFile] {
        var results: [LoadedFile] = []
        let fm = FileManager.default
        for raw in paths {
            let expanded = WorkspaceConfig.expandPath(raw)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else {
                throw RunError("Attached file not found: \(raw)")
            }
            if isDir.boolValue {
                throw RunError("\(raw) is a directory. Pass a specific file path with -f <file>.")
            }
            let url = URL(fileURLWithPath: expanded)
            let totalBytes = (try? (fm.attributesOfItem(atPath: expanded)[.size] as? NSNumber)?.intValue)
            let rawChunk: Data
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                rawChunk = (try handle.read(upToCount: maxBytes + 1)) ?? Data()
            } catch {
                throw RunError("Could not read \(raw): \(error.localizedDescription)")
            }
            let truncated = rawChunk.count > maxBytes
            let slice = truncated ? WorkspaceScope.trimIncompleteUTF8Tail(rawChunk.prefix(maxBytes)) : rawChunk
            guard let text = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .isoLatin1) else {
                throw RunError("\(raw) does not appear to be readable text.")
            }
            results.append(LoadedFile(
                displayPath: raw,
                content: text,
                byteCount: totalBytes ?? rawChunk.count,
                truncated: truncated
            ))
        }
        return results
    }

    static func composePrompt(userPrompt: String, files: [LoadedFile]) -> String {
        guard !files.isEmpty else { return userPrompt }
        var sections: [String] = []
        for file in files {
            let note = file.truncated ? " (truncated to \(LLMMemory.formatBytes(UInt64(maxBytesPerFile))))" : ""
            sections.append("<file path=\"\(file.displayPath)\"\(note)>\n\(file.content)\n</file>")
        }
        let trimmed = userPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            sections.append(trimmed)
        }
        return sections.joined(separator: "\n\n")
    }
}
