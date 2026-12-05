// The JSON bridge: JSON text to JDogoValue and back, keys in order and integers of any size exact.

extension JDogoValue {
    /// Reads JSON text. Unlike JSONSerialization, object keys keep their order and integers of any size
    /// are kept exactly; whole numbers written with a fraction (`5.0`) stay doubles.
    public init(json text: String) throws {
        var reader = JSONReader(bytes: Array(text.utf8))
        self = try reader.document()
    }

    /// The value as compact JSON, keys in order. NaN and infinities are written as null, as
    /// JSON.stringify writes them.
    public var jsonString: String {
        var out = ""
        writeJSON(self, to: &out)
        return out
    }
}

private func writeJSON(_ v: JDogoValue, to out: inout String) {
    switch v {
    case .null: out += "null"
    case .bool(let b): out += b ? "true" : "false"
    case .int(let i): out += String(i)
    case .bigInt(let s): out += s
    case .double(let d): out += d.isFinite ? esNumber(d) : "null"
    case .string(let s): out += jsonQuote(s)
    case .array(let items):
        out += "["
        for (i, e) in items.enumerated() {
            if i > 0 { out += "," }
            writeJSON(e, to: &out)
        }
        out += "]"
    case .object(let o):
        out += "{"
        var first = true
        o.forEach { k, e in
            if !first { out += "," }
            first = false
            out += jsonQuote(k)
            out += ":"
            writeJSON(e, to: &out)
        }
        out += "}"
    }
}

private func jsonQuote(_ s: String) -> String {
    var out = "\""
    for u in s.unicodeScalars {
        switch u {
        case "\"": out += "\\\""
        case "\\": out += "\\\\"
        case "\n": out += "\\n"
        case "\r": out += "\\r"
        case "\t": out += "\\t"
        default:
            if u.value < 0x20 {
                out += "\\u00" + (u.value < 0x10 ? "0" : "") + String(u.value, radix: 16)
            } else {
                out.unicodeScalars.append(u)
            }
        }
    }
    return out + "\""
}

private struct JSONReader {
    let bytes: [UInt8]
    var p = 0

    init(bytes: [UInt8]) { self.bytes = bytes }

    func fail(_ message: String) -> JDogoError { .syntax(offset: p, message: "JSON: " + message) }

    mutating func document() throws -> JDogoValue {
        let v = try value(depth: 0)
        skipWS()
        if p != bytes.count { throw fail("unexpected data after the value") }
        return v
    }

    mutating func skipWS() {
        while p < bytes.count, [0x20, 0x09, 0x0A, 0x0D].contains(bytes[p]) { p += 1 }
    }

    mutating func expect(_ c: UInt8) throws {
        guard p < bytes.count, bytes[p] == c else { throw fail("expected '\(Character(Unicode.Scalar(c)))'") }
        p += 1
    }

    mutating func value(depth: Int) throws -> JDogoValue {
        if depth > 1000 { throw fail("nested too deeply") }
        skipWS()
        guard p < bytes.count else { throw fail("unexpected end") }
        switch bytes[p] {
        case UInt8(ascii: "{"):
            p += 1
            var o = JDogoObject()
            skipWS()
            if p < bytes.count, bytes[p] == UInt8(ascii: "}") { p += 1; return .object(o) }
            while true {
                skipWS()
                let k = try string()
                skipWS()
                try expect(UInt8(ascii: ":"))
                o[k] = try value(depth: depth + 1)
                skipWS()
                if p < bytes.count, bytes[p] == UInt8(ascii: ",") { p += 1; continue }
                try expect(UInt8(ascii: "}"))
                return .object(o)
            }
        case UInt8(ascii: "["):
            p += 1
            var items: [JDogoValue] = []
            skipWS()
            if p < bytes.count, bytes[p] == UInt8(ascii: "]") { p += 1; return .array(items) }
            while true {
                items.append(try value(depth: depth + 1))
                skipWS()
                if p < bytes.count, bytes[p] == UInt8(ascii: ",") { p += 1; continue }
                try expect(UInt8(ascii: "]"))
                return .array(items)
            }
        case UInt8(ascii: "\""):
            return .string(try string())
        default:
            for (word, v) in [("true", JDogoValue.bool(true)), ("false", .bool(false)), ("null", .null)]
            where bytes[p...].starts(with: word.utf8) {
                p += word.utf8.count
                return v
            }
            let start = p
            while p < bytes.count, "+-.0123456789eE".utf8.contains(bytes[p]) { p += 1 }
            let tok = String(decoding: bytes[start..<p], as: UTF8.self)
            guard isJSONNumber(tok), let v = numberValue(tok) else { throw fail("invalid number '\(tok)'") }
            return v
        }
    }

    mutating func string() throws -> String {
        var cursor = Cursor(bytes: bytes, maxDepth: 1, maxCollection: 1)
        cursor.p = p
        do {
            let s = try cursor.parseQuoted()
            p = cursor.p
            return s
        } catch {
            throw fail("invalid string")
        }
    }
}

private func isJSONNumber(_ s: String) -> Bool {
    let u = Array(s.utf8)
    var i = 0
    if i < u.count, u[i] == UInt8(ascii: "-") { i += 1 }
    guard i < u.count, isAsciiDigit(u[i]) else { return false }
    if u[i] == UInt8(ascii: "0") { i += 1 } else { while i < u.count, isAsciiDigit(u[i]) { i += 1 } }
    if i < u.count, u[i] == UInt8(ascii: ".") {
        i += 1
        let s = i
        while i < u.count, isAsciiDigit(u[i]) { i += 1 }
        if i == s { return false }
    }
    if i < u.count, u[i] == UInt8(ascii: "e") || u[i] == UInt8(ascii: "E") {
        i += 1
        if i < u.count, u[i] == UInt8(ascii: "+") || u[i] == UInt8(ascii: "-") { i += 1 }
        let s = i
        while i < u.count, isAsciiDigit(u[i]) { i += 1 }
        if i == s { return false }
    }
    return i == u.count
}

/// A number token: an integer of any size (Int64, else its digits), or a finite Double; nil when it is
/// too large for a Double.
func numberValue(_ tok: String) -> JDogoValue? {
    if isIntegerToken(tok) { return integerValue(tok) }
    guard let d = Double(tok), d.isFinite else { return nil }
    return .double(d)
}

/// '-?[0-9]+' (already checked) as an Int64, or as exact digits when it does not fit.
func integerValue(_ tok: String) -> JDogoValue {
    if let i = Int64(tok) { return .int(i) }
    // Normalize: no leading zeros, no '-0'.
    let negative = tok.hasPrefix("-")
    var digits = Substring(negative ? String(tok.dropFirst()) : tok)
    while digits.count > 1, digits.first == "0" { digits = digits.dropFirst() }
    if let i = Int64((negative ? "-" : "") + digits) { return .int(i) }
    return .bigInt((negative ? "-" : "") + digits)
}

func isIntegerToken(_ s: String) -> Bool {
    var u = Substring(s).utf8[...]
    if u.first == UInt8(ascii: "-") { u = u.dropFirst() }
    return !u.isEmpty && u.allSatisfy(isAsciiDigit)
}
