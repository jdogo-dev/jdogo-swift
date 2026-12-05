/// A JSON-like value, as JDogo reads and writes it.
///
/// Objects keep their keys in order, and integers beyond 64 bits are kept exactly as their decimal
/// digits. Values compare as JSON values: numbers by value (`5` equals `5.0`, spec 2.1 rule 5.2),
/// strings by their exact characters (no Unicode normalization), objects by their keys in order.
public enum JDogoValue: Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    /// An integer beyond 64 bits, as its decimal digits (with a leading `-` when negative).
    case bigInt(String)
    case double(Double)
    case string(String)
    case array([JDogoValue])
    case object(JDogoObject)
}

/// A JSON object that keeps its keys in insertion order. Keys are compared by their exact characters:
/// "é" and "e" followed by a combining accent are different keys, as in every other JDogo SDK.
///
/// A value type with copy-on-write storage: copying an object is one reference, and the storage is copied
/// only when a shared copy is changed.
public struct JDogoObject: @unchecked Sendable {
    private var storage = Storage()

    /// Keys, values, and a hash index once there are more keys than a short scan handles well.
    private final class Storage {
        var keys: [String] = []
        var values: [JDogoValue] = []
        var index: [ExactString: Int]?

        static let indexAbove = 32 // a scan of up to 32 short keys beats building a hash table per row

        init() {}

        init(capacity: Int) {
            keys.reserveCapacity(capacity)
            values.reserveCapacity(capacity)
        }

        init(copying other: Storage) {
            keys = other.keys
            values = other.values
            index = other.index
        }

        func position(of key: String) -> Int? {
            if let index { return index[ExactString(key)] }
            return keys.firstIndex { same($0, key) }
        }

        func append(_ key: String, _ value: JDogoValue) {
            keys.append(key)
            values.append(value)
            if index != nil {
                index![ExactString(key)] = keys.count - 1
            } else if keys.count > Storage.indexAbove {
                index = Dictionary(uniqueKeysWithValues: keys.enumerated().map { (ExactString($1), $0) })
            }
        }
    }

    public init() {}

    /// An empty object with room for `capacity` keys.
    init(capacity: Int) { storage = Storage(capacity: capacity) }

    public init(_ pairs: [(String, JDogoValue)]) {
        for (k, v) in pairs { self[k] = v }
    }

    private mutating func unique() -> Storage {
        if !isKnownUniquelyReferenced(&storage) { storage = Storage(copying: storage) }
        return storage
    }

    /// The value stored under `key`. Setting a new key adds it last; an existing key keeps its place.
    /// Setting nil stores JSON null (use `removeValue` to remove a key).
    public subscript(key: String) -> JDogoValue? {
        get { storage.position(of: key).map { storage.values[$0] } }
        set {
            let s = unique()
            if let i = s.position(of: key) {
                s.values[i] = newValue ?? .null
            } else {
                s.append(key, newValue ?? .null)
            }
        }
    }

    public func contains(_ key: String) -> Bool { storage.position(of: key) != nil }

    /// The keys, in order.
    public var keys: [String] { storage.keys }

    public var count: Int { storage.keys.count }

    public var isEmpty: Bool { storage.keys.isEmpty }

    /// The key and value pairs, in order.
    public var entries: [(key: String, value: JDogoValue)] {
        (0..<storage.keys.count).map { (key: storage.keys[$0], value: storage.values[$0]) }
    }

    /// The values, in key order.
    public var orderedValues: [JDogoValue] { storage.values }

    /// Calls `body` with each key and value, in order, without building an array.
    @inline(__always)
    func forEach(_ body: (String, JDogoValue) throws -> Void) rethrows {
        let s = storage
        for i in 0..<s.keys.count { try body(s.keys[i], s.values[i]) }
    }

    @discardableResult
    public mutating func removeValue(forKey key: String) -> JDogoValue? {
        let s = unique()
        guard let i = s.position(of: key) else { return nil }
        s.keys.remove(at: i)
        let old = s.values.remove(at: i)
        s.index = s.keys.count > Storage.indexAbove
            ? Dictionary(uniqueKeysWithValues: s.keys.enumerated().map { (ExactString($1), $0) }) : nil
        return old
    }
}

/// A string compared and hashed by its UTF-8 bytes, not by Swift's canonical equivalence.
struct ExactString: Hashable, Sendable {
    let value: String

    init(_ value: String) { self.value = value }

    static func == (a: ExactString, b: ExactString) -> Bool { same(a.value, b.value) }

    func hash(into h: inout Hasher) {
        var s = value
        s.withUTF8 { h.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}

/// Exact string equality (byte for byte), as Java, Python, TypeScript and Go compare strings.
func same(_ a: String, _ b: String) -> Bool {
    if a.utf8.count != b.utf8.count { return false }
    var a = a, b = b
    return a.withUTF8 { x in b.withUTF8 { y in x.elementsEqual(y) } }
}

// ------------------------------------------------------------------ literals

extension JDogoValue: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    public init(nilLiteral: ()) { self = .null }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(stringLiteral value: String) { self = .string(value) }
    public init(arrayLiteral elements: JDogoValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JDogoValue)...) { self = .object(JDogoObject(elements)) }
}

extension JDogoObject: ExpressibleByDictionaryLiteral {
    public init(dictionaryLiteral elements: (String, JDogoValue)...) { self.init(elements) }
}

// ------------------------------------------------------------------ accessors

extension JDogoValue {
    /// The value stored under `key` when this is an object.
    public subscript(key: String) -> JDogoValue? {
        if case .object(let o) = self { return o[key] }
        return nil
    }

    /// The item at `index` when this is an array.
    public subscript(index: Int) -> JDogoValue? {
        if case .array(let a) = self, a.indices.contains(index) { return a[index] }
        return nil
    }

    public var isNull: Bool { if case .null = self { return true } else { return false } }
    public var stringValue: String? { if case .string(let s) = self { return s } else { return nil } }
    public var boolValue: Bool? { if case .bool(let b) = self { return b } else { return nil } }
    public var arrayValue: [JDogoValue]? { if case .array(let a) = self { return a } else { return nil } }
    public var objectValue: JDogoObject? { if case .object(let o) = self { return o } else { return nil } }

    /// The number as a Double (approximate for a `.bigInt`).
    public var doubleValue: Double? {
        switch self {
        case .int(let i): return Double(i)
        case .double(let d): return d
        case .bigInt(let s): return Double(s)
        default: return nil
        }
    }

    /// The number as an Int64 when it is a whole number that fits.
    public var int64Value: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d) where d == d.rounded(.towardZero) && abs(d) < 9.2e18: return Int64(d)
        default: return nil
        }
    }

    var isNumber: Bool {
        switch self {
        case .int, .bigInt, .double: return true
        default: return false
        }
    }
}

// ------------------------------------------------------------------ equality as JSON values

extension JDogoValue: Equatable {
    public static func == (a: JDogoValue, b: JDogoValue) -> Bool {
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.string(let x), .string(let y)): return same(x, y)
        case (.array(let x), .array(let y)): return x == y
        case (.object(let x), .object(let y)): return x == y
        case _ where a.isNumber && b.isNumber: return compareNumbers(a, b) == 0
        default: return false
        }
    }
}

extension JDogoObject: Equatable {
    public static func == (a: JDogoObject, b: JDogoObject) -> Bool {
        a.count == b.count && zip(a.keys, b.keys).allSatisfy(same)
            && a.orderedValues == b.orderedValues
    }
}

/// Orders two numbers exactly; nil when one is NaN.
func compareNumbers(_ a: JDogoValue, _ b: JDogoValue) -> Int? {
    switch (a, b) {
    case (.int(let x), .int(let y)): return x == y ? 0 : (x < y ? -1 : 1)
    case (.double(let x), .double(let y)):
        if x.isNaN || y.isNaN { return nil }
        return x == y ? 0 : (x < y ? -1 : 1)
    case (.bigInt(let x), .bigInt(let y)): return compareDecimal(x, y)
    case (.double(let d), _):
        guard !d.isNaN else { return nil }
        return compareDouble(d, with: b)
    case (_, .double(let d)):
        guard !d.isNaN else { return nil }
        return compareDouble(d, with: a).map { -$0 }
    default: // an int and a big integer: the big one is beyond 64 bits
        let big = (a.isBig ? a : b)
        let sign = big.bigIsNegative ? -1 : 1
        return a.isBig ? sign : -sign
    }
}

private extension JDogoValue {
    var isBig: Bool { if case .bigInt = self { return true } else { return false } }
    var bigIsNegative: Bool { if case .bigInt(let s) = self { return s.hasPrefix("-") } else { return false } }
}

/// Compares a finite or infinite double with an integer exactly.
private func compareDouble(_ d: Double, with v: JDogoValue) -> Int? {
    if d.isInfinite { return d > 0 ? 1 : -1 }
    let integer: String
    switch v {
    case .int(let i): integer = String(i)
    case .bigInt(let s): integer = s
    default: return nil
    }
    let whole = d.rounded(.towardZero)
    let c = compareDecimal(exactInteger(whole), integer)
    if c != 0 { return c }
    return d == whole ? 0 : (d > whole ? 1 : -1)
}

/// Compares two decimal integers ('-'? digits, no leading zeros).
func compareDecimal(_ a: String, _ b: String) -> Int {
    let na = a.hasPrefix("-"), nb = b.hasPrefix("-")
    if na != nb { return na ? -1 : 1 }
    let da = na ? a.dropFirst() : Substring(a), db = nb ? b.dropFirst() : Substring(b)
    var c = da.count == db.count ? (da == db ? 0 : (da < db ? -1 : 1)) : (da.count < db.count ? -1 : 1)
    if na { c = -c }
    return c
}

/// The exact decimal digits of a whole double.
func exactInteger(_ whole: Double) -> String {
    if abs(whole) < 9e18 { return String(Int64(whole)) }
    // Beyond Int64: the double is m × 2^e exactly; multiply out in decimal.
    var digits: [UInt8] = [] // little-endian base 10
    var m = whole.significandBitPattern | (1 << 52)
    while m > 0 { digits.append(UInt8(m % 10)); m /= 10 }
    for _ in 0..<(Int(whole.exponent) - 52) {
        var carry: UInt8 = 0
        for i in digits.indices {
            let x = digits[i] * 2 + carry
            digits[i] = x % 10
            carry = x / 10
        }
        if carry > 0 { digits.append(carry) }
    }
    let text = String(digits.reversed().map { Character(String($0)) })
    return whole < 0 ? "-" + text : text
}
