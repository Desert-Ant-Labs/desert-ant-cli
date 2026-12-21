import Foundation

/// Standard 5-field cron expression and human-friendly schedule parser for local Desert Ant tasks.
///
/// Supports:
/// - Standard 5-field cron: `min hour dom month dow` (`*`, `*/n`, `a-b`, `a-b/n`, `a,b,c`, `mon..sun`, `jan..dec`)
/// - Named shorthands: `@hourly`, `@daily`, `@weekly`, `@weekdays`, `@morning`, `@evening`, `@nightly`
/// - Natural phrases: `every 15m`, `every 2h`, `daily at 09:00`, `every day at 8:30`, `weekdays at 09:00`, `every mon at 10:00`
/// - One-shot timers: `in 10m`, `in 2h`, `at 14:30`, or ISO-8601 timestamps
enum CronScheduleSpec: Equatable, Sendable {
    case recurring(CronExpression)
    case once(Date)

    var isOneShot: Bool {
        if case .once = self { return true }
        return false
    }

    /// Canonical persisted string (`"0 9 * * 1-5"` for recurring, `"once"` for one-shot).
    var canonicalSchedule: String {
        switch self {
        case .recurring(let expr): return expr.raw
        case .once: return "once"
        }
    }

    var oneShotDate: Date? {
        if case .once(let d) = self { return d }
        return nil
    }

    func describe(calendar: Calendar = .current) -> String {
        switch self {
        case .recurring(let expr):
            return expr.describe()
        case .once(let date):
            let fmt = DateFormatter()
            fmt.calendar = calendar
            fmt.locale = Locale(identifier: "en_US_POSIX")
            fmt.dateFormat = "yyyy-MM-dd HH:mm"
            return "Once at \(fmt.string(from: date))"
        }
    }

    func nextFireDate(after now: Date, calendar: Calendar = .current) -> Date? {
        switch self {
        case .recurring(let expr):
            return expr.nextFireDate(after: now, calendar: calendar)
        case .once(let date):
            return date
        }
    }

    static func parse(_ rawInput: String, now: Date = Date(), calendar: Calendar = .current) throws -> CronScheduleSpec {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw RunError("Schedule cannot be empty. Examples: \"every 30m\", \"daily at 09:00\", \"weekdays at 09:00\", \"in 15m\", or \"0 9 * * 1-5\".")
        }
        let lower = trimmed.lowercased()

        // 1. Named presets
        switch lower {
        case "@hourly", "hourly":
            return .recurring(try CronExpression(parsing: "0 * * * *"))
        case "@daily", "daily":
            return .recurring(try CronExpression(parsing: "0 9 * * *"))
        case "@morning", "morning":
            return .recurring(try CronExpression(parsing: "0 9 * * *"))
        case "@evening", "evening":
            return .recurring(try CronExpression(parsing: "0 18 * * *"))
        case "@nightly", "nightly":
            return .recurring(try CronExpression(parsing: "0 23 * * *"))
        case "@weekly", "weekly":
            return .recurring(try CronExpression(parsing: "0 9 * * 1"))
        case "@weekdays", "weekdays":
            return .recurring(try CronExpression(parsing: "0 9 * * 1-5"))
        default:
            break
        }

        // 2. One-shot relative: `in 10m`, `in 2h`, `in 1d`
        if lower.hasPrefix("in ") {
            let rest = lower.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if let seconds = parseRelativeDurationSeconds(rest) {
                return .once(now.addingTimeInterval(seconds))
            }
        }

        // 3. One-shot clock time: `at 14:30` or `at 9am`
        if lower.hasPrefix("at ") {
            let rest = lower.dropFirst(3).trimmingCharacters(in: .whitespaces)
            if let (h, m) = parseTimeOfDay(rest) {
                var comps = calendar.dateComponents([.year, .month, .day], from: now)
                comps.hour = h
                comps.minute = m
                comps.second = 0
                if var candidate = calendar.date(from: comps) {
                    if candidate <= now {
                        candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate.addingTimeInterval(86400)
                    }
                    return .once(candidate)
                }
            }
        }

        // 4. Recurring interval: `every 15m`, `every 15 min`, `every 2h`, `every hour`
        if lower.hasPrefix("every ") {
            let rest = lower.dropFirst(6).trimmingCharacters(in: .whitespaces)
            if rest == "minute" || rest == "1m" || rest == "1 min" || rest == "1 minute" {
                return .recurring(try CronExpression(parsing: "* * * * *"))
            }
            if rest == "hour" || rest == "1h" || rest == "1 hr" || rest == "1 hour" {
                return .recurring(try CronExpression(parsing: "0 * * * *"))
            }
            if rest == "day" {
                return .recurring(try CronExpression(parsing: "0 9 * * *"))
            }
            if let mins = parsePositiveIntPrefix(rest, suffixes: ["m", "min", "mins", "minute", "minutes"]) {
                guard mins >= 1 && mins <= 59 else {
                    throw RunError("Minute interval must be between 1 and 59 (got \(mins)). Use hours for longer intervals, e.g. \"every 2h\".")
                }
                let expr = mins == 1 ? "* * * * *" : "*/\(mins) * * * *"
                return .recurring(try CronExpression(parsing: expr))
            }
            if let hrs = parsePositiveIntPrefix(rest, suffixes: ["h", "hr", "hrs", "hour", "hours"]) {
                guard hrs >= 1 && hrs <= 23 else {
                    throw RunError("Hour interval must be between 1 and 23 (got \(hrs)).")
                }
                let expr = hrs == 1 ? "0 * * * *" : "0 */\(hrs) * * *"
                return .recurring(try CronExpression(parsing: expr))
            }
            // `every day at 09:00`
            if rest.hasPrefix("day at "), let (h, m) = parseTimeOfDay(String(rest.dropFirst(7))) {
                return .recurring(try CronExpression(parsing: "\(m) \(h) * * *"))
            }
            // `every weekday at 09:00`
            if rest.hasPrefix("weekday at "), let (h, m) = parseTimeOfDay(String(rest.dropFirst(11))) {
                return .recurring(try CronExpression(parsing: "\(m) \(h) * * 1-5"))
            }
            // `every mon at 09:00` / `every friday at 17:00`
            if let atRange = rest.range(of: " at ") {
                let dayPart = String(rest[..<atRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let timePart = String(rest[atRange.upperBound...]).trimmingCharacters(in: .whitespaces)
                if let dow = parseWeekdayName(dayPart), let (h, m) = parseTimeOfDay(timePart) {
                    return .recurring(try CronExpression(parsing: "\(m) \(h) * * \(dow)"))
                }
            }
        }

        // 5. `daily at HH:MM`, `weekdays at HH:MM`, `weekends at HH:MM`
        if lower.hasPrefix("daily at "), let (h, m) = parseTimeOfDay(String(lower.dropFirst(9))) {
            return .recurring(try CronExpression(parsing: "\(m) \(h) * * *"))
        }
        if lower.hasPrefix("weekdays at "), let (h, m) = parseTimeOfDay(String(lower.dropFirst(12))) {
            return .recurring(try CronExpression(parsing: "\(m) \(h) * * 1-5"))
        }
        if lower.hasPrefix("weekends at "), let (h, m) = parseTimeOfDay(String(lower.dropFirst(12))) {
            return .recurring(try CronExpression(parsing: "\(m) \(h) * * 0,6"))
        }

        // 6. ISO-8601 one-shot timestamp
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: trimmed) {
            return .once(d)
        }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: trimmed) {
            return .once(d)
        }

        // 7. Standard 5-field cron expression
        return .recurring(try CronExpression(parsing: trimmed))
    }

    static func formatRelative(until target: Date?, now: Date = Date()) -> String {
        guard let target else { return "paused" }
        let delta = Int(target.timeIntervalSince(now).rounded())
        if delta <= 0 { return "due now" }
        if delta < 60 { return "in \(delta)s" }
        let mins = delta / 60
        if mins < 60 { return "in \(mins)m" }
        let hours = mins / 60
        let remMins = mins % 60
        if hours < 24 {
            return remMins > 0 ? "in \(hours)h \(remMins)m" : "in \(hours)h"
        }
        let days = hours / 24
        let remHours = hours % 24
        return remHours > 0 ? "in \(days)d \(remHours)h" : "in \(days)d"
    }

    private static func parseRelativeDurationSeconds(_ raw: String) -> TimeInterval? {
        if let m = parsePositiveIntPrefix(raw, suffixes: ["m", "min", "mins", "minute", "minutes"]) {
            return TimeInterval(m * 60)
        }
        if let h = parsePositiveIntPrefix(raw, suffixes: ["h", "hr", "hrs", "hour", "hours"]) {
            return TimeInterval(h * 3600)
        }
        if let d = parsePositiveIntPrefix(raw, suffixes: ["d", "day", "days"]) {
            return TimeInterval(d * 86400)
        }
        return nil
    }

    private static func parsePositiveIntPrefix(_ raw: String, suffixes: [String]) -> Int? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        for suf in suffixes where s.hasSuffix(suf) {
            let numStr = s.dropLast(suf.count).trimmingCharacters(in: .whitespaces)
            if let v = Int(numStr), v > 0 { return v }
        }
        return nil
    }

    private static func parseTimeOfDay(_ raw: String) -> (hour: Int, minute: Int)? {
        var s = raw.trimmingCharacters(in: .whitespaces).lowercased()
        var isPM = false
        var isAM = false
        if s.hasSuffix("pm") {
            isPM = true
            s = String(s.dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else if s.hasSuffix("am") {
            isAM = true
            s = String(s.dropLast(2)).trimmingCharacters(in: .whitespaces)
        }
        let parts = s.split(separator: ":")
        guard let h0 = Int(parts[0]) else { return nil }
        let m = parts.count > 1 ? (Int(parts[1]) ?? -1) : 0
        guard m >= 0 && m <= 59 else { return nil }
        var h = h0
        if isPM {
            guard h >= 1 && h <= 12 else { return nil }
            if h < 12 { h += 12 }
        } else if isAM {
            guard h >= 1 && h <= 12 else { return nil }
            if h == 12 { h = 0 }
        }
        guard h >= 0 && h <= 23 else { return nil }
        return (h, m)
    }

    private static func parseWeekdayName(_ raw: String) -> Int? {
        switch raw.lowercased() {
        case "sun", "sunday": return 0
        case "mon", "monday": return 1
        case "tue", "tues", "tuesday": return 2
        case "wed", "wednesday": return 3
        case "thu", "thur", "thurs", "thursday": return 4
        case "fri", "friday": return 5
        case "sat", "saturday": return 6
        default: return nil
        }
    }
}

/// Pure Foundation 5-field cron expression (`minute hour dom month dow`).
struct CronExpression: Equatable, Sendable {
    let raw: String
    let minutes: Set<Int>       // 0...59
    let hours: Set<Int>         // 0...23
    let daysOfMonth: Set<Int>   // 1...31
    let months: Set<Int>        // 1...12
    let daysOfWeek: Set<Int>    // 0...6 (0 = Sunday)
    let domIsWildcard: Bool
    let dowIsWildcard: Bool

    init(parsing input: String) throws {
        let fields = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard fields.count == 5 else {
            throw RunError("Invalid cron expression '\(input)'. Expected 5 fields (min hour dom month dow) or a shorthand like \"every 15m\", \"daily at 09:00\", \"weekdays at 09:00\", or \"in 10m\".")
        }
        self.raw = fields.joined(separator: " ")
        self.minutes = try Self.parseField(fields[0], min: 0, max: 59, names: [:])
        self.hours = try Self.parseField(fields[1], min: 0, max: 23, names: [:])
        self.daysOfMonth = try Self.parseField(fields[2], min: 1, max: 31, names: [:])
        self.months = try Self.parseField(fields[3], min: 1, max: 12, names: Self.monthNames)
        let rawDow = try Self.parseField(fields[4], min: 0, max: 7, names: Self.dayNames)
        self.daysOfWeek = Set(rawDow.map { $0 == 7 ? 0 : $0 })
        self.domIsWildcard = fields[2] == "*"
        self.dowIsWildcard = fields[4] == "*"
    }

    func matches(_ date: Date, calendar: Calendar = .current) -> Bool {
        let c = calendar.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard let min = c.minute, let hr = c.hour, let dom = c.day, let mon = c.month, let wd = c.weekday else {
            return false
        }
        let dow = wd - 1 // Calendar.weekday: 1 = Sunday .. 7 = Saturday -> 0..6
        guard minutes.contains(min), hours.contains(hr), months.contains(mon) else {
            return false
        }
        if domIsWildcard && dowIsWildcard { return true }
        if domIsWildcard { return daysOfWeek.contains(dow) }
        if dowIsWildcard { return daysOfMonth.contains(dom) }
        // Standard Vixie cron: if both dom and dow are restricted, either matching triggers.
        return daysOfMonth.contains(dom) || daysOfWeek.contains(dow)
    }

    /// Computes the next fire date strictly after `after` (at second 0 of the matching minute).
    func nextFireDate(after: Date, calendar: Calendar = .current) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: after)
        comps.second = 0
        guard let floored = calendar.date(from: comps),
              var candidate = calendar.date(byAdding: .minute, value: 1, to: floored) else {
            return nil
        }

        // Search up to 4 years ahead (fast skipping by month/day/hour on misses).
        let maxIterations = 366 * 4 * 24 * 60
        var steps = 0
        while steps < maxIterations {
            steps += 1
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .weekday], from: candidate)
            guard let mon = c.month, let dom = c.day, let hr = c.hour, let min = c.minute, let wd = c.weekday else {
                return nil
            }
            if !months.contains(mon) {
                var nextMonth = DateComponents(year: c.year, month: mon + 1, day: 1, hour: 0, minute: 0, second: 0)
                if mon == 12 { nextMonth.year = (c.year ?? 2026) + 1; nextMonth.month = 1 }
                guard let jumped = calendar.date(from: nextMonth) else { return nil }
                candidate = jumped
                continue
            }
            let dow = wd - 1
            let dayMatches: Bool = {
                if domIsWildcard && dowIsWildcard { return true }
                if domIsWildcard { return daysOfWeek.contains(dow) }
                if dowIsWildcard { return daysOfMonth.contains(dom) }
                return daysOfMonth.contains(dom) || daysOfWeek.contains(dow)
            }()
            if !dayMatches {
                guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: candidate)) else {
                    return nil
                }
                candidate = nextDay
                continue
            }
            if !hours.contains(hr) {
                let nextHr = DateComponents(year: c.year, month: mon, day: dom, hour: hr + 1, minute: 0, second: 0)
                if hr == 23 {
                    guard let nextDay = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: candidate)) else { return nil }
                    candidate = nextDay
                    continue
                }
                guard let jumped = calendar.date(from: nextHr) else { return nil }
                candidate = jumped
                continue
            }
            if !minutes.contains(min) {
                guard let nextMin = calendar.date(byAdding: .minute, value: 1, to: candidate) else { return nil }
                candidate = nextMin
                continue
            }
            return candidate
        }
        return nil
    }

    func describe() -> String {
        let parts = raw.split(separator: " ").map(String.init)
        guard parts.count == 5 else { return raw }
        let (minF, hrF, domF, monF, dowF) = (parts[0], parts[1], parts[2], parts[3], parts[4])

        if raw == "* * * * *" { return "Every minute" }
        if minF.hasPrefix("*/"), hrF == "*", domF == "*", monF == "*", dowF == "*" {
            let n = minF.dropFirst(2)
            return "Every \(n) minutes"
        }
        if minF == "0", hrF == "*", domF == "*", monF == "*", dowF == "*" {
            return "Every hour"
        }
        if minF == "0", hrF.hasPrefix("*/"), domF == "*", monF == "*", dowF == "*" {
            let n = hrF.dropFirst(2)
            return "Every \(n) hours"
        }
        if let m = Int(minF), let h = Int(hrF), domF == "*", monF == "*" {
            let clock = String(format: "%02d:%02d", h, m)
            if dowF == "*" { return "Daily at \(clock)" }
            if dowF == "1-5" { return "Weekdays at \(clock)" }
            if dowF == "0,6" || dowF == "6,0" { return "Weekends at \(clock)" }
            if let d = Int(dowF), d >= 0 && d <= 7 {
                let names = ["Sundays", "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays"]
                return "\(names[d % 7]) at \(clock)"
            }
        }
        return raw
    }

    // MARK: - Field Parser

    private static let monthNames: [String: Int] = [
        "jan": 1, "feb": 2, "mar": 3, "apr": 4, "may": 5, "jun": 6,
        "jul": 7, "aug": 8, "sep": 9, "oct": 10, "nov": 11, "dec": 12,
    ]

    private static let dayNames: [String: Int] = [
        "sun": 0, "mon": 1, "tue": 2, "wed": 3, "thu": 4, "fri": 5, "sat": 6,
    ]

    private static func parseField(_ field: String, min: Int, max: Int, names: [String: Int]) throws -> Set<Int> {
        var result = Set<Int>()
        for segment in field.split(separator: ",", omittingEmptySubsequences: false) {
            let seg = String(segment).trimmingCharacters(in: .whitespaces).lowercased()
            guard !seg.isEmpty else {
                throw RunError("Invalid cron field '\(field)'.")
            }
            let stepParts = seg.split(separator: "/", maxSplits: 1).map(String.init)
            let rangeExpr = stepParts[0]
            let step: Int
            if stepParts.count == 2 {
                guard let s = Int(stepParts[1]), s > 0 else {
                    throw RunError("Invalid cron step in '\(field)'.")
                }
                step = s
            } else {
                step = 1
            }

            let lo: Int
            let hi: Int
            if rangeExpr == "*" {
                lo = min
                hi = max
            } else if rangeExpr.contains("-") {
                let bounds = rangeExpr.split(separator: "-", maxSplits: 1).map(String.init)
                guard bounds.count == 2,
                      let a = parseAtom(bounds[0], names: names),
                      let b = parseAtom(bounds[1], names: names),
                      a >= min, b <= max, a <= b else {
                    throw RunError("Invalid cron range '\(rangeExpr)' in '\(field)' (allowed \(min)-\(max)).")
                }
                lo = a
                hi = b
            } else {
                guard let v = parseAtom(rangeExpr, names: names), v >= min, v <= max else {
                    throw RunError("Invalid cron value '\(rangeExpr)' in '\(field)' (allowed \(min)-\(max)).")
                }
                lo = v
                hi = stepParts.count == 2 ? max : v
            }

            var cur = lo
            while cur <= hi {
                result.insert(cur)
                cur += step
            }
        }
        guard !result.isEmpty else {
            throw RunError("Empty cron field '\(field)'.")
        }
        return result
    }

    private static func parseAtom(_ raw: String, names: [String: Int]) -> Int? {
        if let v = Int(raw) { return v }
        return names[raw.lowercased()]
    }
}
