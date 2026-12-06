// The compact encoder: the lossless document format, byte for byte the same as the Java, Python and
// TypeScript SDKs write it (spec 2.3).

/// An error reading or writing JDogo.
public enum JDogoError: Error, Equatable, CustomStringConvertible {
    /// Text that is not a valid document; `offset` is the UTF-8 byte offset.
    case syntax(offset: Int, message: String)
    /// A document nested deeper or holding more items than the reader allows, or a value nested deeper
    /// than the encoders write.
    case limit(String)
    /// A value the encoders cannot write.
    case unsupported(String)
    /// An invalid option, such as `timeDeltas` with a mode other than `.compact`.
    case invalidArgument(String)

    public var description: String {
        switch self {
        case .syntax(let offset, let message): return "Invalid JDogo document at offset \(offset): \(message)"
        case .limit(let message), .unsupported(let message), .invalidArgument(let message): return message
        }
    }
}

enum Kind {
    case any
    case obj // nested object: name{...} or name?{...} (wrapped)
    case arr // list of objects: name[]{...} or name[]?{...} (wrapped)
    case constant // name=value: the same value in every row
    case dict // name@a;b;c: rows hold indexes
    case affix // name^prefix$suffix, with '+' when the middle is an integer difference
    case delta // name+: integer differences
    case time // name+t / name+t3: timestamp differences (spec 2.2)
}

final class Field {
    let name: String
    var kind = Kind.any
    var sub: [Field] = []
    var wrapped = false
    var constVal = JDogoValue.null
    var dict: [String] = []
    var dictIndex: [ExactString: Int] = [:]
    var prefix = ""
    var suffix = ""
    var delta = false
    var timeUnit = unitSeconds
    /// Readable encoder: write whole doubles in this column as integers.
    var trimIntegral = false

    // Running state while a table is written or read.
    var prev: Int64?
    var prevVal: JDogoValue?

    // Copy sizes (spec 2.3.2 rule 8.1), in UTF-8 bytes: the text as written of the constant, each dictionary
    // entry, the prefix plus suffix, and the cell that a '^' repeats.
    var constSize = 0
    var dictSizes: [Int] = []
    var affixSize = 0
    var prevSize = 0

    init(_ name: String) { self.name = name }

    func reset() {
        prev = nil
        prevVal = nil
        prevSize = 0
        sub.forEach { $0.reset() }
    }

    /// The difference from the previous running value (the value itself on the first row).
    func nextDiff(_ cur: Int64) -> Int64 {
        defer { prev = cur }
        return prev.map { cur &- $0 } ?? cur
    }
}

private final class Options {
    let nest: Bool
    let timeDeltas: Bool
    var sawNested = false

    init(nest: Bool, timeDeltas: Bool) {
        self.nest = nest
        self.timeDeltas = timeDeltas
    }
}

// ------------------------------------------------------------------ inline values

func writeInline(_ v: JDogoValue, _ inWrap: Bool, _ top: Bool) -> String {
    var out = ""
    appendInline(&out, v, inWrap, top)
    return out
}

func appendInline(_ out: inout String, _ v: JDogoValue, _ inWrap: Bool, _ top: Bool) {
    switch v {
    case .null: out += "~"
    case .bool(let b): out += b ? "true" : "false"
    case .int(let i): out += String(i)
    case .bigInt(let s): out += s
    case .double(let d): out += compactDouble(d)
    case .string(let s): out += writeString(s, inWrap, top)
    case .array(let items):
        out += "["
        for (i, e) in items.enumerated() {
            if i > 0 { out += "," }
            appendInline(&out, e, inWrap, false)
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
            appendInline(&out, e, inWrap, false)
        }
        out += "}"
    }
}

// ------------------------------------------------------------------ equality as the Java codec sees it

/// Same type and same value: 0 and 0.0 differ, as do 0.0 and -0.0; NaN equals nothing.
func sameValue(_ a: JDogoValue, _ b: JDogoValue) -> Bool {
    switch (a, b) {
    case (.null, .null): return true
    case (.bool(let x), .bool(let y)): return x == y
    case (.int(let x), .int(let y)): return x == y
    case (.bigInt(let x), .bigInt(let y)): return x == y
    case (.double(let x), .double(let y)): return x == y && x.sign == y.sign
    case (.string(let x), .string(let y)): return same(x, y)
    default: return false
    }
}

/// `sameValue` for lists and objects too, with keys in the same order.
func deepSame(_ a: JDogoValue, _ b: JDogoValue) -> Bool {
    switch (a, b) {
    case (.array(let x), .array(let y)): return x.count == y.count && zip(x, y).allSatisfy(deepSame)
    case (.object(let x), .object(let y)):
        guard x.count == y.count else { return false }
        let (kx, ky, vx, vy) = (x.keys, y.keys, x.orderedValues, y.orderedValues)
        for i in 0..<kx.count where !same(kx[i], ky[i]) || !deepSame(vx[i], vy[i]) { return false }
        return true
    default: return sameValue(a, b)
    }
}

// ------------------------------------------------------------------ schema builder

func cellCount(_ fields: [Field]) -> Int {
    fields.reduce(0) { n, f in
        switch f.kind {
        case .constant: return n
        case .obj where !f.wrapped: return n + cellCount(f.sub)
        default: return n + 1
        }
    }
}

/// One column order that keeps every row's own key order, as the Java codec does: a topological sort of
/// "a comes before b" taken from each row, ties broken by first appearance. Nil if rows disagree.
func columnOrder(_ maps: [JDogoObject]) -> [String]? {
    // Usual case first: every row has the same keys in the same order.
    if let first = maps.first?.keys,
        maps.dropFirst().allSatisfy({ m in m.count == first.count && zip(m.keys, first).allSatisfy(same) })
    {
        return first
    }
    var firstSeen: [ExactString: Int] = [:]
    var seen: [String] = []
    var succ: [ExactString: Set<ExactString>] = [:]
    var indeg: [ExactString: Int] = [:]
    for m in maps {
        var prev: ExactString?
        for k in m.keys.map(ExactString.init) {
            if firstSeen[k] == nil {
                firstSeen[k] = seen.count
                seen.append(k.value)
                indeg[k] = 0
            }
            if let p = prev, succ[p, default: []].insert(k).inserted { indeg[k]! += 1 }
            prev = k
        }
    }
    var ready = seen.map(ExactString.init).filter { indeg[$0] == 0 }
    var order: [String] = []
    while !ready.isEmpty {
        let best = ready.indices.min { firstSeen[ready[$0]]! < firstSeen[ready[$1]]! }!
        let k = ready.remove(at: best)
        order.append(k.value)
        for nx in (succ[k] ?? []).sorted(by: { firstSeen[$0]! < firstSeen[$1]! }) {
            indeg[nx]! -= 1
            if indeg[nx] == 0 { ready.append(nx) }
        }
    }
    return order.count == seen.count ? order : nil
}

func asObjects(_ values: [JDogoValue]) -> [JDogoObject]? {
    var out: [JDogoObject] = []
    out.reserveCapacity(values.count)
    for v in values {
        guard case .object(let o) = v else { return nil }
        out.append(o)
    }
    return out
}

private func buildFields(_ maps: [JDogoObject], _ o: Options) -> [Field]? {
    guard let keys = columnOrder(maps), !keys.isEmpty else { return nil }
    let fields = keys.map { k -> Field in
        let f = Field(k)
        var present: [JDogoValue] = [], nonNull: [JDogoValue] = []
        var hasAbsent = false, hasNull = false
        for m in maps {
            guard let v = m[k] else { hasAbsent = true; continue }
            present.append(v)
            if v.isNull { hasNull = true } else { nonNull.append(v) }
        }
        var handled = false
        if o.nest && !nonNull.isEmpty { handled = buildNested(f, nonNull, hasAbsent || hasNull, o) }
        if !handled && !hasAbsent && maps.count >= 2 { optimizeLeaf(f, present, o) }
        return f
    }
    collapseGuard(fields, keys, maps, compact: true)
    return fields
}

/// Makes `f` a nested object or list-of-objects column when every non-null value allows it.
private func buildNested(_ f: Field, _ nonNull: [JDogoValue], _ absentOrNull: Bool, _ o: Options) -> Bool {
    if let objs = asObjects(nonNull) {
        guard let sub = buildFields(objs, o), cellCount(sub) > 0 else { return false }
        (f.kind, f.sub, f.wrapped) = (.obj, sub, absentOrNull)
        o.sawNested = true
        return true
    }
    var items: [JDogoObject] = []
    var nullItem = false
    for v in nonNull {
        guard case .array(let list) = v else { return false }
        for e in list {
            switch e {
            case .null: nullItem = true
            case .object(let obj): items.append(obj)
            default: return false
            }
        }
    }
    guard !items.isEmpty, let sub = buildFields(items, o), cellCount(sub) > 0 else { return false }
    // Items with one cell or less are wrapped as (..), or an empty object would vanish.
    (f.kind, f.sub, f.wrapped) = (.arr, sub, nullItem || cellCount(sub) <= 1)
    o.sawNested = true
    return true
}

// ------------------------------------------------------------------ column forms (the Java codec's optimizeLeaf)

private func digitCost(_ x: Int64) -> Int { (String(x).utf8.count + 2) / 3 }

func stringCost(_ s: String) -> Int {
    s.isEmpty ? 1 : tokenEstimate(s) + (needsQuoteRaw(s, false, false) ? 2 : 0)
}

private func canonicalInt(_ s: String) -> Bool {
    let u = s.utf8
    return !u.isEmpty && u.count <= 17 && u.allSatisfy(isAsciiDigit) && (u.count == 1 || u.first != UInt8(ascii: "0"))
}

/// Chooses a column form exactly as the Java codec does; `vals` holds every row's value.
private func optimizeLeaf(_ f: Field, _ vals: [JDogoValue], _ o: Options) {
    let first = vals[0]
    if vals.allSatisfy({ deepSame($0, first) }) {
        (f.kind, f.constVal) = (.constant, first)
        return
    }
    if o.timeDeltas, let unit = timeColumn(vals) {
        (f.kind, f.timeUnit, f.delta) = (.time, unit, true)
        return
    }
    let n = vals.count
    var ints: [Int64] = [], allIntegers = true, anyBig = false
    for v in vals {
        switch v {
        case .int(let i): ints.append(i)
        case .bigInt: anyBig = true
        default: allIntegers = false
        }
    }
    if allIntegers {
        guard n >= 4, !anyBig else { return }
        var plain = 0, dc = 0, prev: Int64 = 0
        for x in ints {
            let (d, overflow) = x.subtractingReportingOverflow(prev)
            if overflow { return }
            plain += digitCost(x)
            dc += digitCost(d)
            prev = x
        }
        if Double(dc) <= Double(plain) * 0.85 { (f.kind, f.delta) = (.delta, true) }
        return
    }
    var strs: [String] = []
    for v in vals {
        guard case .string(let s) = v else { return }
        strs.append(s)
    }
    optimizeStrings(f, strs)
}

private func optimizeStrings(_ f: Field, _ strs: [String]) {
    let n = strs.count
    var index: [ExactString: Int] = [:], distinct: [String] = []
    for s in strs where index[ExactString(s)] == nil {
        index[ExactString(s)] = distinct.count
        distinct.append(s)
    }
    let pfx = snapPrefix(strs)
    let sfx = snapSuffix(strs, len16(pfx))
    let canDict = n >= 4 && distinct.count <= 99 && distinct.count * 2 <= n
    let canAffix = n >= 3 && (len16(pfx) >= 2 || len16(sfx) >= 2)
    guard canDict || canAffix else { return }
    var bestCost = Double(strs.reduce(0) { $0 + stringCost($1) }) * 0.95
    var best: Kind?
    var prefixDelta = false
    if canDict {
        let dc = distinct.reduce(n) { $0 + stringCost($1) + 1 }
        if Double(dc) < bestCost { (bestCost, best) = (Double(dc), .dict) }
    }
    if canAffix {
        let middles = strs.map { inner($0, pfx, sfx) }
        var pc = (pfx.isEmpty ? 0 : tokenEstimate(writeAffix(pfx)) + 1) + (sfx.isEmpty ? 0 : tokenEstimate(writeAffix(sfx)) + 1)
        pc += middles.reduce(0) { $0 + stringCost($1) }
        var pd = Double.infinity
        if sfx.isEmpty && !pfx.isEmpty && middles.allSatisfy(canonicalInt) {
            var cost = tokenEstimate(writeAffix(pfx)) + 2, prev: Int64 = 0
            for x in middles {
                let cur = Int64(x)!
                cost += digitCost(cur - prev)
                prev = cur
            }
            pd = Double(cost)
        }
        if pd < Double(pc) && pd < bestCost {
            (best, prefixDelta) = (.affix, true)
        } else if Double(pc) < bestCost {
            best = .affix
        }
    }
    switch best {
    case .dict: (f.kind, f.dict, f.dictIndex) = (.dict, distinct, index)
    case .affix: (f.kind, f.prefix, f.suffix, f.delta) = (.affix, pfx, sfx, prefixDelta)
    default: break
    }
}

// ------------------------------------------------------------------ collapse guard

/// A value's text as Java's String.valueOf writes it; nil for null, absent, lists and objects.
func scalarText(_ v: JDogoValue?) -> String? {
    switch v {
    case .string(let s): return s
    case .bool(let b): return b ? "true" : "false"
    case .int(let i): return String(i)
    case .bigInt(let s): return s
    case .double(let d): return javaDouble(d)
    default: return nil
    }
}

/// Java's applyCollapseGuard (spec 2.3 rule 2.2): a hoisted prefix or suffix must not leave a column
/// printing the same cells as another column in half the rows or more (user_77 -> 77 next to id 77);
/// models misread such columns. Tries prefix and suffix, then suffix only, then prefix only, and otherwise
/// writes the values plainly. The compact encoder skips difference columns.
func collapseGuard(_ fields: [Field], _ keys: [String], _ maps: [JDogoObject], compact: Bool) {
    let nRows = min(maps.count, 256)
    // Only a column with a hoisted prefix or suffix can collide; most tables have none.
    guard nRows >= 2, fields.count >= 2, fields.contains(where: { $0.kind == .affix && !(compact && $0.delta) }) else { return }
    let raw = keys.map { k in (0..<nRows).map { scalarText(maps[$0][k]) } }
    let limit = Int((Double(nRows) * 0.5).rounded(.up))
    func compared(_ g: Field) -> Bool { g.kind == .any || (g.kind == .affix && !(compact && g.delta)) }
    func collides(_ k: Int, _ pfx: String, _ sfx: String) -> Bool {
        for (j, g) in fields.enumerated() where j != k && compared(g) {
            var hits = 0
            for r in 0..<nRows {
                guard let m = raw[k][r], let mine = stripAffix(m, pfx, sfx) else { continue }
                let theirs = g.kind == .affix ? raw[j][r].flatMap { stripAffix($0, g.prefix, g.suffix) } : raw[j][r]
                if let t = theirs, same(mine, t) {
                    hits += 1
                    if hits >= limit { return true }
                }
            }
        }
        return false
    }
    for (k, f) in fields.enumerated() where f.kind == .affix && !(compact && f.delta) {
        var candidates = [(f.prefix, f.suffix)]
        if !f.prefix.isEmpty && !f.suffix.isEmpty { candidates += [("", f.suffix), (f.prefix, "")] }
        if let c = candidates.first(where: { !collides(k, $0.0, $0.1) }) {
            (f.prefix, f.suffix) = c
        } else {
            (f.kind, f.prefix, f.suffix) = (.any, "", "")
        }
    }
}

// ------------------------------------------------------------------ table writer

private func writeHeaderSpecs(_ out: inout String, _ fields: [Field]) {
    for (i, f) in fields.enumerated() {
        if i > 0 { out += "," }
        out += writeKey(f.name)
        switch f.kind {
        case .constant:
            out += "="
            appendInline(&out, f.constVal, false, false)
        case .obj, .arr:
            out += (f.kind == .arr ? "[]" : "") + (f.wrapped ? "?{" : "{")
            writeHeaderSpecs(&out, f.sub)
            out += "}"
        case .dict:
            out += "@" + f.dict.map { writeRawString($0, false) }.joined(separator: ";")
        case .affix:
            if !f.prefix.isEmpty { out += "^" + writeAffix(f.prefix) }
            if !f.suffix.isEmpty { out += "$" + writeAffix(f.suffix) }
            if f.delta { out += "+" }
        case .delta:
            out += "+"
        case .time:
            out += f.timeUnit == unitMillis ? "+t3" : "+t"
        case .any:
            break
        }
    }
}

/// Writes one row's cells. `started` says whether a cell has been written on this line.
private func writeFields(_ out: inout String, _ fields: [Field], _ m: JDogoObject?, _ started: inout Bool, _ inWrap: Bool) {
    for f in fields where f.kind != .constant {
        let v = m?[f.name]
        if f.kind == .obj && !f.wrapped {
            writeFields(&out, f.sub, v?.objectValue, &started, inWrap)
            continue
        }
        if started { out += "," }
        started = true
        guard let v else { continue }
        switch (f.kind, v) {
        case (.obj, .null), (.arr, .null):
            out += "~"
        case (.obj, .object(let obj)):
            var s = false
            out += "("
            writeFields(&out, f.sub, obj, &s, true)
            out += ")"
        case (.arr, .array(let items)):
            out += "["
            for (i, item) in items.enumerated() {
                if i > 0 { out += ";" }
                var s = false
                if !f.wrapped {
                    writeFields(&out, f.sub, item.objectValue, &s, inWrap)
                } else if let obj = item.objectValue {
                    out += "("
                    writeFields(&out, f.sub, obj, &s, true)
                    out += ")"
                } else {
                    out += "~"
                }
            }
            out += "]"
        default:
            if !inWrap, f.kind == .any, let p = f.prevVal, !p.isNull, sameValue(v, p), dittoIsShorter(v) {
                out += "^"
            } else {
                out += writeLeaf(f, v, inWrap)
                f.prevVal = v
            }
        }
    }
}

/// Whether the ditto mark '^' is worth writing for a repeated value. Never for booleans (tokenizers merge
/// ",true" into one token while ",^," splits). Integers, and whole doubles written as integers, from two
/// digits (spec 2.3 rule 2.5); other numbers always.
private func dittoIsShorter(_ v: JDogoValue) -> Bool {
    switch v {
    case .string(let s): return len16(s) > 1 || needsQuoteValue(s, false, false)
    case .int(let i): return i <= -10 || i >= 10
    case .bigInt: return true
    case .double(let d):
        if !d.isFinite { return false }
        return wholeUnder1e15(d) ? d <= -10 || d >= 10 : true
    default: return false
    }
}

private func writeLeaf(_ f: Field, _ v: JDogoValue, _ inWrap: Bool) -> String {
    switch (f.kind, v) {
    case (.dict, .string(let s)):
        return String(f.dictIndex[ExactString(s)]!)
    case (.affix, .string(let s)):
        let mid = inner(s, f.prefix, f.suffix)
        if f.delta { return String(f.nextDiff(Int64(mid)!)) }
        // Readers take a leading '~' as null and a lone '^' as a ditto mark.
        if mid.hasPrefix("~") || mid.hasPrefix("^") { return quote(mid) }
        return writeRawString(mid, inWrap)
    case (.delta, .int(let i)):
        return String(f.nextDiff(i))
    case (.time, .string(let s)):
        return String(f.nextDiff(parseTimestamp(s)!.value)) // checked when the form was chosen
    default:
        return writeInline(v, inWrap, false)
    }
}

private func encodeTable(_ lead: String, _ fields: [Field], _ maps: [JDogoObject], _ keys: [String]?) -> String? {
    fields.forEach { $0.reset() }
    var out = lead
    writeHeaderSpecs(&out, fields)
    for (i, m) in maps.enumerated() {
        out += "\n"
        let mark = out.utf8.count
        var started = false
        if let keys {
            out += writeRawString(keys[i], false)
            started = true
        }
        writeFields(&out, fields, m, &started, false)
        if out.utf8.count == mark { return nil } // a blank row would be ambiguous, as in Java
    }
    return out
}

func encodeMatrix(_ rows: [JDogoValue], cell: (inout String, JDogoValue) -> Void) -> String? {
    // Every row non-empty and scalar only, or the matrix form would lose data.
    var lists: [[JDogoValue]] = []
    for r in rows {
        guard case .array(let row) = r, !row.isEmpty,
            !row.contains(where: { $0.arrayValue != nil || $0.objectValue != nil })
        else { return nil }
        lists.append(row)
    }
    var out = "@[]"
    for row in lists {
        out += "\n"
        for (i, x) in row.enumerated() {
            if i > 0 { out += "," }
            cell(&out, x)
        }
    }
    return out
}

private func encodeWith(_ v: JDogoValue, _ o: Options) -> String? {
    switch v {
    case .array(let items):
        if items.isEmpty { return nil }
        if let maps = asObjects(items) {
            guard let fields = buildFields(maps, o), cellCount(fields) > 0 else { return nil }
            return encodeTable("@", fields, maps, nil)
        }
        if items.count >= 2 && items.allSatisfy({ $0.arrayValue != nil }) {
            return encodeMatrix(items) { appendInline(&$0, $1, false, false) }
        }
        return nil
    case .object(let obj):
        if obj.isEmpty { return nil }
        if obj.count >= 2, let maps = asObjects(obj.orderedValues),
            let fields = buildFields(maps, o), cellCount(fields) > 0
        {
            return encodeTable("@{}", fields, maps, obj.keys)
        }
        guard let fields = buildFields([obj], o), cellCount(fields) > 0 else { return nil }
        return encodeTable("@=", fields, [obj], nil)
    default:
        return nil
    }
}

/// The compact document: the shortest of the nested table, the flat table and the inline value, as every
/// SDK chooses (lengths in UTF-16 units).
func encodeCompact(_ v: JDogoValue, timeDeltas: Bool) -> String {
    let o = Options(nest: true, timeDeltas: timeDeltas)
    var best = encodeWith(v, o)
    if let b = best, o.sawNested, let flat = encodeWith(v, Options(nest: false, timeDeltas: timeDeltas)),
        len16(flat) < len16(b)
    {
        best = flat
    }
    if best == nil || len16(best!) < 256 {
        let inline = writeInline(v, false, true)
        if best == nil || len16(inline) <= len16(best!) { best = inline }
    }
    return best!
}
