import ArgumentParser
import Foundation

struct Remove: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rm",
        abstract: "Delete a downloaded model's files from the cache.",
        discussion: """
        Deletes the files `pull` downloaded for one model: weights, tokenizer, and sidecars, plus \
        any unfinished download. A file another edition or model still uses stays. For a language \
        model, every edition goes unless you name one with --silver, --standard, or a :standard suffix. \
        `cache --clean` deletes every model at once.
        """,
        aliases: ["remove"]
    )

    @Argument(help: "The model id or alias, such as emo, voz, gemma-4-e2b, or qwen3.5-4b:standard.")
    var model: String

    @Option(name: .long, help: "Edition of a language model to delete: silver or standard. Omit to delete every edition.")
    var edition: LLMEditionPreference?

    @Flag(name: .long, help: "Delete only the Desert Ant Silver edition of a language model.")
    var silver = false

    @Flag(name: .long, help: "Delete only the standard Desert Ant edition of a language model.")
    var standard = false

    @Flag(name: [.customLong("force"), .customShort("y"), .customLong("yes")], help: "Delete without asking first.")
    var force = false

    @OptionGroup var options: GlobalOptions

    /// The size the way `pull` and `cache` print a model's file.
    static func size(_ bytes: Int64) -> String { LLMMemory.formatBytes(UInt64(max(0, bytes))) }

    struct Report: Encodable {
        let model: String
        let editions: [String]?
        let removed: Bool
        let files: [CacheRemoval.File]
        let freedBytes: Int64
        let freed: String
        let cachePath: String
    }

    func run() throws {
        let out = Output(options: options)
        let target = try CacheRemoval.resolveTarget(model, edition: edition, silver: silver, standard: standard)
        let root = CacheLocation.root
        let plan = CacheRemoval.plan(for: target, root: root)
        let p = out.palette

        guard !plan.isEmpty else {
            if out.isJSON {
                out.emit(Report(model: target.id, editions: target.editionNames, removed: false, files: [],
                                freedBytes: 0, freed: Remove.size(0), cachePath: root))
            } else {
                out.line("\(p.dim("not downloaded"))  \(target.label) has no files in \(root), so nothing was deleted.")
            }
            return
        }

        let size = Remove.size(plan.totalBytes)
        if !force {
            if out.isJSON {
                throw RunError("Refusing to delete \(target.label) without --force. Run again with --force --json to confirm.")
            }
            out.line("Deleting \(p.model(target.label)) from \(root):")
            for file in plan.shownFiles {
                let label = Remove.size(file.sizeBytes)
                out.line("  \(p.dim(label.padding(toLength: max(6, label.count), withPad: " ", startingAt: 0)))  \(file.path)")
            }
            out.line("  \(p.ink(size)) in all")
            if !TerminalPrompt.isInteractive {
                // The list goes to stdout and the refusal to stderr; keep them in that order through a pipe.
                fflush(nil)
                let editionFlag: String
                if case .llm(_, let editions, let named) = target, named, let only = editions.first {
                    editionFlag = " --\(only.rawValue)"
                } else {
                    editionFlag = ""
                }
                out.warn("Refusing to delete without confirmation in a non-interactive terminal.")
                out.warn("Run again with `\(Invocation.name) rm \(model)\(editionFlag) --force` to confirm.")
                throw ExitCode.failure
            }
            let proceed = TerminalPrompt.confirm("Delete these files?", defaultYes: false, palette: p)
            try TerminalPrompt.throwIfInterrupted()
            guard proceed else {
                out.line("  \(p.dim("cancelled"))")
                return
            }
        }

        let removed = try CacheRemoval.apply(plan, lockKey: target.lockKey)
        let freed = removed.reduce(Int64(0)) { $0 + $1.sizeBytes }
        if out.isJSON {
            out.emit(Report(model: target.id, editions: plan.editions.isEmpty ? target.editionNames : plan.editions,
                            removed: true, files: removed, freedBytes: freed,
                            freed: Remove.size(freed), cachePath: root))
        } else {
            out.line("\(p.accent("removed"))  \(target.label), \(Remove.size(freed)) freed.")
        }
    }
}

/// What `rm` deletes for one model, worked out from the same file lists the downloads use: a language model's
/// weight and tokenizer per edition, and a specialist's files as the store recorded them in each revision's manifest.
enum CacheRemoval {
    enum Target: Equatable {
        case llm(entry: CuratedLLM, editions: [LLMEditionPreference], named: Bool)
        case specialist(id: String, repo: String?)

        var id: String {
            switch self {
            case .llm(let entry, _, _): entry.id
            case .specialist(let id, _): id
            }
        }

        var editionNames: [String]? {
            guard case .llm(_, let editions, _) = self else { return nil }
            return editions.map(\.rawValue)
        }

        var label: String {
            switch self {
            case .llm(let entry, let editions, let named):
                guard named, let only = editions.first else { return entry.id }
                return "\(entry.id) (\(only == .silver ? "Desert Ant Silver" : "Standard"))"
            case .specialist(let id, _):
                return id
            }
        }

        var lockKey: String? {
            guard case .specialist(let id, _) = self else { return nil }
            return "specialist-\(id)"
        }
    }

    struct File: Encodable, Equatable {
        /// Relative to the cache root, with "/" separators.
        let path: String
        let sizeBytes: Int64
    }

    /// One store location, `<root>/<repo>/<revision>`, and what goes from it.
    struct Location: Equatable {
        let relative: String
        /// Paths relative to the location: files to unlink and folders to delete whole.
        var files: [String] = []
        var folders: [String] = []
        /// The requested paths the manifest keeps, or nil when the manifest and the rest of the bookkeeping go.
        var keep: [String]? = nil
        /// Manifest entries that go, when the manifest is rewritten.
        var droppedEntries: [String] = []
    }

    struct Plan: Equatable {
        let root: String
        var locations: [Location] = []
        var editions: [String] = []
        var listed: [File] = []

        var totalBytes: Int64 { listed.reduce(0) { $0 + $1.sizeBytes } }

        /// Weights, tokenizers, sidecars and unfinished downloads; the manifest and stamps are bookkeeping.
        var shownFiles: [File] { listed.filter { !CacheRemoval.isBookkeeping($0.path) } }

        var isEmpty: Bool { shownFiles.isEmpty }
    }

    static let metadataDirectory = ".dal-meta"
    static let compiledDirectory = ".antcompiled"

    static func isBookkeeping(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        guard let meta = parts.firstIndex(of: Substring(metadataDirectory)) else { return false }
        return !path.hasSuffix(".part") && meta == parts.count - 2
    }

    // MARK: resolving the name

    static func resolveTarget(
        _ rawModel: String,
        edition: LLMEditionPreference? = nil,
        silver: Bool = false,
        standard: Bool = false
    ) throws -> Target {
        if silver && standard {
            throw ValidationError("Pass either --silver or --standard, not both.")
        }
        let (query, suffixEdition) = LLMCatalog.parseModelSpec(rawModel)
        let named: LLMEditionPreference? = edition ?? (silver ? .silver : (standard ? .standard : suffixEdition))
        if let llm = LLMCatalog.resolve(query) {
            return .llm(entry: llm, editions: named.map { [$0] } ?? [.silver, .standard], named: named != nil)
        }
        let id = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let model = Manifest.shared.model(id) {
            if named != nil {
                throw ValidationError("\(model.id) has one set of files. --silver and --standard apply to language models.")
            }
            let repo = model.weights.source == .hub ? model.weights.repo : nil
            return .specialist(id: model.id, repo: repo)
        }
        let names = suggestions(for: query)
        if !names.isEmpty {
            throw RunError("No model named \(rawModel). Did you mean: \(names.joined(separator: ", "))? Run `\(Invocation.name) cache` to see what is downloaded.")
        }
        throw RunError("No model named \(rawModel). Run `\(Invocation.name) cache` to see what is downloaded.")
    }

    /// Language models first, the way `pull` suggests them, then specialists a typo or two away.
    static func suggestions(for query: String, limit: Int = 3) -> [String] {
        var names = LLMCatalog.suggestMatches(for: query, limit: limit).map(\.id)
        let lowered = query.lowercased()
        var scored: [(id: String, distance: Int)] = []
        for model in Manifest.shared.byID {
            let distance = CommandSuggestion.distance(lowered, model.id)
            if distance <= max(2, model.id.count / 3) { scored.append((model.id, distance)) }
        }
        scored.sort { a, b in a.distance != b.distance ? a.distance < b.distance : a.id < b.id }
        for item in scored where !names.contains(item.id) { names.append(item.id) }
        return Array(names.prefix(limit))
    }

    // MARK: planning

    static func plan(for target: Target, root: String) -> Plan {
        var plan = Plan(root: root)
        let fm = FileManager.default
        guard isDirectory(root) else { return plan }

        switch target {
        case .llm(let entry, let editions, _):
            // The files each edition's download asks for, where it puts them (LLMDescriptor.downloadFiles).
            struct Slot { let edition: LLMEditionPreference; let location: String; let files: [String] }
            var slots: [Slot] = []
            for edition in [LLMEditionPreference.silver, .standard] {
                guard let d = entry.descriptor(for: edition), let repo = d.repo, let revision = d.revision,
                      let file = d.file, isSafeRelative(repo), isSafeRelative(revision), isSafeRelative(file) else { continue }
                var files = [file]
                if let tf = d.tokenizerFile, !tf.isEmpty, isSafeRelative(tf) { files.append(tf) }
                slots.append(Slot(edition: edition, location: "\(repo)/\(revision)", files: files))
            }
            var order: [String] = []
            for slot in slots where !order.contains(slot.location) { order.append(slot.location) }
            for location in order {
                let here = slots.filter { $0.location == location }
                let going = here.filter { editions.contains($0.edition) }
                guard !going.isEmpty else { continue }
                // A kept edition whose weight is here keeps every file it asked for, such as the shared tokenizer.
                let staying = here.filter { !editions.contains($0.edition) && exists(join(root, location, $0.files[0])) }
                let protected = Set(staying.flatMap(\.files))
                let remove = going.flatMap(\.files).filter { !protected.contains($0) }
                guard var loc = planLocation(root: root, relative: location, removing: .only(remove), protecting: protected)
                else { continue }
                for slot in going where loc.files.contains(slot.files[0]) {
                    if !plan.editions.contains(slot.edition.rawValue) { plan.editions.append(slot.edition.rawValue) }
                }
                loc.files = dedupe(loc.files)
                plan.locations.append(loc)
            }

        case .specialist(_, let repo):
            guard let repo, isSafeRelative(repo), safeDirectory(root: root, relative: repo) else { break }
            let base = join(root, repo)
            let revisions = ((try? fm.contentsOfDirectory(atPath: base)) ?? []).sorted()
            for revision in revisions where isSafeRelative(revision) {
                let relative = "\(repo)/\(revision)"
                guard safeDirectory(root: root, relative: relative),
                      let loc = planLocation(root: root, relative: relative, removing: .all, protecting: []) else { continue }
                plan.locations.append(loc)
            }
        }

        for loc in plan.locations {
            for file in loc.files {
                let path = "\(loc.relative)/\(file)"
                plan.listed.append(File(path: path, sizeBytes: regularFileSize(join(root, path))))
            }
            for folder in loc.folders {
                let path = "\(loc.relative)/\(folder)"
                plan.listed.append(File(path: path + "/", sizeBytes: treeSize(join(root, path))))
            }
        }
        return plan
    }

    enum Removing { case all, only([String]) }

    static func planLocation(root: String, relative: String, removing: Removing, protecting protected: Set<String>) -> Location? {
        guard safeDirectory(root: root, relative: relative) else { return nil }
        let dir = join(root, relative)
        var loc = Location(relative: relative)
        let manifest = ManifestFile.read(join(dir, metadataDirectory, "manifest"))

        var going: [String] = []
        switch removing {
        case .all:
            going = manifest?.requested ?? []
        case .only(let files):
            going = files
        }
        if let manifest {
            let requestedGoing = manifest.requested.filter { request in
                if case .all = removing { return true }
                return going.contains(request) && !protected.contains(request)
            }
            let keep = manifest.requested.filter { !requestedGoing.contains($0) }
            let dropped = manifest.entries.map(\.path).filter {
                belongs($0, to: requestedGoing) && !belongs($0, to: keep) && isSafeRelative($0)
            }
            loc.files += dropped.filter { safeLeaf(root: root, relative: "\(relative)/\($0)") }
            loc.droppedEntries = dropped
            loc.keep = keep.isEmpty ? nil : keep
        } else {
            loc.keep = nil
        }
        // A file the download asked for that the manifest doesn't record, such as one left by a download cut short.
        if case .only = removing {
            for file in going where !protected.contains(file) && !loc.files.contains(file) {
                if let keep = loc.keep, belongs(file, to: keep) { continue }
                if safeLeaf(root: root, relative: "\(relative)/\(file)") { loc.files.append(file) }
            }
        }
        // Unfinished downloads sit under .dal-meta as `<file>.part`.
        let metaRelative = "\(relative)/\(metadataDirectory)"
        if safeDirectory(root: root, relative: metaRelative) {
            let nothingStays = loc.keep == nil && (manifest != nil || isRemovingAll(removing))
            for file in filesUnder(root: root, relative: metaRelative) {
                let inMeta = "\(metadataDirectory)/\(file)"
                if nothingStays {
                    loc.files.append(inMeta)
                } else if file.hasSuffix(".part") {
                    let target = String(file.dropLast(".part".count))
                    if loc.files.contains(target) || going.contains(target) && !protected.contains(target) {
                        loc.files.append(inMeta)
                    }
                }
            }
        }
        if loc.keep == nil, manifest != nil,
           safeDirectory(root: root, relative: "\(relative)/\(compiledDirectory)") {
            loc.folders.append(compiledDirectory)
        }
        loc.files = dedupe(loc.files)
        return loc.files.isEmpty && loc.folders.isEmpty ? nil : loc
    }

    private static func isRemovingAll(_ removing: Removing) -> Bool {
        if case .all = removing { return true }
        return false
    }

    // MARK: applying

    /// Deletes what `plan` lists and returns what went. Holds the specialist's download lock, so a download in
    /// another `desertant` process finishes before its files go.
    static func apply(_ plan: Plan, lockKey: String? = nil) throws -> [File] {
        guard let lockKey else { return try applyUnlocked(plan) }
        let removed = try DownloadLock.withSyncLock(key: lockKey) { try applyUnlocked(plan) }
        // The lock file is the model's own bookkeeping; the cache is left as `pull` found it.
        let locks = join(plan.root, ".locks")
        if safeDirectory(root: plan.root, relative: ".locks") {
            let lockFile = DownloadLock.sanitizeKey(lockKey) + ".lock"
            if safeLeaf(root: plan.root, relative: ".locks/\(lockFile)") { deleteFile(join(locks, lockFile)) }
            removeIfEmpty(locks)
        }
        return removed
    }

    private static func applyUnlocked(_ plan: Plan) throws -> [File] {
        let root = plan.root
        var removed: [File] = []
        var failures: [String] = []
        for loc in plan.locations {
            let dir = join(root, loc.relative)
            guard safeDirectory(root: root, relative: loc.relative) else { continue }
            for file in loc.files {
                let relative = "\(loc.relative)/\(file)"
                // Checked again here: nothing between the plan and now may point a path out of the cache.
                guard safeLeaf(root: root, relative: relative) else { continue }
                let path = join(root, relative)
                let size = regularFileSize(path)
                guard exists(path) else { continue }
                if deleteFile(path) {
                    removed.append(File(path: relative, sizeBytes: size))
                } else {
                    failures.append(relative)
                }
            }
            for folder in loc.folders {
                let relative = "\(loc.relative)/\(folder)"
                guard safeDirectory(root: root, relative: relative) else { continue }
                let size = treeSize(join(root, relative))
                removeTree(join(root, relative))
                removed.append(File(path: relative + "/", sizeBytes: size))
            }
            if loc.keep == nil, safeDirectory(root: root, relative: "\(loc.relative)/\(metadataDirectory)") {
                // Download staging leaves empty folders under .dal-meta.
                pruneEmptyFolders(join(dir, metadataDirectory))
            }
            if let keep = loc.keep {
                ManifestFile.rewrite(join(dir, metadataDirectory, "manifest"), keeping: keep, dropping: loc.droppedEntries)
                ManifestFile.dropStamps(join(dir, metadataDirectory, "stamps"), for: loc.droppedEntries)
            }
            // Empty folders go, deepest first, up to the cache root and never past it.
            var folders: [String] = []
            for file in loc.files + loc.folders {
                var parts = "\(loc.relative)/\(file)".split(separator: "/").map(String.init)
                parts.removeLast()
                while !parts.isEmpty {
                    let folder = parts.joined(separator: "/")
                    if !folders.contains(folder) { folders.append(folder) }
                    parts.removeLast()
                }
            }
            for folder in folders.sorted(by: { $0.split(separator: "/").count > $1.split(separator: "/").count }) {
                if safeDirectory(root: root, relative: folder) { removeIfEmpty(join(root, folder)) }
            }
        }
        if !failures.isEmpty {
            throw RunError("Could not delete \(failures.joined(separator: ", ")). Another program may have the file open.")
        }
        return removed
    }

    // MARK: path safety

    /// A "/"-separated path that stays inside its base: no absolute path, no "..", no empty part, no backslash or drive.
    static func isSafeRelative(_ path: String) -> Bool {
        let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\"), !trimmed.contains(":"),
              !trimmed.contains("\t"), !trimmed.contains("\n"), !trimmed.contains("\0") else { return false }
        return trimmed.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != "" && $0 != "." && $0 != ".." }
    }

    /// Every folder from the root down to `relative` is a real folder, never a symbolic link.
    static func safeDirectory(root: String, relative: String) -> Bool {
        guard isSafeRelative(relative) else { return false }
        var path = root
        for part in relative.split(separator: "/") {
            path = join(path, String(part))
            guard fileType(path) == .typeDirectory else { return false }
        }
        return true
    }

    /// The folders above `relative` are real folders inside the root. The file itself may be a symbolic link:
    /// unlinking one deletes the link, never what it points to.
    static func safeLeaf(root: String, relative: String) -> Bool {
        guard isSafeRelative(relative), !relative.hasSuffix("/") else { return false }
        var parts = relative.split(separator: "/").map(String.init)
        parts.removeLast()
        if !parts.isEmpty, !safeDirectory(root: root, relative: parts.joined(separator: "/")) { return false }
        let type = fileType(join(root, relative))
        return type == .typeRegular || type == .typeSymbolicLink
    }

    static func fileType(_ path: String) -> FileAttributeType? {
        // attributesOfItem describes a symbolic link itself rather than what it points to.
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }

    static func exists(_ path: String) -> Bool { fileType(path) != nil }

    static func isDirectory(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
    }

    static func regularFileSize(_ path: String) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber else { return 0 }
        return size.int64Value
    }

    /// Files under a real folder, relative to it, without entering a linked folder.
    static func filesUnder(root: String, relative: String) -> [String] {
        var out: [String] = []
        func walk(_ sub: String) {
            let path = sub.isEmpty ? join(root, relative) : join(root, relative, sub)
            for name in ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []).sorted() {
                let child = sub.isEmpty ? name : "\(sub)/\(name)"
                switch fileType(join(path, name)) {
                case .typeDirectory?: walk(child)
                case .typeRegular?, .typeSymbolicLink?: out.append(child)
                default: continue
                }
            }
        }
        walk("")
        return out
    }

    static func treeSize(_ path: String) -> Int64 {
        var total: Int64 = 0
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            let child = join(path, name)
            switch fileType(child) {
            case .typeDirectory?: total += treeSize(child)
            default: total += regularFileSize(child)
            }
        }
        return total
    }

    /// Deletes a folder and what is in it, unlinking symbolic links rather than following them.
    static func removeTree(_ path: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            let child = join(path, name)
            if fileType(child) == .typeDirectory { removeTree(child) } else { deleteFile(child) }
        }
        removeIfEmpty(path)
    }

    /// Deletes the empty folders under `path`, and `path` once it is empty, without entering a linked folder.
    static func pruneEmptyFolders(_ path: String) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [] {
            let child = join(path, name)
            if fileType(child) == .typeDirectory { pruneEmptyFolders(child) }
        }
        removeIfEmpty(path)
    }

    @discardableResult
    static func deleteFile(_ path: String) -> Bool {
        do {
            try FileManager.default.removeItem(atPath: path)
            return true
        } catch {
            return !exists(path)
        }
    }

    static func removeIfEmpty(_ path: String) {
        guard fileType(path) == .typeDirectory,
              let items = try? FileManager.default.contentsOfDirectory(atPath: path), items.isEmpty else { return }
        try? FileManager.default.removeItem(atPath: path)
    }

    /// The same rule as the store: a resolved file belongs to a request for it or for a folder holding it.
    static func belongs(_ path: String, to requested: [String]) -> Bool {
        requested.contains { $0.hasSuffix("/") ? path.hasPrefix($0) || path == String($0.dropLast()) : path == $0 }
    }

    static func join(_ parts: String...) -> String {
        parts.dropFirst().reduce(parts[0]) { ($0 as NSString).appendingPathComponent($1) }
    }

    private static func dedupe(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0).inserted }
    }
}

/// The store's manifest at `<location>/.dal-meta/manifest`, as desert-ant-core writes it:
/// `DAL1`, then `R\t<requested>` lines, then `F\t<path>\t<size>\t<sha256>` lines.
enum ManifestFile {
    struct Parsed: Equatable {
        var requested: [String]
        var entries: [(path: String, line: String)]

        static func == (a: Parsed, b: Parsed) -> Bool {
            a.requested == b.requested && a.entries.map(\.line) == b.entries.map(\.line)
        }
    }

    static func read(_ path: String) -> Parsed? {
        guard CacheRemoval.fileType(path) == .typeRegular,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.first == "DAL1" else { return nil }
        var parsed = Parsed(requested: [], entries: [])
        for line in lines.dropFirst() where !line.isEmpty {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            switch columns.first {
            case "R" where columns.count == 2: parsed.requested.append(String(columns[1]))
            case "F" where columns.count == 4: parsed.entries.append((String(columns[1]), String(line)))
            default: return nil
            }
        }
        return parsed
    }

    static func rewrite(_ path: String, keeping keep: [String], dropping dropped: [String]) {
        guard let parsed = read(path) else { return }
        var lines = ["DAL1"]
        lines += keep.map { "R\t\($0)" }
        lines += parsed.entries.filter { !dropped.contains($0.path) }.map(\.line)
        try? Data(lines.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    /// A lost stamp only costs the store one more hash, so lines it can't place are kept as they are.
    static func dropStamps(_ path: String, for dropped: [String]) {
        guard CacheRemoval.fileType(path) == .typeRegular,
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            return !(columns.first == "S" && columns.count > 1 && dropped.contains(String(columns[1])))
        }
        try? Data(kept.joined(separator: "\n").utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
