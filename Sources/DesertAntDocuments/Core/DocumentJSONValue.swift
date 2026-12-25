import Foundation

/// Sendable JSON value used for flexible document operations and plugin parameters.
public enum DocumentJSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([DocumentJSONValue])
    case object([String: DocumentJSONValue])

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let i = try? c.decode(Int.self) { self = .int(i); return }
        if let d = try? c.decode(Double.self) { self = .double(d); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let a = try? c.decode([DocumentJSONValue].self) { self = .array(a); return }
        if let o = try? c.decode([String: DocumentJSONValue].self) { self = .object(o); return }
        throw DecodingError.dataCorruptedError(in: c, debugDescription: "Unsupported JSON value")
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }

    public var stringValue: String? {
        switch self {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d):
            if d.rounded() == d, abs(d) < Double(Int.max) { return String(Int(d)) }
            return String(d)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int(d)
        case .string(let s): return Int(s)
        default: return nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): return d
        case .int(let i): return Double(i)
        case .string(let s): return Double(s)
        default: return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let b): return b
        case .string(let s):
            let low = s.lowercased()
            if low == "true" || low == "1" { return true }
            if low == "false" || low == "0" { return false }
            return nil
        default: return nil
        }
    }

    public var arrayValue: [DocumentJSONValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var objectValue: [String: DocumentJSONValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    public static func fromAny(_ any: Any) -> DocumentJSONValue {
        if any is NSNull { return .null }
        if let s = any as? String { return .string(s) }
        #if canImport(CoreFoundation) && !os(Linux) && !os(Windows)
        if let n = any as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
            let d = n.doubleValue
            if d.rounded() == d, d >= Double(Int.min / 2), d <= Double(Int.max / 2), String(describing: n).contains(".") == false {
                return .int(n.intValue)
            }
            return .double(d)
        }
        if let b = any as? Bool { return .bool(b) }
        #else
        if let b = any as? Bool { return .bool(b) }
        if let n = any as? NSNumber {
            let d = n.doubleValue
            if d.rounded() == d, d >= Double(Int.min / 2), d <= Double(Int.max / 2), String(describing: n).contains(".") == false {
                return .int(n.intValue)
            }
            return .double(d)
        }
        #endif
        if let i = any as? Int { return .int(i) }
        if let d = any as? Double { return .double(d) }
        if let arr = any as? [Any] { return .array(arr.map { fromAny($0) }) }
        if let dict = any as? [String: Any] { return .object(dict.mapValues { fromAny($0) }) }
        return .string(String(describing: any))
    }
}
