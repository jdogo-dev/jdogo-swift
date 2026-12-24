// Compute mode text: the independent check, the schema card, question cleanup and reading model replies.

// ------------------------------------------------------------------ independent check
//
// A second, deliberately simple evaluator. It shares only the parser with run: conditions and aggregates are
// recomputed with plain loops over plain top-level fields. Anything it cannot recompute exactly (nested paths,
// list fields, group-by, values of mixed types) is "not checked", never "passed".

private struct NotCheckable: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

private struct CheckFailure: Error {
    let name: String
}

private func flat(_ row: JDogoValue, _ path: ComputePath?) throws -> JDogoValue {
    guard let path, path.parts.count == 1, case .object(let o) = row else { throw NotCheckable("nested path") }
    let v = o[path.parts[0]] ?? .null
    switch v {
    case .array, .object: throw NotCheckable("list or object field")
    default: return v
    }
}

private func sameKind(_ a: JDogoValue, _ b: JDogoValue) -> Bool {
    if a.isComputeNumber && b.isComputeNumber { return true }
    switch (a, b) {
    case (.null, .null), (.bool, .bool), (.string, .string), (.array, .array), (.object, .object): return true
    default: return false
    }
}

/// Orders two values of the same kind (numbers, text or booleans); nil when a NaN takes part.
private func order(_ a: JDogoValue, _ b: JDogoValue) -> Int? {
    switch (a, b) {
    case (.string(let x), .string(let y)): return same(x, y) ? 0 : (codePointLess(x, y) ? -1 : 1)
    case (.bool(let x), .bool(let y)): return x == y ? 0 : (!x ? -1 : 1)
    default: return compareNumbers(a, b)
    }
}

private func holds(_ c: ComputeCond, _ row: JDogoValue) throws -> Bool {
    switch c.kind {
    case .and(let l, let r): return try holds(l, row) && holds(r, row)
    case .or(let l, let r): return try holds(l, row) || holds(r, row)
    case .not(let i): return try !holds(i, row)
    case .isNull(let p): return try flat(row, p).isNull
    case .isNotNull(let p): return try !flat(row, p).isNull
    case .isMissing(let p), .isPresent(let p):
        guard p.parts.count == 1, case .object(let o) = row else { throw NotCheckable("nested path") }
        let there = o.contains(p.parts[0])
        if case .isMissing = c.kind { return !there }
        return there
    case .isIn(let p, let targets):
        let v = try flat(row, p)
        if v.isNull { return false }
        for t in targets {
            if !t.isNull && !sameKind(v, t) { throw NotCheckable("mixed types") }
            if sameKind(v, t), order(v, t) == 0 { return true }
        }
        return false
    case .compare(let p, let op, let t):
        let v = try flat(row, p)
        if v.isNull || t.isNull {
            if op == "=" { return v.isNull && t.isNull }
            if op == "!=" { return !(v.isNull && t.isNull) }
            return false
        }
        if !sameKind(v, t) || (v.boolValue != nil && op != "=" && op != "!=") { throw NotCheckable("mixed types") }
        guard let c = order(v, t) else { return op == "!=" }
        switch op {
        case "=": return c == 0
        case "!=": return c != 0
        case "<": return c < 0
        case "<=": return c <= 0
        case ">": return c > 0
        default: return c >= 0
        }
    }
}

private func firstExtreme(_ values: [JDogoValue], max: Bool) -> JDogoValue {
    var best = values[0]
    for v in values.dropFirst() {
        let c = order(v, best) ?? 0
        if max ? c > 0 : c < 0 { best = v }
    }
    return best
}

/// The exact total of the values as written (0.001 + 1e14 - 1e14 is 0.001), added here apart from exactSum; nil when
/// a value is too small to scale (more than 40 decimal places).
private func writtenTotal(_ values: [JDogoValue]) -> ExactDecimal? {
    var total = ExactDecimal.zero
    for v in values {
        guard let d = ExactDecimal(asWritten: v), d.scale <= 40 else { return nil }
        total = total + d
    }
    return total
}

private func recompute(_ q: ComputeQuery, _ data: [JDogoValue]) throws -> JDogoValue {
    let agg: ComputeAgg
    switch q.agg {
    case .ratio(let r):
        let num = try recompute(r.num, data)
        let den = try r.den.map { try recompute($0, data) } ?? .int(Int64(data.count))
        guard num.isComputeNumber, den.isComputeNumber, compareNumbers(den, .int(0)) != 0 else {
            throw NotCheckable("ratio part is not a number")
        }
        return .double(computeDouble(num) / computeDouble(den) * (r.percent ? 100 : 1))
    case .groupBy:
        throw NotCheckable("group-by")
    case .agg(let a):
        agg = a
    }
    var rows: [JDogoValue] = []
    for r in data {
        if try q.cond == nil || holds(q.cond!, r) { rows.append(r) }
    }
    if agg.name == "count" { return .int(Int64(rows.count)) }
    let values = try rows.map { try flat($0, agg.path) }.filter { !$0.isNull }
    if agg.name == "count_distinct" {
        if values.contains(where: { $0.boolValue != nil }) && values.contains(where: \.isComputeNumber) {
            throw NotCheckable("mixed types")
        }
        var keys = Set<ExactString>()
        for v in values {
            switch v {
            case .int, .bigInt, .double:
                let d = computeDouble(v)
                keys.insert(ExactString("n:" + (d == 0 ? "0" : pyFloat(d))))
            default:
                keys.insert(ExactString(v.computeTypeName + ":" + v.computeText))
            }
        }
        return .int(Int64(keys.count))
    }
    if agg.name == "min" || agg.name == "max", !values.isEmpty, values.allSatisfy({ $0.stringValue != nil }) {
        return firstExtreme(values, max: agg.name == "max")
    }
    if values.contains(where: { !$0.isComputeNumber }) { throw NotCheckable("non-numeric values") }
    if values.contains(where: { if case .double(let d) = $0 { return !d.isFinite } else { return false } }) {
        throw NotCheckable("value out of range")
    }
    if agg.name == "sum" {
        // whole numbers are recounted exactly (a double whole number as the integer it is written as), so a total
        // past 2^53 cannot agree with a rounded one
        let whole = values.allSatisfy { v in
            if case .double(let d) = v { return d == d.rounded(.towardZero) }
            return true
        }
        if whole {
            var total = ExactDecimal.zero
            for v in values { if let d = ExactDecimal(asWritten: v) { total = total + d } }
            return integerValue(total.plain)
        }
        if let f = writtenTotal(values)?.double, f.isFinite { return .double(f) }
        guard let s = exactlyRoundedSum(values.map(computeDouble)) else { throw CheckFailure(name: "OverflowError") }
        return .double(s)
    }
    if values.isEmpty { return .null }
    switch agg.name {
    case "avg":
        if let total = writtenTotal(values), total.double.isFinite { return .double(total.divided(by: values.count)) }
        let n = Double(values.count)
        guard let s = exactlyRoundedSum(values.map { computeDouble($0) / n }) else { throw CheckFailure(name: "OverflowError") }
        return .double(s) // divide first: no overflow
    case "min", "max":
        return firstExtreme(values, max: agg.name == "max")
    case "median":
        let s = values.enumerated().sorted { x, y in
            let c = compareNumbers(x.element, y.element) ?? 0
            return c != 0 ? c < 0 : x.offset < y.offset
        }.map { $0.element }
        let m = s.count / 2
        if s.count % 2 == 1 { return s[m] }
        if case .int(let a) = s[m - 1], case .int(let b) = s[m] {
            let (t, o) = a.addingReportingOverflow(b)
            if !o { return .double(Double(t) / 2) }
        }
        return .double((computeDouble(s[m - 1]) + computeDouble(s[m])) / 2)
    default:
        throw NotCheckable(agg.name)
    }
}

private func isWholeText(_ s: String) -> Bool {
    var u = Substring(s).utf8[...]
    if u.first == UInt8(ascii: "-") { u = u.dropFirst() }
    return !u.isEmpty && u.allSatisfy(isAsciiDigit)
}

private func isDecimalText(_ s: String) -> Bool {
    let parts = s.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    if parts.count == 1 { return isWholeText(s) }
    return isWholeText(String(parts[0])) && !parts[1].isEmpty && parts[1].utf8.allSatisfy(isAsciiDigit)
}

/// The exact integer a whole number stands for (a double as its binary value), or nil when it is not whole.
private func exactInteger(_ v: JDogoValue) -> JDogoValue? {
    switch v {
    case .int, .bigInt: return v
    case .double(let d) where d.isFinite && d == d.rounded(.towardZero): return integerValue(wholeDoubleDigits(d))
    default: return nil
    }
}

private func close(_ a: JDogoValue, _ b: JDogoValue) -> Bool {
    if a.isNull || b.isNull { return a.isNull && b.isNull }
    var x = a, y = b
    if case .string(let s) = a, case .string(let t) = b { return same(s, t) }
    if a.stringValue != nil || b.stringValue != nil {
        // an exact total given as digits against a number: whole numbers must match exactly, decimals within tolerance
        let text = a.stringValue ?? b.stringValue!
        let num = a.stringValue != nil ? b : a
        if isWholeText(text) {
            guard let n = exactInteger(num) else { return false }
            return compareNumbers(n, integerValue(text)) == 0
        }
        if !isDecimalText(text) { return false }
        guard let d = Double(text) else { return false }
        x = .double(d)
        y = num
    }
    if x.isWholeNumber && y.isWholeNumber { return compareNumbers(x, y) == 0 } // exact: a rounded total is a mismatch
    let limit = 9007199254740992.0
    if x.isWholeNumber != y.isWholeNumber && (abs(computeDouble(x)) > limit || abs(computeDouble(y)) > limit) {
        let i = x.isWholeNumber ? x : y, f = x.isWholeNumber ? y : x
        guard let n = exactInteger(f) else { return false }
        return compareNumbers(i, n) == 0
    }
    let p = computeDouble(x), q = computeDouble(y)
    return abs(p - q) <= 1e-9 * max(1.0, abs(p), abs(q))
}

func computeVerify(_ expression: String, _ data: JDogoValue, _ value: JDogoValue) -> String {
    let expected: JDogoValue
    do {
        let rows: [JDogoValue]
        switch data {
        case .array(let a): rows = a
        case .object: rows = [data]
        default: return "not checked: data is not a list of records"
        }
        let q = try computeParse(expression)
        resolveQuery(q, rows)
        expected = try recompute(q, rows)
    } catch let e as NotCheckable {
        return "not checked: \(e.reason)"
    } catch let e as CheckFailure {
        return "not checked: \(e.name)"
    } catch is ComputeParseError {
        return "not checked: ParseError"
    } catch {
        return "not checked: \(type(of: error))" // the check must never break the caller
    }
    switch value {
    case .bool, .array, .object: return "not checked: non-numeric result"
    default: break
    }
    return close(value, expected) ? "passed" : "mismatch: compute=\(value.computeRepr), recount=\(expected.computeRepr)"
}

// ------------------------------------------------------------------ schema card

/// Python's json.dumps for a string: ASCII only, \uXXXX for everything else.
func pyJSONString(_ s: String) -> String {
    var out = "\""
    let hex = Array("0123456789abcdef")
    for unit in s.utf16 {
        switch unit {
        case 0x22: out += "\\\""
        case 0x5C: out += "\\\\"
        case 0x0A: out += "\\n"
        case 0x0D: out += "\\r"
        case 0x09: out += "\\t"
        case 0x08: out += "\\b"
        case 0x0C: out += "\\f"
        case 0x20...0x7E: out.unicodeScalars.append(Unicode.Scalar(UInt8(unit)))
        default:
            out += "\\u"
            for shift in stride(from: 12, through: 0, by: -4) { out.append(hex[Int((unit >> UInt16(shift)) & 0xF)]) }
        }
    }
    return out + "\""
}

private func isTimestamp(_ s: String) -> Bool {
    // ^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:\d{2})$
    let u = Array(s.utf8)
    var i = 0
    func digits(_ n: Int) -> Bool {
        guard i + n <= u.count, u[i..<(i + n)].allSatisfy(isAsciiDigit) else { return false }
        i += n
        return true
    }
    func lit(_ c: Character) -> Bool {
        guard i < u.count, u[i] == c.asciiValue! else { return false }
        i += 1
        return true
    }
    guard digits(4), lit("-"), digits(2), lit("-"), digits(2), lit("T"), digits(2), lit(":"), digits(2), lit(":"),
          digits(2) else { return false }
    if lit(".") {
        let start = i
        while i < u.count, isAsciiDigit(u[i]) { i += 1 }
        if i == start { return false }
    }
    if lit("Z") { return i == u.count }
    guard i < u.count, u[i] == UInt8(ascii: "+") || u[i] == UInt8(ascii: "-") else { return false }
    i += 1
    return digits(2) && lit(":") && digits(2) && i == u.count
}

private func explore(_ obj: JDogoValue, _ prefix: String) -> [String] {
    guard case .object(let o) = obj else { return [] }
    var paths: [String] = []
    for (k, v) in o.entries {
        let p = prefix.isEmpty ? k : prefix + "." + k
        switch v {
        case .object: paths += explore(v, p)
        case .array(let a):
            let listCol = p + "[]"
            paths.append(listCol)
            if case .object? = a.first { paths += explore(a[0], listCol) }
        default: paths.append(p)
        }
    }
    return paths
}

private func dropBrackets(_ s: String) -> String { s.hasSuffix("[]") ? String(s.dropLast(2)) : s }

private func getSingle(_ r: JDogoValue, _ parts: ArraySlice<String>) -> JDogoValue {
    guard let head = parts.first, !r.isNull else { return r }
    guard case .object(let o) = r else { return .null }
    return getSingle(o[dropBrackets(head)] ?? .null, parts.dropFirst())
}

private func getValues(_ r: JDogoValue, _ parts: ArraySlice<String>) -> [JDogoValue] {
    guard let head = parts.first, !r.isNull else { return [] }
    let rest = parts.dropFirst()
    guard case .object(let o) = r else { return [] }
    if head.hasSuffix("[]") {
        guard case .array(let items)? = o[dropBrackets(head)] else { return [] }
        return items.flatMap { rest.isEmpty ? [$0] : getValues($0, rest) }
    }
    let v = o[head] ?? .null
    if rest.isEmpty { return v.isNull ? [] : [v] }
    return getValues(v, rest)
}

/// Where "[]" first appears.
private func bracketIndex(_ c: [Character]) -> Int? {
    guard c.count >= 2 else { return nil }
    return (0..<(c.count - 1)).first { c[$0] == "[" && c[$0 + 1] == "]" }
}

private func splitPath(_ s: Substring) -> [String] { s.split(separator: ".", omittingEmptySubsequences: false).map(String.init) }

private func formatNumber(_ v: JDogoValue) -> String {
    switch v {
    case .double(let d) where d.isFinite && d == d.rounded(.towardZero): return wholeDoubleDigits(d)
    default: return v.computeText
    }
}

func computeSchemaCard(_ data: JDogoValue) -> String {
    guard case .array(let rows) = data, !rows.isEmpty else { return "Table: 0 rows\nColumns:" }
    var lines = ["Table: \(rows.count) rows", "Columns:"]

    var cols: [String] = []
    var seen = Set<ExactString>()
    for r in rows.prefix(50) {
        for p in explore(r, "") {
            if seen.insert(ExactString(p)).inserted { cols.append(p) }
        }
    }

    for col in cols {
        if col.hasSuffix("[]") {
            let baseParts = splitPath(col.dropLast(2))
            var lens: [Int] = []
            var nullCount = 0
            for r in rows {
                if case .array(let a) = getSingle(r, baseParts[...]) { lens.append(a.count) } else { nullCount += 1 }
            }
            var type = "list of \(lens.min() ?? 0)..\(lens.max() ?? 0)"
            if nullCount > 0 { type += ", nulls: \(nullCount)" }
            lines.append("- \(col) (\(type))")
            continue
        }

        let parts = splitPath(Substring(col))
        var vals: [JDogoValue] = []
        for r in rows { vals += getValues(r, parts[...]) }

        var nullCount = 0, missingCount = 0
        let colChars = Array(col)
        if let idx = bracketIndex(colChars) {
            let listParts = splitPath(Substring(String(colChars[..<idx])))
            let subParts = idx + 3 < colChars.count ? splitPath(Substring(String(colChars[(idx + 3)...]))) : []
            for r in rows {
                var objs = [r]
                for p in listParts {
                    objs = objs.compactMap { $0.objectValue?[p] }
                }
                for case .array(let items) in objs {
                    for item in items {
                        let itemVals = getValues(item, subParts[...])
                        if itemVals.isEmpty || itemVals.contains(where: \.isNull) { nullCount += 1 }
                    }
                }
            }
        } else {
            for r in rows {
                if !fieldPresent(r, parts[...]).contains(true) {
                    missingCount += 1 // the field is not there at all
                    continue
                }
                let rowVals = getValues(r, parts[...])
                if rowVals.isEmpty || rowVals.contains(where: \.isNull) { nullCount += 1 }
            }
        }

        let nonNull = vals.filter { !$0.isNull }
        let colType: String
        let desc: String
        if nonNull.isEmpty {
            colType = "null"
            desc = "null [all null]"
        } else if nonNull.allSatisfy({ $0.boolValue != nil }) {
            colType = "boolean"
            var distinct: [String] = []
            if nonNull.contains(.bool(false)) { distinct.append("false") }
            if nonNull.contains(.bool(true)) { distinct.append("true") }
            desc = "[" + distinct.joined(separator: ", ") + "]"
        } else if nonNull.allSatisfy(\.isComputeNumber) {
            colType = "number"
            var lo = nonNull[0], hi = nonNull[0]
            for v in nonNull.dropFirst() {
                if let c = compareNumbers(v, lo), c < 0 { lo = v }
                if let c = compareNumbers(v, hi), c > 0 { hi = v }
            }
            var seenEx = Set<String>()
            var examples: [String] = []
            for v in nonNull {
                let f = formatNumber(v)
                if seenEx.insert(f).inserted {
                    examples.append(f)
                    if examples.count == 3 { break }
                }
            }
            desc = "\(formatNumber(lo))..\(formatNumber(hi)) [e.g. \(examples.joined(separator: ", "))]"
        } else {
            colType = "string"
            var seenEx = Set<ExactString>()
            var distinct: [String] = []
            for v in nonNull {
                let s = v.computeText
                if seenEx.insert(ExactString(s)).inserted { distinct.append(s) }
            }
            if distinct.count <= 30 {
                desc = "[" + distinct.sorted(by: codePointLess).map(pyJSONString).joined(separator: ", ") + "]"
            } else if distinct.allSatisfy(isTimestamp) {
                let sorted = distinct.sorted(by: codePointLess)
                desc = "\(distinct.count) timestamps, \(sorted.first!)..\(sorted.last!)"
            } else {
                desc = "\(distinct.count) values [e.g. \(distinct.prefix(3).map(pyJSONString).joined(separator: ", "))]"
            }
        }

        var typeDesc = colType
        if nullCount > 0 { typeDesc += ", nulls: \(nullCount)" }
        if bracketIndex(colChars) == nil && missingCount > 0 { typeDesc += ", missing: \(missingCount)" }
        lines.append("- \(col) (\(typeDesc)): \(desc)")
    }
    return lines.joined(separator: "\n")
}

// ------------------------------------------------------------------ questions and replies

/// Python's str.isspace, which regular expressions' \s follows.
private func isPySpace(_ c: Unicode.Scalar) -> Bool {
    c.properties.isWhitespace || (c.value >= 0x1C && c.value <= 0x1F)
}

private func isWordScalar(_ c: Unicode.Scalar) -> Bool {
    c == "_" || c.properties.isAlphabetic || c.properties.numericType != nil
}

private func pyStrip<C: BidirectionalCollection>(_ u: C) -> String where C.Element == Unicode.Scalar {
    var s = u[...]
    while let f = s.first, isPySpace(f) { s = s.dropFirst() }
    while let l = s.last, isPySpace(l) { s = s.dropLast() }
    return String(String.UnicodeScalarView(s))
}

private func pyStrip(_ s: String) -> String { pyStrip(s.unicodeScalars) }

private func asciiLower(_ c: Unicode.Scalar) -> Unicode.Scalar {
    (c.value >= 0x41 && c.value <= 0x5A) ? Unicode.Scalar(c.value + 32)! : c
}

/// Whether `word` (lowercase ASCII) is at u[i...], any case; the index after it.
private func matchWord(_ u: [Unicode.Scalar], _ i: Int, _ word: String) -> Int? {
    var j = i
    for w in word.unicodeScalars {
        guard j < u.count, asciiLower(u[j]) == w else { return nil }
        j += 1
    }
    return j
}

/// \s*(?:Respond|Reply|Answer) (?:with )?only[^.?!]*[.?!]?\s*$, case ignored, removed from the end.
private func removeAnswerFormat(_ s: String) -> String {
    let u = Array(s.unicodeScalars)
    func tailOK(_ k: Int) -> Bool {
        var k = k
        while k < u.count, u[k] != ".", u[k] != "?", u[k] != "!" { k += 1 }
        if k == u.count { return true }
        return u[(k + 1)...].allSatisfy(isPySpace)
    }
    for j in u.indices {
        var matched = false
        for word in ["respond", "reply", "answer"] {
            guard let a = matchWord(u, j, word), let b = matchWord(u, a, " ") else { continue }
            if let w = matchWord(u, b, "with "), let o = matchWord(u, w, "only"), tailOK(o) { matched = true }
            if !matched, let o = matchWord(u, b, "only"), tailOK(o) { matched = true }
            if matched { break }
        }
        if matched {
            var i = j
            while i > 0, isPySpace(u[i - 1]) { i -= 1 }
            return String(String.UnicodeScalarView(u[..<i]))
        }
    }
    return s
}

func computeQuestion(_ question: String?) -> String {
    let q = pyStrip(question ?? "")
    let stripped = pyStrip(removeAnswerFormat(q))
    return stripped.isEmpty ? q : stripped
}

/// \bNEED_ROWS\b, case ignored.
func containsNeedRows(_ text: String) -> Bool {
    let u = Array(text.unicodeScalars)
    for i in u.indices {
        guard let end = matchWord(u, i, "need_rows") else { continue }
        if i > 0, isWordScalar(u[i - 1]) { continue }
        if end < u.count, isWordScalar(u[end]) { continue }
        return true
    }
    return false
}

/// The contents of the first ``` fence (after an optional language name line), or nil.
private func fenceContent(_ s: String) -> String? {
    let u = Array(s.unicodeScalars)
    func fence(at i: Int) -> Bool { i + 2 < u.count && u[i] == "`" && u[i + 1] == "`" && u[i + 2] == "`" }
    guard let a = u.indices.first(where: fence) else { return nil }
    var start = a + 3
    var k = start
    while k < u.count, u[k].isASCII, u[k] == "_" || u[k].properties.isAlphabetic || isAsciiDigit(UInt8(u[k].value)) { k += 1 }
    if k < u.count, u[k] == "\n" { start = k + 1 }
    guard let b = (start..<u.count).first(where: fence) else { return nil }
    return String(String.UnicodeScalarView(u[start..<b]))
}

/// Python's str.splitlines.
private func pySplitLines(_ s: String) -> [String] {
    let u = Array(s.unicodeScalars)
    var lines: [String] = []
    var start = 0, i = 0
    while i < u.count {
        switch u[i].value {
        case 0x0A, 0x0B, 0x0C, 0x1C, 0x1D, 0x1E, 0x85, 0x2028, 0x2029:
            lines.append(String(String.UnicodeScalarView(u[start..<i])))
            i += 1
            start = i
        case 0x0D:
            lines.append(String(String.UnicodeScalarView(u[start..<i])))
            i += (i + 1 < u.count && u[i + 1] == "\n") ? 2 : 1
            start = i
        default:
            i += 1
        }
    }
    if start < u.count { lines.append(String(String.UnicodeScalarView(u[start...]))) }
    return lines
}

/// (?i)^(?:expression|query|answer|compute)\s*:\s* removed.
private func stripLabel(_ line: String) -> String {
    let u = Array(line.unicodeScalars)
    for word in ["expression", "query", "answer", "compute"] {
        guard var j = matchWord(u, 0, word) else { continue }
        while j < u.count, isPySpace(u[j]) { j += 1 }
        guard j < u.count, u[j] == ":" else { continue }
        j += 1
        while j < u.count, isPySpace(u[j]) { j += 1 }
        return String(String.UnicodeScalarView(u[j...]))
    }
    return line
}

private func stripBackticks(_ line: String) -> String {
    let u = line.unicodeScalars
    if u.count >= 2, u.first == "`", u.last == "`" { return pyStrip(u.dropFirst().dropLast()) }
    return line
}

func computeParseAnswer(_ text: String?) -> String? {
    guard let text, !text.isEmpty else { return nil }
    if containsNeedRows(text) { return nil }
    var cleaned = pyStrip(text)
    if let inner = fenceContent(cleaned) { cleaned = pyStrip(inner) }
    for raw in pySplitLines(cleaned) {
        var line = pyStrip(raw)
        if line.isEmpty { continue }
        line = pyStrip(stripLabel(line))
        line = stripBackticks(line)
        if line.hasSuffix(".") { line = pyStrip(line.unicodeScalars.dropLast()) }
        line = stripBackticks(line)
        if line.isEmpty { continue }
        if (try? computeParse(line)) != nil { return line }
    }
    return nil
}
