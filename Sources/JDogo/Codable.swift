import Foundation

// Codable types, through JSON. JSONEncoder does not keep property order, so objects are written with
// their keys sorted (as JSONEncoder's .sortedKeys writes them), which keeps the output deterministic.

extension JDogo {
    /// The compact JDogo document for an Encodable value. Keys are sorted; build a `JDogoValue` to choose
    /// their order. (A separate label, so a literal such as `["b": 1, "a": 2]` goes to `encode(_:)` as a
    /// `JDogoValue` and keeps its order.)
    public static func encode<T: Encodable>(encodable value: T, timeDeltas: Bool = false) throws -> String {
        try encode(JDogoValue(encoding: value), timeDeltas: timeDeltas)
    }

    /// Reads `text` as `decode` does and decodes the result as `T`, as JSONDecoder would decode the
    /// equivalent JSON.
    public static func decode<T: Decodable>(_ type: T.Type, from text: String, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        try decoder.decode(type, from: Data(JDogo.decode(text).jsonString.utf8))
    }
}

extension JDogoValue {
    /// The value of an Encodable, through JSONEncoder with sorted keys.
    public init<T: Encodable>(encoding value: T, encoder: JSONEncoder = JSONEncoder()) throws {
        encoder.outputFormatting.insert(.sortedKeys)
        let data = try encoder.encode(value)
        try self.init(json: String(decoding: data, as: UTF8.self))
    }
}

extension JDogoValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let i = try? c.decode(Int64.self) {
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JDogoValue].self) {
            self = .array(a)
        } else {
            let pairs = try c.decode([String: JDogoValue].self).sorted { $0.key < $1.key }
            self = .object(JDogoObject(pairs.map { ($0.key, $0.value) }))
        }
    }

    public func encode(to encoder: Encoder) throws {
        if case .object(let o) = self {
            // Keys in order; JSONEncoder may still reorder them (use .sortedKeys, or jsonString to keep the order).
            var keyed = encoder.container(keyedBy: AnyKey.self)
            for (k, v) in o.entries { try keyed.encode(v, forKey: AnyKey(k)) }
            return
        }
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .bigInt(let s): try c.encode(Decimal(string: s) ?? 0)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object: break // written above
        }
    }
}

private struct AnyKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ key: String) { stringValue = key }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}
