// Readers for older layouts. JDogo 1.x text ('|'-separated rows) and the old typed layout
// ('!JDOGO/2 @mode TYPED') must still load (spec 2.1 rule 10.3). This package reads them and never writes
// them.

let typedDocMarker = "!JDOGO/2 @doc"
let typedV1Header = "!JDOGO/2 @mode TYPED"

private func isSpace(_ c: Character) -> Bool { c.isWhitespace }

private func trimmed<S: StringProtocol>(_ s: S) -> String {
    String(s.drop(while: isSpace).reversed().drop(while: isSpace).reversed())
}

/// The lines of `s` that are not empty, split at '\n' or '\r\n'. (Split by bytes: Swift reads "\r\n" as
/// one Character.)
private func lines(_ s: String) -> [String] {
    s.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        .map { String(decoding: $0.last == UInt8(ascii: "\r") ? $0.dropLast() : $0, as: UTF8.self) }
        .filter { !$0.isEmpty }
}

/// Whether `text` carries a marker only the 1.x format writes: a '@' header with '|'-separated rows, a
/// {key=value} object, or the headers '@', '@empty[]' and '@nulls[n]'.
func looksV1(_ text: String) -> Bool {
    let s = text.unicodeScalars.drop { ["\u{FEFF}", " ", "\t", "\r", "\n"].contains($0) }.map { $0 }
    guard s.first == "@" else { return false }
    let parts = String(String.UnicodeScalarView(s)).utf8.split(separator: UInt8(ascii: "\n"), maxSplits: 1, omittingEmptySubsequences: false)
    var first = String(decoding: parts[0], as: UTF8.self)
    if first.utf8.last == UInt8(ascii: "\r") { first = String(decoding: first.utf8.dropLast(), as: UTF8.self) }
    if first == "@" || first.hasPrefix("@empty[]") || first.hasPrefix("@nulls[") { return true }
    let rest = parts.count > 1 ? Array(parts[1]) : []
    if rest.contains(UInt8(ascii: "|")) { return true }
    // A 1.x object literal: '{', then no '{', '}', ':' or '"' before an '='.
    var inLiteral = false
    for c in rest {
        switch c {
        case UInt8(ascii: "{"): inLiteral = true
        case UInt8(ascii: "="): if inLiteral { return true }
        case UInt8(ascii: "}"), UInt8(ascii: ":"), UInt8(ascii: "\""): inLiteral = false
        default: break
        }
    }
    return false
}

struct LegacyReader {
    let maxDepth: Int
    let maxCollection: Int
    var maxExpansion: Int = JDogo.maxExpansion

    func checkSize(_ n: Int) throws {
        if n > maxCollection { throw JDogoError.limit("Collection size \(n) exceeds the maximum of \(maxCollection)") }
    }

    /// Reads JDogo 1.x compact text.
    func decodeV1(_ text: String) throws -> JDogoValue {
        let s = trimmed(text)
        if s.isEmpty || s == "null" || s == "~" { return .null }
        if s == "@empty[]" { return .array([]) }
        if s.hasPrefix("@nulls["), s.hasSuffix("]") { return try nulls(String(s.dropFirst(7).dropLast())) }
        if !s.hasPrefix("@") { return try scalarOrList(s) }
        let ls = lines(s)
        if !ls.dropFirst().contains(where: { $0.contains("|") }),
            let v = try? decodeDocument(s, maxDepth: maxDepth, maxCollection: maxCollection, maxExpansion: maxExpansion)
        {
            return v
        }
        let names = split(String(ls[0].dropFirst()), ",").map(trimmed)
        return try rows(names, Array(ls.dropFirst()))
    }

    func nulls(_ count: String) throws -> JDogoValue {
        guard let n = Int(trimmed(count)), n >= 0 else { return .array([]) }
        try checkSize(n)
        return .array(Array(repeating: .null, count: n))
    }

    func scalarOrList(_ s: String) throws -> JDogoValue {
        guard s.hasPrefix("["), s.hasSuffix("]") else { return try unescape(s, 1) }
        let inner = trimmed(s.dropFirst().dropLast())
        if inner.isEmpty { return .array([]) }
        let parts = split(inner, ",")
        try checkSize(parts.count)
        return .array(try parts.map { try unescape(trimmed($0), 1) })
    }

    /// '|'-separated rows under the given field names: one row is an object, several a list.
    func rows(_ names: [String], _ lines: [String]) throws -> JDogoValue {
        try checkSize(lines.count)
        let out: [JDogoValue] = try lines.map { line in
            if line == "null" { return .null }
            let cells = split(line, "|")
            var item = JDogoObject()
            for (i, name) in names.enumerated() { item[name] = try unescape(i < cells.count ? cells[i] : "~", 1) }
            return .object(item)
        }
        switch out.count {
        case 0: return .array([])
        case 1: return out[0]
        default: return .array(out)
        }
    }

    /// One 1.x cell.
    func unescape(_ tok: String, _ depth: Int) throws -> JDogoValue {
        if depth > maxDepth { throw JDogoError.limit("Maximum recursion depth exceeded: \(depth) > \(maxDepth)") }
        switch tok {
        case "", "~", "null": return .null
        case "\"\"": return .string("")
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: break
        }
        if isV1Number(tok) {
            guard let v = numberValue(tok) else { throw JDogoError.syntax(offset: 0, message: "number out of range: \(tok.prefix(40))") }
            return v
        }
        if tok.hasPrefix("["), tok.hasSuffix("]") {
            let inner = trimmed(tok.dropFirst().dropLast())
            if inner.isEmpty { return .array([]) }
            return .array(try split(inner, ",").map { try unescape(trimmed($0), depth + 1) })
        }
        if tok.hasPrefix("{"), tok.hasSuffix("}") {
            let inner = trimmed(tok.dropFirst().dropLast())
            var out = JDogoObject()
            if inner.isEmpty { return .object(out) }
            for p in split(inner, ",") {
                if let eq = p.firstIndex(of: "=") {
                    out[trimmed(p[..<eq])] = try unescape(trimmed(p[p.index(after: eq)...]), depth + 1)
                } else {
                    out[trimmed(p)] = .null
                }
            }
            return .object(out)
        }
        var out = String.UnicodeScalarView()
        var it = tok.unicodeScalars.makeIterator()
        while let c = it.next() {
            guard c == "\\", let n = it.next() else {
                out.append(c)
                continue
            }
            // '\n' and '\r' by name; '\|', '\\', '\,' and any other escaped character stand for themselves.
            out.append(n == "n" ? "\n" : (n == "r" ? "\r" : n))
        }
        return .string(String(out))
    }

    /// '-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?'
    private func isV1Number(_ s: String) -> Bool {
        let u = Array(s.utf8)
        var i = 0
        if i < u.count, u[i] == UInt8(ascii: "-") { i += 1 }
        let ds = i
        while i < u.count, isAsciiDigit(u[i]) { i += 1 }
        if i == ds { return false }
        if i < u.count, u[i] == UInt8(ascii: ".") {
            i += 1
            let fs = i
            while i < u.count, isAsciiDigit(u[i]) { i += 1 }
            if i == fs { return false }
        }
        if i < u.count, u[i] == UInt8(ascii: "e") || u[i] == UInt8(ascii: "E") {
            i += 1
            if i < u.count, u[i] == UInt8(ascii: "+") || u[i] == UInt8(ascii: "-") { i += 1 }
            let es = i
            while i < u.count, isAsciiDigit(u[i]) { i += 1 }
            if i == es { return false }
        }
        return i == u.count
    }

    /// Splits on `delim` outside brackets and braces, keeping backslash escapes in the parts.
    func split(_ s: String, _ delim: Character) -> [String] {
        let u = Array(s.utf8), d = delim.asciiValue!
        var parts: [String] = [], start = 0, bracket = 0, brace = 0, i = 0
        while i < u.count {
            switch u[i] {
            case UInt8(ascii: "\\"): i += 1
            case UInt8(ascii: "["): bracket += 1
            case UInt8(ascii: "]"): bracket = max(0, bracket - 1)
            case UInt8(ascii: "{"): brace += 1
            case UInt8(ascii: "}"): brace = max(0, brace - 1)
            case d where bracket == 0 && brace == 0:
                parts.append(String(decoding: u[start..<i], as: UTF8.self))
                start = i + 1
            default: break
            }
            i += 1
        }
        parts.append(String(decoding: u[min(start, u.count)...], as: UTF8.self))
        return parts
    }

    // ---------------------------------------------------------------- typed

    /// Typed JDogo: '!JDOGO/2 @doc' and a document, as every SDK writes it, or the older
    /// '!JDOGO/2 @mode TYPED' layout.
    func decodeTyped(_ text: String) throws -> JDogoValue {
        for marker in [typedDocMarker + "\n", typedDocMarker + "\r\n"] where text.utf8.starts(with: marker.utf8) {
            let rest = String(decoding: text.utf8.dropFirst(marker.utf8.count), as: UTF8.self)
            return try decodeDocument(rest, maxDepth: maxDepth, maxCollection: maxCollection, maxExpansion: maxExpansion)
        }
        var s = trimmed(text)
        if s.hasPrefix(typedV1Header) { s = trimmed(s.dropFirst(typedV1Header.count)) }
        if s.isEmpty || s == "null" || s == "~" { return .null }
        if s.hasPrefix("@list empty") { return .array([]) }
        if s.hasPrefix("@list nulls") {
            guard let r = s.range(of: "count="),
                let word = s[r.upperBound...].split(whereSeparator: \.isWhitespace).first
            else { return .array([]) }
            return try nulls(String(word))
        }
        let ls = lines(s)
        if ls[0].hasPrefix("@type ") { return try scalarOrList(trimmed(ls.dropFirst().joined(separator: "\n"))) }
        if !ls[0].hasPrefix("@fields ") { return try unescape(s, 1) }
        let names = split(trimmed(ls[0].dropFirst(8)), ",").map { trimmed($0.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)[0]) }
        return try rows(names, Array(ls.dropFirst()))
    }
}

private extension StringProtocol {
    func range(of needle: String) -> Range<Index>? {
        var i = startIndex
        while i < endIndex {
            if self[i...].hasPrefix(needle) { return i..<index(i, offsetBy: needle.count) }
            i = index(after: i)
        }
        return nil
    }
}
