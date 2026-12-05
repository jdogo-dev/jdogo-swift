// The readable encoder (Java DocCodec.encodeLegibleKeys, Python encode_readable, TypeScript
// encodeReadable): full key names and values, no differences, dictionaries or ditto marks. Columns may
// still hoist a shared prefix or suffix, and wide sparse rows use '@:' record lines (spec 2.3 rule 3.2).
// Every reader decodes it.

private final class Options {
    let nest: Bool
    let question: String?
    var sawNested = false

    init(nest: Bool, question: String?) {
        self.nest = nest
        self.question = question
    }
}

// ------------------------------------------------------------------ values

func appendReadable(_ out: inout String, _ v: JDogoValue, _ inWrap: Bool, _ top: Bool) {
    switch v {
    case .double(let d): out += javaDouble(d)
    case .array(let items):
        out += "["
        for (i, e) in items.enumerated() {
            if i > 0 { out += "," }
            appendReadable(&out, e, inWrap, false)
        }
        out += "]"
    case .object(let o):
        out += "{"
        var first = true
        o.forEach { k, e in
            if !first { out += "," }
            first = false
            out += writeKey(k)
            out += ":"
            appendReadable(&out, e, inWrap, false)
        }
        out += "}"
    default: appendInline(&out, v, inWrap, top) // null, booleans, integers and strings as in compact documents
    }
}

private func readableInline(_ v: JDogoValue, _ inWrap: Bool, _ top: Bool) -> String {
    var out = ""
    appendReadable(&out, v, inWrap, top)
    return out
}

/// java.util.Objects.equals for parsed JSON: 1 and 1.0 differ, NaN equals NaN, 0.0 and -0.0 differ, and
/// objects compare by keys regardless of order.
private func javaEquals(_ a: JDogoValue, _ b: JDogoValue) -> Bool {
    switch (a, b) {
    case (.double(let x), .double(let y)): return x.isNaN ? y.isNaN : x == y && x.sign == y.sign
    case (.int, .int), (.bigInt, .bigInt), (.int, .bigInt), (.bigInt, .int): return compareNumbers(a, b) == 0
    case (.array(let x), .array(let y)): return x.count == y.count && zip(x, y).allSatisfy(javaEquals)
    case (.object(let x), .object(let y)):
        return x.count == y.count && x.entries.allSatisfy { e in y[e.key].map { javaEquals(e.value, $0) } ?? false }
    default: return sameValue(a, b)
    }
}

// ------------------------------------------------------------------ shape

/// The column order, and whether every row has exactly those keys in that order; nil if rows disagree.
private func keyShape(_ maps: [JDogoObject]) -> (keys: [String], uniform: Bool)? {
    guard let first = maps.first?.keys else { return ([], true) }
    if maps.dropFirst().allSatisfy({ $0.keys.count == first.count && zip($0.keys, first).allSatisfy(same) }) {
        return (first, true)
    }
    return columnOrder(maps).map { ($0, false) }
}

private func readableFields(_ maps: [JDogoObject], _ o: Options) -> [Field]? {
    keyShape(maps).flatMap { readableFields(maps, o, $0.keys, $0.uniform) }
}

private func readableFields(_ maps: [JDogoObject], _ o: Options, _ keys: [String], _ uniform: Bool) -> [Field]? {
    if keys.isEmpty { return nil }
    // Uniform rows: column forms come from a sample, then are checked against the other rows.
    let sample = uniform && maps.count > 64 ? 64 : maps.count
    let fields = keys.enumerated().map { i, k -> Field in
        let f = readableField(k, maps[..<sample], o, i == 0)
        for m in maps[sample...] {
            let v = m[k] ?? .null
            if f.kind == .constant && !javaEquals(f.constVal, v) {
                (f.kind, f.constVal) = (.any, .null)
                break
            }
            if f.kind == .affix {
                guard case .string(let s) = v, s.utf8.starts(with: f.prefix.utf8), s.utf8.reversed().starts(with: f.suffix.utf8.reversed())
                else {
                    (f.kind, f.prefix, f.suffix) = (.any, "", "")
                    break
                }
            }
        }
        return f
    }
    collapseGuard(fields, keys, maps, compact: false)
    return fields
}

private func readableField(_ name: String, _ rows: ArraySlice<JDogoObject>, _ o: Options, _ isFirst: Bool) -> Field {
    var hasAbsent = false, hasNull = false, complex = false, seen = false
    var present: [JDogoValue] = [], nonNull: [JDogoValue] = []
    for m in rows {
        guard let v = m[name] else { hasAbsent = true; continue }
        present.append(v)
        if v.isNull { hasNull = true; continue }
        nonNull.append(v)
        if !seen {
            seen = true
            complex = v.arrayValue != nil || v.objectValue != nil
        }
    }
    let f = Field(name)
    if !complex && o.nest {
        if !hasAbsent && rows.count >= 2 { optimize(f, present, o, isFirst) }
        return f
    }
    if o.nest && !nonNull.isEmpty {
        if let objs = asObjects(nonNull) {
            if let sub = readableFields(objs, o), !sub.isEmpty {
                o.sawNested = true
                (f.kind, f.sub, f.wrapped) = (.obj, sub, hasAbsent || hasNull)
                return f
            }
        } else if nonNull.allSatisfy({ $0.arrayValue != nil }) {
            var items: [JDogoObject] = [], nullItem = false, bad = false
            for e in nonNull.flatMap({ $0.arrayValue! }) {
                switch e {
                case .null: nullItem = true
                case .object(let obj): items.append(obj)
                default: bad = true
                }
                if bad { break }
            }
            if !bad, !items.isEmpty, let sub = readableFields(items, o), !sub.isEmpty {
                o.sawNested = true
                (f.kind, f.sub, f.wrapped) = (.arr, sub, nullItem || cellCount(sub) <= 1)
                return f
            }
        }
    }
    if !hasAbsent && present.count >= 2 { optimize(f, present, o, isFirst) }
    return f
}

// ------------------------------------------------------------------ prefixes and suffixes

private func tokens(_ s: String) -> Int { s.isEmpty ? 0 : max(1, tokenEstimate(s)) }

private func readableCost(_ s: String) -> Int { s.isEmpty ? 1 : tokens(s) + (needsQuoteRaw(s, false, false) ? 2 : 0) }

private func isIdentifierColumn(_ name: String, _ vals: [String], _ isFirst: Bool) -> Bool {
    let lower = name.lowercased()
    if ["id", "key", "uuid", "ref", "sku"].contains(lower) || ["_id", "_key", "_uuid", "_ref"].contains(where: lower.hasSuffix) {
        return true
    }
    return isFirst && !vals.isEmpty && Set(vals.map(ExactString.init)).count == vals.count
}

/// Whether the question quotes one of the values as a whole word; such columns stay verbatim so a model
/// can match them.
private func quotedByQuestion(_ vals: [String], _ question: String?) -> Bool {
    guard let question, !question.isEmpty else { return false }
    let q = Array(question.utf16)
    var seen = Set<ExactString>()
    for s in vals where len16(s) >= 2 && seen.insert(ExactString(s)).inserted {
        let needle = Array(s.utf16)
        var at = 0
        while at + needle.count <= q.count {
            if q[at] == needle[0] && q[at..<(at + needle.count)].elementsEqual(needle) {
                let end = at + needle.count
                let leftOk = at == 0 || !(isLetter16(q[at - 1]) || isDigit16(q[at - 1]))
                let rightOk = end == q.count || !(isLetter16(q[end]) || isDigit16(q[end]))
                if leftOk && rightOk { return true }
            }
            at += 1
        }
        if seen.count > 2000 { break }
    }
    return false
}

private func isBareNumber(_ s: String) -> Bool {
    var digit = false
    for c in s.utf8 {
        if isAsciiDigit(c) { digit = true } else if c != UInt8(ascii: ".") && c != UInt8(ascii: "-") && c != UInt8(ascii: "+") { return false }
    }
    return digit
}

/// Whether removing the affixes leaves a bare number in at least half the values. Models then read the
/// column as numbers, so the affix is not hoisted.
private func strippingLeavesBareNumbers(_ vals: [String], _ pfx: String, _ sfx: String) -> Bool {
    let need = len16(pfx) + len16(sfx)
    let numeric = vals.filter { len16($0) >= need && isBareNumber(inner($0, pfx, sfx)) }.count
    return !vals.isEmpty && numeric * 2 >= vals.count
}

/// Dates and timestamps: `\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:\d{2})?)?`.
private func isISODateTime(_ s: String) -> Bool {
    let u = Array(s.utf8)
    var i = 0
    func digits(_ n: Int) -> Bool {
        guard i + n <= u.count, u[i..<(i + n)].allSatisfy(isAsciiDigit) else { return false }
        i += n
        return true
    }
    func char(_ c: Character) -> Bool {
        guard i < u.count, u[i] == c.asciiValue! else { return false }
        i += 1
        return true
    }
    guard digits(4), char("-"), digits(2), char("-"), digits(2) else { return false }
    if i == u.count { return true }
    guard char("T"), digits(2), char(":"), digits(2) else { return false }
    if char(":") {
        guard digits(2) else { return false }
        if char(".") {
            guard digits(1) else { return false }
            while i < u.count, isAsciiDigit(u[i]) { i += 1 }
        }
    }
    if i == u.count { return true }
    if char("Z") { return i == u.count }
    guard char("+") || char("-"), digits(2), char(":"), digits(2) else { return false }
    return i == u.count
}

private func optimize(_ f: Field, _ vals: [JDogoValue], _ o: Options, _ isFirst: Bool) {
    f.trimIntegral = true
    let first = vals[0]
    if vals.allSatisfy({ javaEquals(first, $0) }) {
        (f.kind, f.constVal) = (.constant, first)
        return
    }
    let strs = vals.compactMap(\.stringValue)
    guard strs.count == vals.count else { return }
    // Dates and timestamps stay whole: a model compares them with the times a question names.
    let ident = isIdentifierColumn(f.name, strs, isFirst) || quotedByQuestion(strs, o.question) || strs.allSatisfy(isISODateTime)
    if ident || strs.count < 3 { return }
    var pfx = snapPrefix(strs)
    var sfx = snapSuffix(strs, len16(pfx))
    if (!pfx.isEmpty || !sfx.isEmpty) && strippingLeavesBareNumbers(strs, pfx, sfx) {
        if !sfx.isEmpty && !strippingLeavesBareNumbers(strs, "", sfx) {
            pfx = ""
        } else if !pfx.isEmpty && !sfx.isEmpty && !strippingLeavesBareNumbers(strs, pfx, "") {
            sfx = ""
        } else {
            (pfx, sfx) = ("", "")
        }
    }
    if len16(pfx) < 2 && len16(sfx) < 2 { return }
    let plain = strs.reduce(0) { $0 + readableCost($1) }
    var cost = (pfx.isEmpty ? 0 : tokens(writeAffix(pfx)) + 1) + (sfx.isEmpty ? 0 : tokens(writeAffix(sfx)) + 1)
    cost += strs.reduce(0) { $0 + readableCost(inner($1, pfx, sfx)) }
    if Double(cost) < Double(plain) * 0.95 { (f.kind, f.prefix, f.suffix) = (.affix, pfx, sfx) }
}

// ------------------------------------------------------------------ writers

private func writeSpecs(_ out: inout String, _ fields: [Field]) {
    for (i, f) in fields.enumerated() {
        if i > 0 { out += "," }
        out += writeKey(f.name)
        switch f.kind {
        case .obj, .arr:
            out += (f.kind == .arr ? "[]" : "") + (f.wrapped ? "?{" : "{")
            writeSpecs(&out, f.sub)
            out += "}"
        case .constant:
            out += "="
            appendReadable(&out, f.constVal, false, false)
        case .affix:
            if !f.prefix.isEmpty { out += "^" + writeAffix(f.prefix) }
            if !f.suffix.isEmpty { out += "$" + writeAffix(f.suffix) }
        default: break
        }
    }
}

private func writeLeaf(_ f: Field, _ v: JDogoValue, _ inWrap: Bool) -> String {
    if f.kind == .affix {
        guard case .string(let s) = v else { return "~" }
        if f.prefix.utf8.count + f.suffix.utf8.count > s.utf8.count { return writeRawString(s, inWrap) }
        let mid = inner(s, f.prefix, f.suffix)
        // A bare leading '~' or '^' reads as null or ditto (spec 2.3 rule 7.2).
        if mid.utf8.first == UInt8(ascii: "~") || mid.utf8.first == UInt8(ascii: "^") { return quote(mid) }
        return writeRawString(mid, inWrap)
    }
    if case .double(let d) = v, f.trimIntegral, wholeUnder1e15(d), !(d == 0 && d.sign == .minus) {
        return String(Int64(d))
    }
    return readableInline(v, inWrap, false)
}

@discardableResult
private func writeFields(_ out: inout String, _ fields: [Field], _ m: JDogoObject?, _ started0: Bool, _ inWrap: Bool) -> Bool {
    var started = started0
    for f in fields where f.kind != .constant {
        let v = m?[f.name]
        if f.kind == .obj && !f.wrapped {
            started = writeFields(&out, f.sub, v?.objectValue, started, inWrap)
            continue
        }
        if started { out += "," }
        started = true
        guard let v else { continue }
        switch (f.kind, v) {
        case (.obj, .null), (.arr, .null):
            out += "~"
        case (.obj, .object(let obj)):
            out += "("
            writeFields(&out, f.sub, obj, false, true)
            out += ")"
        case (.arr, .array(let items)):
            out += "["
            for (i, e) in items.enumerated() {
                if i > 0 { out += ";" }
                if !f.wrapped {
                    writeFields(&out, f.sub, e.objectValue, false, inWrap)
                } else if let obj = e.objectValue {
                    out += "("
                    writeFields(&out, f.sub, obj, false, true)
                    out += ")"
                } else {
                    out += "~"
                }
            }
            out += "]"
        default:
            out += writeLeaf(f, v, inWrap)
        }
    }
    return started
}

private func table(_ lead: String, _ fields: [Field], _ rows: [JDogoObject], _ keys: [String]?, _ uniform: Bool) -> String? {
    var out = lead
    writeSpecs(&out, fields)
    if keys == nil && uniform && fields.allSatisfy({ $0.kind != .obj && $0.kind != .arr }) {
        let live = fields.filter { $0.kind != .constant }
        for m in rows {
            out += "\n" + live.map { writeLeaf($0, m[$0.name] ?? .null, false) }.joined(separator: ",")
        }
        return out
    }
    for (r, m) in rows.enumerated() {
        out += "\n"
        let mark = out.utf8.count
        var started = false
        if let keys {
            out += writeRawString(keys[r], false)
            started = true
        }
        writeFields(&out, fields, m, started, false)
        if out.utf8.count == mark { return nil }
    }
    return out
}

private func readableWith(_ v: JDogoValue, _ o: Options) -> String? {
    switch v {
    case .array(let items):
        if items.isEmpty { return nil }
        if let maps = asObjects(items) {
            guard let shape = keyShape(maps), !shape.keys.isEmpty,
                let fields = readableFields(maps, o, shape.keys, shape.uniform), cellCount(fields) > 0
            else { return nil }
            return table("@", fields, maps, nil, shape.uniform)
        }
        if items.count >= 2 && items.allSatisfy({ $0.arrayValue != nil }) {
            return encodeMatrix(items) { appendReadable(&$0, $1, false, false) }
        }
        return nil
    case .object(let obj):
        if obj.isEmpty { return nil }
        if obj.count >= 2, let maps = asObjects(obj.orderedValues), let shape = keyShape(maps), !shape.keys.isEmpty,
            let fields = readableFields(maps, o, shape.keys, shape.uniform), cellCount(fields) > 0
        {
            return table("@{}", fields, maps, obj.keys, shape.uniform)
        }
        guard let shape = keyShape([obj]), !shape.keys.isEmpty,
            let fields = readableFields([obj], o, shape.keys, shape.uniform), cellCount(fields) > 0
        else { return nil }
        return table("@=", fields, [obj], nil, shape.uniform)
    default:
        return nil
    }
}

// ------------------------------------------------------------------ record lines ('@:')

private func isHybridScalar(_ v: JDogoValue) -> Bool { v.arrayValue == nil && v.objectValue == nil }

private func isHybridName(_ k: String) -> Bool {
    let u = Array(k.utf8)
    func letter(_ c: UInt8) -> Bool { (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || c == UInt8(ascii: "_") }
    guard let c0 = u.first, letter(c0) else { return false }
    return u.dropFirst().allSatisfy { letter($0) || isAsciiDigit($0) || $0 == UInt8(ascii: ".") || $0 == UInt8(ascii: "-") }
}

/// `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`, as JSON writes numbers.
func isJSONNumberToken(_ s: String) -> Bool {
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

private func writeHybridScalar(_ v: JDogoValue) -> String {
    switch v {
    case .null: return "~"
    case .bool(let b): return b ? "true" : "false"
    case .int(let i): return String(i)
    case .bigInt(let s): return s
    case .double(let d):
        if !d.isFinite { return "null" }
        if wholeUnder1e15(d) { return String(Int64(d)) }
        return javaDouble(d) // a fraction keeps its leading zero: 0.5 reads as a number (spec 2.3 rule 7.4)
    case .string(let s):
        let bare = !s.isEmpty && !["~", "true", "false"].contains(s) && !isJSONNumberToken(s)
            && !s.hasPrefix("{") && !s.hasPrefix("[")
            && !s.utf16.contains { $0 <= 0x20 || $0 == 0x2C || $0 == 0x3D || $0 == 0x22 || $0 == 0x5C }
        return bare ? s : quote(s)
    default: return readableInline(v, false, false)
    }
}

/// A list of objects whose union of keys is wide (8 or more) and mostly (over 50%) absent per row.
private func isWideSparse(_ rows: [JDogoObject]) -> Bool {
    guard rows.count >= 2 else { return false }
    let keys = Set(rows.flatMap { $0.keys.map(ExactString.init) })
    let present = rows.reduce(0) { $0 + $1.count }
    return keys.count >= 8 && Double(present) < 0.5 * Double(keys.count) * Double(rows.count)
}

/// 5 or more objects, 3 or more field names, one missing from at least 20% of the rows.
private func hasMissingColumn(_ rows: [JDogoObject]) -> Bool {
    guard rows.count >= 5 else { return false }
    var counts: [ExactString: Int] = [:]
    for r in rows { for k in r.keys { counts[ExactString(k), default: 0] += 1 } }
    return counts.count >= 3 && counts.values.contains { Double(rows.count - $0) >= 0.2 * Double(rows.count) }
}

/// '@:' and the leading fields every row has, then one row per line: those as CSV, every other field as
/// ' name=value'.
private func encodeHybrid(_ rows: [JDogoObject]) -> String? {
    var dense: [String]?
    for m in rows {
        var prefix: [String] = []
        for (k, val) in m.entries {
            if !isHybridName(k) { return nil }
            if let d = dense, prefix.count >= d.count { continue }
            if let d = dense, !same(d[prefix.count], k) { break }
            if !isHybridScalar(val) { break }
            prefix.append(k)
        }
        if let d = dense { dense = Array(d.prefix(prefix.count)) } else { dense = prefix }
    }
    let d = dense ?? []
    if d.isEmpty && rows.contains(where: \.isEmpty) { return nil }
    if !rows.allSatisfy({ $0.keys.allSatisfy(isHybridName) }) { return nil }
    var out = "@:" + d.joined(separator: ",")
    for m in rows {
        out += "\n"
        for (i, (k, val)) in m.entries.enumerated() {
            if i < d.count {
                if i > 0 { out += "," }
                out += writeHybridScalar(val)
                continue
            }
            if i > 0 { out += " " }
            out += k + "="
            if isHybridScalar(val) { out += writeHybridScalar(val) } else { appendReadable(&out, val, false, false) }
        }
    }
    return out
}

// ------------------------------------------------------------------ entry point

func encodeReadableText(_ v: JDogoValue, question: String?, denseRows: Bool) -> String {
    let nested = Options(nest: true, question: question)
    var res = readableWith(v, nested)
    if res == nil || nested.sawNested, let flat = readableWith(v, Options(nest: false, question: question)),
        res == nil || len16(flat) <= len16(res!)
    {
        res = flat
    }
    let rows = v.arrayValue.flatMap(asObjects)
    if let rows, rows.count >= 2, res == nil || (!denseRows && res!.hasPrefix("@") && isWideSparse(rows)),
        let hybrid = encodeHybrid(rows)
    {
        return hybrid
    }
    if !denseRows, let r = res, r.hasPrefix("@"), !r.hasPrefix("@:"), let rows, hasMissingColumn(rows),
        let hybrid = encodeHybrid(rows), Double(len16(hybrid)) <= 1.5 * Double(len16(r))
    {
        return hybrid
    }
    return res ?? readableInline(v, false, true)
}
