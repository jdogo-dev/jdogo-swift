// The document reader. It reads every document kind and any JSON text, and never falls back to a looser
// reading that invents values (spec 2.1 rule 10.4). It works on UTF-8 bytes: every structural character
// is ASCII, so no multi-byte character can be mistaken for one.

private let sp = UInt8(ascii: " "), tab = UInt8(ascii: "\t"), nl = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
private let comma = UInt8(ascii: ","), semi = UInt8(ascii: ";"), colon = UInt8(ascii: ":"), dq = UInt8(ascii: "\"")
private let tilde = UInt8(ascii: "~"), caret = UInt8(ascii: "^"), bslash = UInt8(ascii: "\\")
private let lbr = UInt8(ascii: "["), rbr = UInt8(ascii: "]"), lbrace = UInt8(ascii: "{"), rbrace = UInt8(ascii: "}")
private let lpar = UInt8(ascii: "("), rpar = UInt8(ascii: ")")

/// A value or an absent cell (as opposed to null).
private enum Cell {
    case absent
    case value(JDogoValue)
}

struct Cursor {
    let bytes: [UInt8]
    let maxDepth: Int
    let maxCollection: Int
    let maxExpansion: Int
    var expansion = 0
    var p = 0
    var depth = 0

    init(bytes: [UInt8], maxDepth: Int, maxCollection: Int, maxExpansion: Int = JDogo.maxExpansion) {
        self.bytes = bytes
        self.maxDepth = maxDepth
        self.maxCollection = maxCollection
        self.maxExpansion = maxExpansion
    }

    /// Counts a copied value (spec 2.3.2 rule 8.1) and fails past the expansion limit (rule 8.2).
    mutating func copy(_ size: Int) throws {
        expansion += size
        if expansion > maxExpansion {
            throw JDogoError.limit("Maximum expansion exceeded: more than \(maxExpansion) characters copied by constants, dictionaries, prefixes, suffixes and '^' cells")
        }
    }

    /// The length of bytes[start..<end] without the spaces and tabs at its end (rule 8.1: text as written).
    func writtenSize(_ start: Int, _ end: Int) -> Int {
        var e = end
        while e > start && (bytes[e - 1] == sp || bytes[e - 1] == tab) { e -= 1 }
        return e - start
    }

    var eof: Bool { p >= bytes.count }
    func peek() -> UInt8 { bytes[p] }
    func at(_ c: UInt8) -> Bool { p < bytes.count && bytes[p] == c }

    func fail(_ message: String) -> JDogoError { .syntax(offset: p, message: message) }

    func text(_ from: Int, _ to: Int) -> String { String(decoding: bytes[from..<to], as: UTF8.self) }

    mutating func expect(_ c: UInt8) throws {
        if c == nl, at(cr), p + 1 < bytes.count, bytes[p + 1] == nl { p += 1 } // Windows line endings
        guard at(c) else { throw fail("expected '\(Character(Unicode.Scalar(c)))'") }
        p += 1
    }

    mutating func enter() throws {
        depth += 1
        if depth > maxDepth { throw JDogoError.limit("Maximum deserialization depth exceeded: \(depth) > \(maxDepth)") }
    }

    mutating func leave() { depth -= 1 }

    func checkSize(_ n: Int) throws {
        if n >= maxCollection { throw JDogoError.limit("Maximum collection size exceeded") }
    }

    /// Skips spaces and tabs, and line breaks too when `newlines` (inside brackets), as JSON does.
    mutating func skipWS(_ newlines: Bool = false) {
        while p < bytes.count {
            let c = bytes[p]
            guard c == sp || c == tab || (newlines && (c == nl || c == cr)) else { return }
            p += 1
        }
    }

    func trimEnd(_ from: Int, _ to: Int) -> String {
        var e = to
        while e > from, bytes[e - 1] == sp || bytes[e - 1] == tab { e -= 1 }
        return text(from, e)
    }

    // ---------------------------------------------------------------- tokens

    mutating func parseQuoted() throws -> String {
        try expect(dq)
        let start = p
        // Usual case: no escape, so the string is the bytes as they are.
        while p < bytes.count, bytes[p] != dq, bytes[p] != bslash { p += 1 }
        if p < bytes.count, bytes[p] == dq {
            p += 1
            return text(start, p - 1)
        }
        var out: [UInt8] = Array(bytes[start..<p])
        while p < bytes.count {
            let c = bytes[p]
            p += 1
            if c == dq { return String(decoding: out, as: UTF8.self) }
            if c != bslash { // raw control characters are allowed, as in Java
                out.append(c)
                continue
            }
            guard p < bytes.count else { throw fail("unterminated string escape") }
            let esc = bytes[p]
            p += 1
            switch esc {
            case dq, bslash, UInt8(ascii: "/"): out.append(esc)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"): out.append(contentsOf: String(Character(try unicodeEscape())).utf8)
            default: throw fail("invalid escape \\\(Character(Unicode.Scalar(esc)))") // only JSON escapes
            }
        }
        throw fail("unterminated quoted string")
    }

    /// The 4 hex digits after '\u', joining a surrogate pair. A lone surrogate, which a Swift string
    /// cannot hold, becomes U+FFFD.
    mutating func unicodeEscape() throws -> Unicode.Scalar {
        let hi = try hex4()
        if (0xD800...0xDBFF).contains(hi), at(bslash), p + 1 < bytes.count, bytes[p + 1] == UInt8(ascii: "u") {
            let save = p
            p += 2
            let lo = try hex4()
            if (0xDC00...0xDFFF).contains(lo) {
                return Unicode.Scalar(0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00))!
            }
            p = save
        }
        return Unicode.Scalar(hi) ?? "\u{FFFD}"
    }

    mutating func hex4() throws -> UInt32 {
        guard p + 4 <= bytes.count else { throw fail("invalid unicode escape") }
        var n: UInt32 = 0
        for c in bytes[p..<(p + 4)] {
            guard let d = Character(Unicode.Scalar(c)).hexDigitValue else { throw fail("invalid unicode escape") }
            n = n * 16 + UInt32(d)
        }
        p += 4
        return n
    }

    /// Reads up to a structural character (a dictionary index or difference cell).
    mutating func parseToken(_ inWrap: Bool) -> String {
        let start = p
        while p < bytes.count {
            let c = bytes[p]
            if c == comma || c == nl || c == cr || c == lbr || c == rbr || c == lbrace || c == rbrace || c == colon
                || c == semi || (inWrap && (c == lpar || c == rpar))
            {
                break
            }
            p += 1
        }
        return trimEnd(start, p)
    }

    /// A bare value runs to the next ',', ']', '}', ';' or line end (and ')' inside a wrap), as in Java:
    /// ':' and brackets inside it are text (timestamps, URLs).
    mutating func parseValueToken(_ inWrap: Bool) -> String {
        let start = p
        while p < bytes.count, !endsValue(bytes[p], inWrap) { p += 1 }
        return trimEnd(start, p)
    }

    // ---------------------------------------------------------------- inline values

    /// One value, with the whitespace around it skipped (line breaks too when `newlines`).
    fileprivate mutating func parseValue(_ inWrap: Bool, newlines: Bool = false) throws -> Cell {
        skipWS(newlines)
        let v = try parseValueRaw(inWrap)
        if case .value = v { skipWS(newlines) }
        return v
    }

    fileprivate mutating func parseValueRaw(_ inWrap: Bool) throws -> Cell {
        if eof || endsValue(peek(), inWrap) { return .absent }
        switch peek() {
        case dq: return .value(.string(try parseQuoted()))
        case lbr: return .value(.array(try parseList(inWrap)))
        case lbrace: return .value(.object(try parseObject(inWrap)))
        default: return .value(try scalar(parseValueToken(inWrap)))
        }
    }

    mutating func parseList(_ inWrap: Bool) throws -> [JDogoValue] {
        try enter()
        p += 1
        var list: [JDogoValue] = []
        skipWS(true)
        while !eof && peek() != rbr {
            try checkSize(list.count)
            guard case .value(let v) = try parseValueRaw(inWrap) else { throw fail("empty array element") }
            list.append(v)
            skipWS(true)
            if at(semi) || at(comma) {
                p += 1
                skipWS(true)
                if at(rbr) { throw fail("empty array element") } // a trailing comma, as Java rejects it
                continue
            }
            break
        }
        try expect(rbr)
        leave()
        return list
    }

    mutating func parseObject(_ inWrap: Bool) throws -> JDogoObject {
        try enter()
        p += 1
        var obj = JDogoObject()
        skipWS(true)
        while !eof && peek() != rbrace {
            let key: String
            if peek() == dq {
                key = try parseQuoted()
                skipWS(true)
            } else {
                let start = p // as Java: an unquoted key runs to the ':'
                while !eof && peek() != colon { p += 1 }
                var e = p
                while e > start, [sp, tab, cr, nl].contains(bytes[e - 1]) { e -= 1 }
                key = text(start, e)
            }
            try expect(colon)
            skipWS(true)
            guard case .value(let v) = try parseValueRaw(inWrap) else { throw fail("empty object value") }
            obj[key] = v
            skipWS(true)
            if at(comma) {
                p += 1
                skipWS(true)
                if at(rbrace) { throw fail("trailing comma in object") }
                continue
            }
            break
        }
        try expect(rbrace)
        leave()
        return obj
    }

    /// A bare token: '~' and 'null' are null, 'true' and 'false' booleans, a number (spec 2.1 rule 5) an
    /// int, big integer or double, and anything else text.
    func scalar(_ tok: String) throws -> JDogoValue {
        switch tok {
        case "~", "null": return .null
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return looksNumeric(tok) ? try number(tok) : .string(tok)
        }
    }

    func number(_ tok: String) throws -> JDogoValue {
        // Too large for a 64-bit double: an error, not Infinity (spec 2.1 rule 5.5).
        guard let v = numberValue(tok) else { throw fail("number out of range: \(tok.prefix(40))") }
        return v
    }

    // ---------------------------------------------------------------- the header

    mutating func parseSpecs() throws -> [Field] {
        try enter()
        var fields: [Field] = []
        repeat {
            if !fields.isEmpty { p += 1 }
            fields.append(try parseSpec())
        } while at(comma)
        leave()
        return fields
    }

    mutating func parseSpec() throws -> Field {
        skipWS()
        let name: String
        if at(dq) {
            name = try parseQuoted()
            skipWS()
        } else {
            let start = p
            while !eof, !"{[?=@+^$,}\n\r".utf8.contains(peek()) { p += 1 }
            name = trimEnd(start, p)
            if name.isEmpty { throw fail("expected a field name") } // an empty name is written as ""
        }
        let f = Field(name)
        if eof { return f }
        switch peek() {
        case lbrace:
            p += 1
            (f.kind, f.sub) = (.obj, try parseSpecs())
            try expect(rbrace)
        case UInt8(ascii: "?"):
            p += 1
            try expect(lbrace)
            (f.kind, f.wrapped, f.sub) = (.obj, true, try parseSpecs())
            try expect(rbrace)
        case lbr:
            p += 1
            try expect(rbr)
            if at(UInt8(ascii: "?")) {
                p += 1
                f.wrapped = true
            }
            try expect(lbrace)
            (f.kind, f.sub) = (.arr, try parseSpecs())
            try expect(rbrace)
        case UInt8(ascii: "="):
            p += 1
            skipWS()
            let start = p
            guard case .value(let v) = try parseValueRaw(false) else { throw fail("empty constant") }
            f.constSize = writtenSize(start, p)
            skipWS()
            (f.kind, f.constVal) = (.constant, v)
        case UInt8(ascii: "@"):
            p += 1
            f.kind = .dict
            repeat {
                if !f.dict.isEmpty { p += 1 }
                // Read like Java's readRaw: up to , ] } ; or the line end; ':' and brackets are text.
                let start = p
                f.dict.append(at(dq) ? try parseQuoted() : parseValueToken(false))
                f.dictSizes.append(writtenSize(start, p))
            } while at(semi)
        case caret, UInt8(ascii: "$"), UInt8(ascii: "+"):
            try parseModifiers(f)
        default:
            break
        }
        return f
    }

    /// ^prefix, $suffix and + (differences) in any order, or '+t' / '+t3' alone.
    mutating func parseModifiers(_ f: Field) throws {
        let modifiers = "^$+".utf8
        while !eof, modifiers.contains(peek()) {
            let mod = peek()
            p += 1
            if mod == UInt8(ascii: "+") {
                if at(UInt8(ascii: "t")) {
                    if f.kind == .affix { throw fail("'+t' cannot follow a prefix or suffix") }
                    p += 1
                    f.timeUnit = unitSeconds
                    if at(UInt8(ascii: "3")) {
                        p += 1
                        f.timeUnit = unitMillis
                    }
                    (f.kind, f.delta) = (.time, true)
                    if !eof, modifiers.contains(peek()) { throw fail("'+t' takes no other modifier") }
                    return
                }
                if f.kind != .affix { f.kind = .delta }
                f.delta = true
                continue
            }
            f.kind = .affix
            let val: String
            let affixStart = p
            if at(dq) {
                val = try parseQuoted()
            } else {
                let stop = (mod == caret ? "+,}\n\r;$" : "+,}\n\r;^").utf8
                let start = p
                while !eof, !stop.contains(peek()) { p += 1 }
                val = trimEnd(start, p)
            }
            f.affixSize += writtenSize(affixStart, p)
            if mod == caret { f.prefix = val } else { f.suffix = val }
        }
    }

    // ---------------------------------------------------------------- rows

    var atCellEnd: Bool { eof || peek() == comma || peek() == nl || peek() == cr }

    /// Reads one row's cells into `target`; `started` says whether a cell came before on this line.
    mutating func parseFields(_ fields: [Field], _ target: inout JDogoObject, _ started: inout Bool, _ inWrap: Bool) throws {
        for f in fields {
            if f.kind == .constant {
                try copy(f.constSize)
                target[f.name] = f.constVal // values are copied, so rows never share one
                continue
            }
            if f.kind == .obj && !f.wrapped {
                // An unwrapped object writes no separator of its own: its fields are cells of this row.
                var sub = JDogoObject()
                try parseFields(f.sub, &sub, &started, inWrap)
                target[f.name] = .object(sub)
                continue
            }
            if started {
                skipWS()
                try expect(comma) // every cell after the first needs its ',', so a cut-off row is an error
            }
            started = true
            skipWS()
            switch f.kind {
            case .obj:
                if atCellEnd {
                } else if peek() == tilde {
                    p += 1
                    target[f.name] = .null
                } else if peek() == lpar {
                    p += 1
                    var sub = JDogoObject(), s = false
                    try parseFields(f.sub, &sub, &s, true)
                    try expect(rpar)
                    target[f.name] = .object(sub)
                }
            case .arr:
                if atCellEnd {
                } else if peek() == tilde {
                    p += 1
                    target[f.name] = .null
                } else if peek() == lbr {
                    p += 1
                    target[f.name] = .array(try parseItems(f, inWrap))
                }
            default:
                // An empty cell (field absent) ends at ',' or the line, or at ';' / ']' inside a list item
                // and ')' inside a wrap.
                if atCellEnd || peek() == semi || peek() == rbr || (inWrap && peek() == rpar) { continue }
                if case .value(let v) = try parseLeaf(f, inWrap) { target[f.name] = v }
            }
        }
        skipWS()
    }

    /// A list-of-objects cell after its '[': '[]' is empty; otherwise one item per ';'. A wrapped item is
    /// '(...)' or '~'; an unwrapped item may be empty.
    mutating func parseItems(_ f: Field, _ inWrap: Bool) throws -> [JDogoValue] {
        var list: [JDogoValue] = []
        if at(rbr) {
            p += 1
            return list
        }
        while true {
            try checkSize(list.count)
            if f.wrapped && at(tilde) {
                p += 1
                list.append(.null)
            } else {
                if f.wrapped { try expect(lpar) }
                var sub = JDogoObject(), s = false
                try parseFields(f.sub, &sub, &s, f.wrapped || inWrap)
                if f.wrapped { try expect(rpar) }
                list.append(.object(sub))
            }
            if at(semi) {
                p += 1
                continue
            }
            try expect(rbr)
            return list
        }
    }

    fileprivate mutating func parseLeaf(_ f: Field, _ inWrap: Bool) throws -> Cell {
        switch f.kind {
        case .dict:
            let tok = parseToken(inWrap)
            guard tok.utf8.allSatisfy(isAsciiDigit), let i = Int(tok), i < f.dict.count else {
                throw fail("dictionary index out of range: \"\(tok)\"") // an error, not a value, as in Java
            }
            try copy(f.dictSizes[i])
            return .value(.string(f.dict[i]))
        case .affix:
            if at(tilde) {
                p += 1
                return .value(.null)
            }
            try copy(f.affixSize)
            if f.delta { return .value(.string(f.prefix + String(try runningValue(f, inWrap)) + f.suffix)) }
            let mid = at(dq) ? try parseQuoted() : parseValueToken(inWrap)
            return .value(.string(f.prefix + mid + f.suffix))
        case .delta:
            return .value(.int(try runningValue(f, inWrap)))
        case .time:
            let cur = try deltaSum(f, inWrap)
            guard let text = formatTimestamp(f.timeUnit, cur) else { throw fail("timestamp out of range") }
            f.prev = cur
            return .value(.string(text))
        default:
            break
        }
        if !inWrap && peek() == caret {
            var q = p + 1
            while q < bytes.count, bytes[q] == sp || bytes[q] == tab { q += 1 }
            if q >= bytes.count || ",]};\n\r".utf8.contains(bytes[q]) {
                p += 1
                try copy(f.prevSize)
                return .value(f.prevVal ?? .null)
            }
        }
        let cellStart = p
        let v = try parseValueRaw(inWrap) // parseFields has skipped the spaces before the cell
        if case .value(let x) = v {
            f.prevVal = x
            f.prevSize = writtenSize(cellStart, p)
            skipWS()
        }
        return v
    }

    mutating func runningValue(_ f: Field, _ inWrap: Bool) throws -> Int64 {
        let cur = try deltaSum(f, inWrap)
        f.prev = cur
        return cur
    }

    /// A difference ('-'? and ASCII digits, as Java reads it) added to the running value; outside 64 bits
    /// is an error.
    mutating func deltaSum(_ f: Field, _ inWrap: Bool) throws -> Int64 {
        let tok = parseToken(inWrap)
        guard isIntegerToken(tok) else { throw fail("expected integer, got \"\(tok.prefix(40))\"") }
        guard let diff = Int64(tok) else { throw fail("integer out of range") }
        guard let prev = f.prev else { return diff }
        let (cur, overflow) = prev.addingReportingOverflow(diff)
        if overflow { throw fail("integer out of range") }
        return cur
    }

    // ---------------------------------------------------------------- record lines ('@:')

    mutating func readHybridScalar(_ denseCell: Bool) throws -> JDogoValue {
        if eof { throw fail("missing value") }
        let c = peek()
        if c == dq { return .string(try parseQuoted()) }
        if !denseCell && (c == lbrace || c == lbr) {
            // Ends at the bracket: the space after it separates the next field (spec 2.3 rule 7.1).
            guard case .value(let v) = try parseValueRaw(false) else { throw fail("missing value") }
            return v
        }
        let start = p
        while !eof {
            let x = peek()
            if x == sp || x == nl || (denseCell && x == comma) { break }
            p += 1
        }
        let tok = text(start, p)
        switch tok {
        case "": throw fail("empty value")
        case "~": return .null
        case "true": return .bool(true)
        case "false": return .bool(false)
        default: return isJSONNumberToken(tok) ? try number(tok) : .string(tok)
        }
    }

    mutating func decodeHybrid() throws -> JDogoValue {
        p = 2
        var dense: [String] = []
        while !eof && peek() != nl {
            let start = p
            while !eof && peek() != comma && peek() != nl { p += 1 }
            dense.append(text(start, p))
            if at(comma) { p += 1 }
        }
        var rows: [JDogoValue] = []
        while !eof {
            try expect(nl)
            try checkSize(rows.count)
            var row = JDogoObject()
            for (i, name) in dense.enumerated() {
                if i > 0 { try expect(comma) }
                row[name] = try readHybridScalar(true)
            }
            var first = dense.isEmpty
            while !eof && peek() != nl {
                if !first { try expect(sp) }
                first = false
                let start = p
                while !eof && peek() != UInt8(ascii: "=") && peek() != sp && peek() != nl { p += 1 }
                if p == start { throw fail("empty field name") }
                let key = text(start, p)
                try expect(UInt8(ascii: "="))
                row[key] = try readHybridScalar(false)
            }
            rows.append(.object(row))
        }
        return .array(rows)
    }

    mutating func decodeMatrix() throws -> JDogoValue {
        p = 3
        var rows: [JDogoValue] = []
        while !eof {
            try expect(nl)
            try checkSize(rows.count)
            var row: [JDogoValue] = []
            repeat {
                if !row.isEmpty { p += 1 }
                guard case .value(let v) = try parseValue(false) else { throw fail("empty matrix cell") }
                row.append(v)
            } while at(comma)
            rows.append(.array(row))
        }
        return .array(rows)
    }
}

@inline(__always) private func endsValue(_ c: UInt8, _ inWrap: Bool) -> Bool {
    c == comma || c == nl || c == cr || c == rbr || c == rbrace || c == semi || (inWrap && c == rpar)
}

/// Reads a JDogo document (which includes any JSON text). Empty or whitespace-only text reads as null.
func decodeDocument(_ text: String, maxDepth: Int, maxCollection: Int, maxExpansion: Int = JDogo.maxExpansion) throws -> JDogoValue {
    var bytes = Array(text.utf8)
    if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { bytes.removeFirst(3) } // a byte-order mark is not part of the document
    while let last = bytes.last, last == nl || last == cr { bytes.removeLast() }
    guard let firstChar = bytes.first(where: { ![sp, tab, nl, cr].contains($0) }) else { return .null }
    var c = Cursor(bytes: bytes, maxDepth: maxDepth, maxCollection: maxCollection, maxExpansion: maxExpansion)
    if firstChar != UInt8(ascii: "@") {
        guard case .value(let v) = try c.parseValue(false, newlines: true) else { throw c.fail("empty value") }
        if !c.eof { throw c.fail("unexpected trailing data") }
        return v
    }
    let rest = bytes.dropFirst()
    if rest.starts(with: ":".utf8) { return try c.decodeHybrid() }
    if rest.starts(with: "[]".utf8) { return try c.decodeMatrix() }
    if rest.starts(with: "=".utf8) {
        c.p = 2
        let fields = try c.parseSpecs()
        if c.eof { throw c.fail("a single-object document ('@=') needs its row") } // '{}' is written inline
        try c.expect(nl)
        var obj = JDogoObject(capacity: fields.count), started = false
        try c.parseFields(fields, &obj, &started, false)
        if !c.eof { throw c.fail("unexpected trailing data") } // nothing may follow the one row
        return .object(obj)
    }
    if rest.starts(with: "{}".utf8) {
        c.p = 3
        let fields = try c.parseSpecs()
        var out = JDogoObject()
        while !c.eof {
            try c.expect(nl)
            try c.checkSize(out.count)
            c.skipWS()
            let key = c.at(dq) ? try c.parseQuoted() : c.parseValueToken(false) // ':' is text, as in Java
            var row = JDogoObject(capacity: fields.count), started = true
            try c.parseFields(fields, &row, &started, false)
            out[key] = .object(row)
        }
        return .object(out)
    }
    c.p = 1
    let fields = try c.parseSpecs()
    fields.forEach { $0.reset() }
    var rows: [JDogoValue] = []
    while !c.eof {
        try c.expect(nl)
        try c.checkSize(rows.count)
        var row = JDogoObject(capacity: fields.count), started = false
        try c.parseFields(fields, &row, &started, false)
        rows.append(.object(row))
    }
    return .array(rows)
}
