import Foundation

/// A loosely typed JSON value. The robot's replies vary by firmware build, so the app
/// reads fields by name and treats a missing or mistyped field as unknown.
nonisolated enum JSON: Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSON])
    case object([String: JSON])

    init(parsing data: Data) throws {
        self = try JSON(any: JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
    }

    init(any value: Any) throws {
        switch value {
        case is NSNull: self = .null
        case let n as NSNumber:
            // NSNumber bridges booleans; keep them distinct from numbers.
            self = CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool(n.boolValue) : .number(n.doubleValue)
        case let s as String: self = .string(s)
        case let a as [Any]: self = .array(try a.map(JSON.init(any:)))
        case let o as [String: Any]: self = .object(try o.mapValues(JSON.init(any:)))
        default: throw CocoaError(.coderInvalidValue)
        }
    }

    var any: Any {
        switch self {
        case .null: NSNull()
        case .bool(let b): b
        // The robot checks `type(seq) is int`, so integral numbers must serialize without ".0".
        case .number(let n): n.rounded() == n && abs(n) < 9e15 ? Int(n) as Any : n as Any
        case .string(let s): s
        case .array(let a): a.map(\.any)
        case .object(let o): o.mapValues(\.any)
        }
    }

    func encoded() throws -> Data {
        try JSONSerialization.data(withJSONObject: any, options: [.fragmentsAllowed])
    }

    subscript(key: String) -> JSON {
        if case .object(let o) = self { return o[key] ?? .null }
        return .null
    }

    subscript(index: Int) -> JSON {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return .null
    }

    var isNull: Bool { self == .null }
    var exists: Bool { self != .null }

    var bool: Bool? { if case .bool(let b) = self { b } else { nil } }
    var double: Double? { if case .number(let n) = self, n.isFinite { n } else { nil } }
    var string: String? { if case .string(let s) = self { s } else { nil } }
    var array: [JSON]? { if case .array(let a) = self { a } else { nil } }
    var object: [String: JSON]? { if case .object(let o) = self { o } else { nil } }

    /// An integer only when the number has no fractional part.
    var int: Int? {
        guard let d = double, d.rounded() == d, abs(d) < 9e15 else { return nil }
        return Int(d)
    }

    /// Non-empty text, for messages that may be absent or blank.
    var text: String? {
        guard let s = string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    /// Numbers as a fixed-length vector, or nil when any element is missing.
    func vector(_ length: Int) -> [Double]? {
        guard let a = array, a.count == length else { return nil }
        let values = a.compactMap(\.double)
        return values.count == length ? values : nil
    }
}

nonisolated extension JSON: ExpressibleByDictionaryLiteral, ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByNilLiteral {
    init(dictionaryLiteral elements: (String, JSON)...) { self = .object(Dictionary(uniqueKeysWithValues: elements)) }
    init(stringLiteral value: String) { self = .string(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(integerLiteral value: Int) { self = .number(Double(value)) }
    init(floatLiteral value: Double) { self = .number(value) }
    init(arrayLiteral elements: JSON...) { self = .array(elements) }
    init(nilLiteral: ()) { self = .null }
}
