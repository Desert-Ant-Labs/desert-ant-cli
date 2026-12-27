import Foundation

/// Thread-safe, session-scoped in-memory workboard backing the `workspace_tasks` tool.
/// Keeps durable rules across turns in a chat session and tracks per-turn atomic tasks
/// without writing any temporary files into the user's workspace.
final class WorkspaceWorkboardStore: @unchecked Sendable {
    static let toolName = "workspace_tasks"

    struct Rule: Sendable {
        let id: String
        var text: String
    }

    struct TaskItem: Sendable {
        let id: String
        var title: String
        var status: String // "todo" | "doing" | "done" | "blocked"
        var files: [String]
        var verify: String?
        var note: String?
    }

    private let lock = NSLock()
    private var rules: [Rule] = []
    private var tasks: [TaskItem] = []

    static func definition() -> ServeToolDefinition {
        ServeToolDefinition(
            name: toolName,
            description: "Track tasks and persistent rules for multi-step, multi-file, or multi-turn work. Work through tasks one by one and verify each before marking done. Skip on trivial single-step requests.",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "op": .object(["type": .string("string"), "description": .string("'set' (replace tasks), 'update' (default), or 'clear'.")]),
                    "rules": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Durable rules/conventions from project docs or earlier turns.")]),
                    "tasks": .object([
                        "type": .string("array"),
                        "description": .string("Task list: strings or {id, title, status, files, verify}."),
                        "items": .object(["type": .string("object")]),
                    ]),
                    "doing": .object(["type": .string("string"), "description": .string("Task ID now in progress (e.g. 'T2').")]),
                    "done": .object(["type": .string("array"), "items": .object(["type": .string("string")]), "description": .string("Task IDs verified complete (e.g. ['T1']).")]),
                    "note": .object(["type": .string("string"), "description": .string("Optional verification note.")]),
                ]),
            ])
        )
    }

    func startNewTurn() {
        lock.withLock {
            // Keep durable session rules across turns; clear completed tasks from earlier turns.
            tasks.removeAll()
        }
    }

    func execute(call: ParsedToolCall) -> ToolExecutionResult {
        let start = Date().timeIntervalSinceReferenceDate
        let boardText: String = lock.withLock {
            applyLocked(call.arguments)
            return renderLocked()
        }
        let elapsed = (Date().timeIntervalSinceReferenceDate - start) * 1000.0
        let payloadObj: [String: Any] = ["ok": true, "workboard": boardText]
        let data = (try? JSONSerialization.data(withJSONObject: payloadObj, options: [.withoutEscapingSlashes])) ?? Data("{\"ok\":true}".utf8)
        return ToolExecutionResult(
            toolName: call.name,
            specialistID: call.name,
            summary: summaryLine(),
            jsonPayload: String(decoding: data, as: UTF8.self),
            elapsedMs: elapsed,
            isError: false
        )
    }

    private func summaryLine() -> String {
        lock.withLock {
            let done = tasks.filter { $0.status == "done" }.count
            return "workboard (\(done)/\(tasks.count) tasks, \(rules.count) rules)"
        }
    }

    private func applyLocked(_ args: ToolJSONValue) {
        guard case .object(let obj) = args else { return }
        let op = obj["op"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "update"
        if op == "clear" {
            tasks.removeAll()
        }

        // 1. Rules (additive & deduplicated)
        var rawRules: [String] = []
        if let arr = obj["rules"]?.arrayValue {
            rawRules += arr.compactMap { $0.stringValue ?? $0.objectValue?["text"]?.stringValue ?? $0.objectValue?["rule"]?.stringValue }
        }
        if let arr = obj["add_rules"]?.arrayValue {
            rawRules += arr.compactMap { $0.stringValue ?? $0.objectValue?["text"]?.stringValue }
        }
        if let single = obj["rule"]?.stringValue {
            rawRules.append(single)
        }
        for r in rawRules {
            let clean = compact(r, limit: 220)
            guard !clean.isEmpty else { continue }
            if !rules.contains(where: { $0.text.lowercased() == clean.lowercased() }) {
                if rules.count >= 24 { rules.removeFirst() }
                let nextNum = (rules.compactMap { Int($0.id.dropFirst()) }.max() ?? rules.count) + 1
                rules.append(Rule(id: "R\(nextNum)", text: clean))
            }
        }

        // 2. Tasks
        if let rawTasks = obj["tasks"]?.arrayValue, !rawTasks.isEmpty {
            let replace = (op == "set" || tasks.isEmpty)
            var next: [TaskItem] = replace ? [] : tasks
            for (idx, item) in rawTasks.prefix(24).enumerated() {
                guard let parsed = parseTask(item, defaultIndex: (replace ? idx : next.count) + 1) else { continue }
                if !replace, let existing = next.firstIndex(where: { $0.id.caseInsensitiveCompare(parsed.id) == .orderedSame }) {
                    next[existing].title = parsed.title
                    next[existing].status = parsed.status
                    if !parsed.files.isEmpty { next[existing].files = parsed.files }
                    if let v = parsed.verify { next[existing].verify = v }
                    if let n = parsed.note { next[existing].note = n }
                } else if next.count < 24 {
                    next.append(parsed)
                }
            }
            tasks = next
        }

        // 3. Status shorthands
        let note = obj["note"]?.stringValue.map { compact($0, limit: 160) }
        for id in stringList(obj["doing"]) {
            setStatusLocked(id, to: "doing", note: note)
        }
        for id in stringList(obj["done"]) {
            setStatusLocked(id, to: "done", note: note)
        }
        for id in stringList(obj["blocked"]) {
            setStatusLocked(id, to: "blocked", note: note)
        }
        if let id = obj["id"]?.stringValue, let rawStatus = obj["status"]?.stringValue {
            setStatusLocked(id, to: normStatus(rawStatus), note: note)
        }
    }

    private func setStatusLocked(_ identifier: String, to status: String, note: String?) {
        let key = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        guard let idx = tasks.firstIndex(where: { $0.id.caseInsensitiveCompare(key) == .orderedSame })
            ?? tasks.firstIndex(where: { $0.title.lowercased().contains(key.lowercased()) }) else { return }
        if status == "doing" {
            for i in tasks.indices where tasks[i].status == "doing" && i != idx {
                tasks[i].status = "todo"
            }
        }
        tasks[idx].status = status
        if let note, !note.isEmpty {
            tasks[idx].note = note
        }
    }

    private func renderLocked() -> String {
        guard !rules.isEmpty || !tasks.isEmpty else { return "<workboard>\n(empty)\n</workboard>" }
        var lines: [String] = ["<workboard>"]
        if !rules.isEmpty {
            lines.append("RULES:")
            for r in rules { lines.append("\(r.id) | \(r.text)") }
        }
        if !tasks.isEmpty {
            let doneCount = tasks.filter { $0.status == "done" }.count
            lines.append("TASKS (\(doneCount)/\(tasks.count) done):")
            for t in tasks {
                let g = t.status == "done" ? "[x]" : t.status == "doing" ? "[~]" : t.status == "blocked" ? "[!]" : "[ ]"
                var row = "\(g) \(t.id) | \(t.title)"
                if !t.files.isEmpty { row += " | files: \(t.files.prefix(4).joined(separator: ", "))" }
                if let v = t.verify, !v.isEmpty { row += " | verify: \(v)" }
                if let n = t.note, !n.isEmpty { row += " | note: \(n)" }
                lines.append(row)
            }
            if let next = tasks.first(where: { $0.status == "doing" }) ?? tasks.first(where: { $0.status == "todo" }) {
                lines.append("NEXT: \(next.id): \(next.title)")
            } else {
                lines.append("NEXT: All tasks done. Verify against RULES and run tests before answering.")
            }
        }
        lines.append("</workboard>")
        return lines.joined(separator: "\n")
    }

    private func parseTask(_ val: ToolJSONValue, defaultIndex: Int) -> TaskItem? {
        if let s = val.stringValue {
            let clean = compact(s, limit: 180)
            guard !clean.isEmpty else { return nil }
            return TaskItem(id: "T\(defaultIndex)", title: clean, status: "todo", files: [], verify: nil, note: nil)
        }
        guard let d = val.objectValue else { return nil }
        let title = compact(d["title"]?.stringValue ?? d["task"]?.stringValue ?? d["name"]?.stringValue ?? "", limit: 180)
        guard !title.isEmpty else { return nil }
        let id = d["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = (id?.isEmpty == false) ? id! : "T\(defaultIndex)"
        let status = normStatus(d["status"]?.stringValue)
        let files = stringList(d["files"]) + stringList(d["file"])
        let verify = d["verify"]?.stringValue.map { compact($0, limit: 140) }
        let note = d["note"]?.stringValue.map { compact($0, limit: 140) }
        return TaskItem(id: resolvedID, title: title, status: status, files: files, verify: verify, note: note)
    }

    private func normStatus(_ raw: String?) -> String {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "done", "complete", "completed", "x", "[x]": return "done"
        case "doing", "in_progress", "in-progress", "active", "wip", "~", "[~]": return "doing"
        case "blocked", "!", "[!]": return "blocked"
        default: return "todo"
        }
    }

    private func stringList(_ val: ToolJSONValue?) -> [String] {
        guard let val else { return [] }
        if let arr = val.arrayValue { return arr.compactMap(\.stringValue) }
        if let s = val.stringValue {
            return s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return []
    }

    private func compact(_ s: String, limit: Int) -> String {
        let one = s.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return one.count <= limit ? one : String(one.prefix(limit - 3)) + "..."
    }
}
