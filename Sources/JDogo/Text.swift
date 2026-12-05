// Text rules shared by the encoders. Column choices count UTF-16 code units and classify one unit at a
// time, as Java and TypeScript strings do (spec 2.3 rule 2.5): a character outside the Basic
// Multilingual Plane is two units, neither of them a letter, digit or space.

@inline(__always) func isAsciiDigit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }

@inline(__always) func isSurrogate(_ u: UInt16) -> Bool { u >= 0xD800 && u <= 0xDFFF }

private func category(_ u: UInt16) -> Unicode.GeneralCategory? {
    isSurrogate(u) ? nil : Unicode.Scalar(u)?.properties.generalCategory
}

/// Java's Character.isLetter for one UTF-16 unit.
func isLetter16(_ u: UInt16) -> Bool {
    if u < 0x80 { return (u >= 0x41 && u <= 0x5A) || (u >= 0x61 && u <= 0x7A) }
    switch category(u) {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
    default: return false
    }
}

/// Java's Character.isDigit for one UTF-16 unit (Unicode Nd).
func isDigit16(_ u: UInt16) -> Bool {
    if u < 0x80 { return u >= 0x30 && u <= 0x39 }
    return category(u) == .decimalNumber
}

/// Java's Character.isWhitespace for one UTF-16 unit.
func isWhitespace16(_ u: UInt16) -> Bool {
    switch u {
    case 0x09...0x0D, 0x1C...0x1F, 0x20: return true
    case 0x00A0, 0x2007, 0x202F: return false
    case ..<0x80: return false
    default:
        switch category(u) {
        case .spaceSeparator, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }
}

// ------------------------------------------------------------------ quoting

/// Characters that end a bare value (and '(' ')' inside a wrapped object).
@inline(__always) func unsafeChar(_ c: UInt8, _ inWrap: Bool) -> Bool {
    switch c {
    case UInt8(ascii: ","), UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "{"), UInt8(ascii: "}"),
        UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: ";"):
        return true
    case UInt8(ascii: "("), UInt8(ascii: ")"):
        return inWrap
    default:
        return c < 0x20
    }
}

private let unsafeKeyChars = Set(",[]{}()\"\\;=:@?+^$".utf8)

/// A leading or trailing space or tab, which readers would drop around bare text.
func edgeSpace(_ s: String) -> Bool {
    let u = s.utf8
    let a = u.first!, b = u.last!
    return a == 0x20 || a == 0x09 || b == 0x20 || b == 0x09
}

/// Whether a dictionary entry, affix or row key must be quoted. An affix (`prefix` true) with '+', '$'
/// or '^' is quoted too, since the header reads a prefix up to '$' and a suffix up to '^'.
func needsQuoteRaw(_ s: String, _ inWrap: Bool, _ prefix: Bool) -> Bool {
    if s.isEmpty || edgeSpace(s) { return true }
    return s.utf8.contains { c in
        unsafeChar(c, inWrap) || (prefix && (c == UInt8(ascii: "+") || c == UInt8(ascii: "$") || c == UInt8(ascii: "^")))
    }
}

/// Whether a string value must be quoted so it reads back as the same string.
func needsQuoteValue(_ s: String, _ inWrap: Bool, _ top: Bool) -> Bool {
    if s.isEmpty || edgeSpace(s) { return true }
    // At the top level, text a reader would take for something else (spec 2.3 rule 7.3): a document header, a
    // byte-order mark (every reader drops it) or the typed marker.
    if top && (s.utf8.first == UInt8(ascii: "@") || s.unicodeScalars.first == "\u{FEFF}" || s.utf8.starts(with: "!JDOGO/".utf8)) {
        return true
    }
    if s.utf8.contains(where: { unsafeChar($0, inWrap) }) { return true }
    switch s {
    case "~", "^", "true", "false", "null": return true
    default: return looksNumeric(s)
    }
}

/// '-'?, ASCII digits, optional '.digits', at least one digit, optional exponent (Java
/// DocEscaper.looksNumeric). '.5' and '007' are numbers. Scans the UTF-8 bytes in place: it runs on every value.
func looksNumeric(_ s: String) -> Bool {
    var s = s
    return s.withUTF8 { u in
        let n = u.count
        guard n > 0, u[0] == UInt8(ascii: "-") || u[0] == UInt8(ascii: ".") || isAsciiDigit(u[0]) else { return false }
        var i = 0
        if u[i] == UInt8(ascii: "-") { i += 1 }
        let ds = i
        while i < n, isAsciiDigit(u[i]) { i += 1 }
        let intDigits = i - ds
        var frac = 0
        if i < n, u[i] == UInt8(ascii: ".") {
            i += 1
            let fs = i
            while i < n, isAsciiDigit(u[i]) { i += 1 }
            frac = i - fs
            if frac == 0 { return false }
        }
        if intDigits == 0 && frac == 0 { return false }
        if i < n, u[i] == UInt8(ascii: "e") || u[i] == UInt8(ascii: "E") {
            i += 1
            if i < n, u[i] == UInt8(ascii: "+") || u[i] == UInt8(ascii: "-") { i += 1 }
            let es = i
            while i < n, isAsciiDigit(u[i]) { i += 1 }
            if i == es { return false }
        }
        return i == n
    }
}

/// `s` as a JSON string literal: '\b' and '\f' by name, other control characters as lowercase
/// '\u00xx', everything else as it is (spec 2.3 rule 1.4).
func quote(_ s: String) -> String {
    var out = "\""
    out.reserveCapacity(s.utf8.count + 2)
    for u in s.unicodeScalars {
        switch u.value {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case ..<0x20: out += "\\u00" + (u.value < 0x10 ? "0" : "") + String(u.value, radix: 16)
        default: out.unicodeScalars.append(u)
        }
    }
    return out + "\""
}

func writeRawString(_ s: String, _ inWrap: Bool) -> String { needsQuoteRaw(s, inWrap, false) ? quote(s) : s }

func writeString(_ s: String, _ inWrap: Bool, _ top: Bool) -> String {
    needsQuoteValue(s, inWrap, top) ? quote(s) : s
}

func writeAffix(_ s: String) -> String { needsQuoteRaw(s, false, true) ? quote(s) : s }

func writeKey(_ k: String) -> String {
    if k.isEmpty || edgeSpace(k) { return quote(k) }
    return k.utf8.contains { $0 < 0x20 || unsafeKeyChars.contains($0) } ? quote(k) : k
}

// ------------------------------------------------------------------ lengths and token estimate

/// The length of `s` in UTF-16 code units.
@inline(__always) func len16(_ s: String) -> Int { s.utf16.count }

/// The Java codec's calibrated token estimate over UTF-16 units: a run of ASCII digits costs 1 per 3, a
/// run of letters 1 per 4 (at least 1), whitespace nothing, any other unit 1; a non-empty value costs at least
/// 1 in all. It reads the UTF-8 bytes in place; a character outside the BMP counts as its two surrogate units.
func tokenEstimate(_ s: String) -> Int {
    var s = s
    return s.withUTF8 { b in
        var tokens = 0, i = 0
        var run = 0, runLength = 0 // run: 1 digits, 2 letters
        let n = b.count
        @inline(__always) func endRun() {
            if run == 1 { tokens += (runLength + 2) / 3 } else if run == 2 { tokens += max(1, (runLength + 2) / 4) }
            run = 0
            runLength = 0
        }
        while i < n {
            let c = b[i]
            var scalar = UInt32(c)
            if c < 0x80 {
                i += 1
            } else if c < 0xE0 {
                scalar = (UInt32(c & 0x1F) << 6) | UInt32(b[i + 1] & 0x3F)
                i += 2
            } else if c < 0xF0 {
                scalar = (UInt32(c & 0x0F) << 12) | (UInt32(b[i + 1] & 0x3F) << 6) | UInt32(b[i + 2] & 0x3F)
                i += 3
            } else { // outside the BMP: two surrogate units
                endRun()
                tokens += 2
                i += 4
                continue
            }
            let u = UInt16(scalar)
            let kind = u >= 0x30 && u <= 0x39 ? 1 : (isLetter16(u) ? 2 : 0)
            if kind != 0 {
                if kind != run { endRun(); run = kind }
                runLength += 1
                continue
            }
            endRun()
            if !isWhitespace16(u) { tokens += 1 }
        }
        endRun()
        return n == 0 ? 0 : max(1, tokens) // as Java: a non-empty value costs at least one token (a lone space too)
    }
}

// ------------------------------------------------------------------ affixes

private let boundarySeparators = Set("_-:/.@#".utf16)

private func fromUnits<C: Collection>(_ units: C) -> String where C.Element == UInt16 {
    String(decoding: units, as: UTF16.self)
}

/// The Java codec's snapPrefix: the common prefix of every value, cut after its last separator, or after a
/// letter that every value follows with a digit ('ORD-' in 'ORD-1', 'v' in 'v12').
func snapPrefix(_ strs: [String]) -> String {
    guard let first = strs.first else { return "" }
    let units = strs.map { Array($0.utf16) }
    var lcp = Array(first.utf16)
    for s in units.dropFirst() {
        var k = 0
        let m = min(lcp.count, s.count)
        while k < m, lcp[k] == s[k] { k += 1 }
        if k == 0 { return "" }
        lcp.removeSubrange(k...)
    }
    var best = 0
    for (i, c) in lcp.enumerated() {
        if boundarySeparators.contains(c) {
            best = i + 1
        } else if isLetter16(c), units.allSatisfy({ $0.count > i + 1 && isDigit16($0[i + 1]) }) {
            best = i + 1
        }
    }
    if best > 0, lcp[best - 1] >= 0xD800, lcp[best - 1] <= 0xDBFF { best -= 1 } // never split a pair
    return fromUnits(lcp[..<best])
}

/// The Java codec's snapSuffix: the longest common suffix after the prefix, cut so that it starts at a
/// separator ('@company.internal', '/END'), never inside a word or number. `pfxLen` is in UTF-16 units.
func snapSuffix(_ strs: [String], _ pfxLen: Int) -> String {
    guard let first = strs.first, len16(first) > pfxLen else { return "" }
    let s0 = Array(first.utf16.dropFirst(pfxLen))
    var common = s0.count
    for v in strs.dropFirst() {
        let cur = Array(v.utf16)
        if cur.count <= pfxLen { return "" }
        var k = 0
        let m = min(common, cur.count - pfxLen)
        while k < m, s0[s0.count - 1 - k] == cur[cur.count - 1 - k] { k += 1 }
        common = k
        if common == 0 { return "" }
    }
    let tail = s0[(s0.count - common)...]
    guard let at = tail.firstIndex(where: boundarySeparators.contains) else { return "" }
    return fromUnits(tail[at...])
}

/// `s` without `pfx` and `sfx` (both counted in UTF-16 units); nil when they overlap.
func stripAffix(_ s: String, _ pfx: String, _ sfx: String) -> String? {
    let u = Array(s.utf16)
    let start = len16(pfx), end = u.count - len16(sfx)
    return start > end ? nil : fromUnits(u[start..<end])
}

/// `s` without a prefix and suffix it is known to have.
func inner(_ s: String, _ pfx: String, _ sfx: String) -> String {
    String(decoding: s.utf8.dropFirst(pfx.utf8.count).dropLast(sfx.utf8.count), as: UTF8.self)
}
