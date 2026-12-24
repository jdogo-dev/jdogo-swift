// Compute evaluation: filters and aggregates over records, with exact sums.

struct ComputeEvalError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// Any other failure, reported as "Evaluation error: ...".
struct ComputeOtherError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// ------------------------------------------------------------------ value helpers

extension JDogoValue {
    var isComputeNumber: Bool {
        switch self {
        case .int, .bigInt, .double: return true
        default: return false
        }
    }

    var isWholeNumber: Bool {
        switch self {
        case .int, .bigInt: return true
        default: return false
        }
    }

    /// The type name the other SDKs' messages use (Python's).
    var computeTypeName: String {
        switch self {
        case .null: return "NoneType"
        case .bool: return "bool"
        case .int, .bigInt: return "int"
        case .double: return "float"
        case .string: return "str"
        case .array: return "list"
        case .object: return "dict"
        }
    }

    /// Text for messages and group keys, as the reference implementation prints values.
    var computeText: String {
        switch self {
        case .null: return "None"
        case .bool(let b): return b ? "True" : "False"
        case .int(let i): return String(i)
        case .bigInt(let s): return s
        case .double(let d): return pyFloat(d)
        case .string(let s): return s
        default: return computeRepr
        }
    }

    var computeRepr: String {
        switch self {
        case .string(let s):
            var out = "'"
            for ch in s {
                if ch == "\\" || ch == "'" { out.append("\\") }
                out.append(ch)
            }
            return out + "'"
        case .array(let a): return "[" + a.map(\.computeRepr).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.entries.map { JDogoValue.string($0.key).computeRepr + ": " + $0.value.computeRepr }.joined(separator: ", ") + "}"
        default: return computeText
        }
    }
}

func pyFloat(_ d: Double) -> String {
    if d.isNaN { return "nan" }
    if d.isInfinite { return d > 0 ? "inf" : "-inf" }
    return d.description
}

/// Code point order, as text compares in every SDK.
func codePointLess(_ a: String, _ b: String) -> Bool {
    a.unicodeScalars.lexicographicallyPrecedes(b.unicodeScalars)
}

/// A number as a Double (approximate past 2^53).
func computeDouble(_ v: JDogoValue) -> Double {
    v.doubleValue ?? .nan
}

/// A key equal for values the reference implementation treats as the same dictionary key: 1, 1.0 and true agree.
func groupKey(_ v: JDogoValue) throws -> ExactString {
    switch v {
    case .bool(let b): return ExactString("n:" + (b ? "1" : "0"))
    case .int, .bigInt, .double: return ExactString("n:" + numberKey(v))
    case .string(let s): return ExactString("s:" + s)
    case .null: return ExactString("z:")
    case .array, .object: throw ComputeOtherError("unhashable type: '\(v.computeTypeName)'")
    }
}

/// Numbers that compare equal share a key: whole numbers as their exact digits.
func numberKey(_ v: JDogoValue) -> String {
    switch v {
    case .int(let i): return String(i)
    case .bigInt(let s): return s
    case .double(let d):
        if d.isFinite && d == d.rounded(.towardZero) { return wholeDoubleDigits(d) }
        return pyFloat(d)
    default: return ""
    }
}

// ------------------------------------------------------------------ path resolution and lookup

private func isLengthWord(_ s: String) -> Bool {
    let l = s.lowercased()
    return l == "length" || l == "size"
}

/// A leaf name that is not a top-level column but sits under exactly one nested object or list (city for
/// customer.city) is completed in place. Anything else is left for validation.
func resolvePath(_ path: ComputePath?, _ rows: [JDogoValue]) {
    guard let path, let head = path.parts.first, !rows.isEmpty else { return }
    let sample = rows.prefix(200).compactMap(\.objectValue)
    if sample.contains(where: { $0.contains(head) }) || isLengthWord(head) { return }
    var parents: [String] = []
    for r in sample {
        r.forEach { k, v in
            var hit = false
            if case .object(let o) = v, o.contains(head) { hit = true }
            if case .array(let a) = v, a.contains(where: { $0.objectValue?.contains(head) == true }) { hit = true }
            if hit, !parents.contains(where: { same($0, k) }) { parents.append(k) }
        }
    }
    if parents.count == 1 { path.parts.insert(parents[0], at: 0) }
}

func resolveQuery(_ q: ComputeQuery, _ rows: [JDogoValue]) {
    switch q.agg {
    case .agg(let a): resolvePath(a.path, rows)
    case .groupBy(let g):
        resolvePath(g.groupPath, rows)
        resolvePath(g.agg.path, rows)
    case .ratio(let r):
        resolveQuery(r.num, rows)
        if let den = r.den { resolveQuery(den, rows) }
    }
    for p in q.cond?.paths ?? [] { resolvePath(p, rows) }
}

func validatePath(_ path: ComputePath, _ rows: [JDogoValue]) throws {
    guard !path.parts.isEmpty, !rows.isEmpty else { return }
    var level = rows
    for curr in path.parts {
        var next: [JDogoValue] = []
        var found = false
        for obj in level {
            switch obj {
            case .object(let o):
                if let v = o[curr] {
                    found = true
                    next.append(v)
                }
            case .array(let items):
                if isLengthWord(curr) { found = true }
                for item in items {
                    if case .object(let o) = item, let v = o[curr] {
                        found = true
                        next.append(v)
                    }
                }
            default: break
            }
        }
        if !found { throw ComputeEvalError("Unknown column '\(curr)'") }
        level = next
    }
}

/// The leaf values a path leads to; a missing key gives [null].
func pathValues(_ obj: JDogoValue, _ path: ArraySlice<String>) throws -> [JDogoValue] {
    if case .null = obj { return [.null] }
    guard let curr = path.first else { return [obj] }
    let rest = path.dropFirst()
    switch obj {
    case .object(let o):
        guard let v = o[curr] else { return [.null] }
        if rest.isEmpty { return [v] }
        return try pathValues(v, rest)
    case .array(let items):
        if path.count == 1, isLengthWord(curr), !(items.first?.objectValue?.contains(curr) ?? false) {
            return [.int(Int64(items.count))]
        }
        var res: [JDogoValue] = []
        for item in items { res += try pathValues(item, path) }
        return res
    default:
        throw ComputeEvalError("Cannot traverse path '\(curr)' on non-object \(obj.computeTypeName)")
    }
}

/// For each place the path leads to, whether its last field is there (null counts as there).
func fieldPresent(_ obj: JDogoValue, _ path: ArraySlice<String>) -> [Bool] {
    guard let head = path.first else { return [true] }
    if case .array(let items) = obj { return items.flatMap { fieldPresent($0, path) } }
    guard case .object(let o) = obj, let next = o[head] else { return [false] }
    if path.count == 1 { return [true] }
    if case .null = next { return [false] }
    return fieldPresent(next, path.dropFirst())
}

func compareValues(_ a: JDogoValue, _ op: String, _ b: JDogoValue) throws -> Bool {
    if a.isNull || b.isNull {
        if op == "=" { return a.isNull && b.isNull }
        if op == "!=" { return !(a.isNull && b.isNull) }
        return false
    }
    if a.isComputeNumber != b.isComputeNumber {
        throw ComputeEvalError("Type mismatch: cannot compare \(a.computeTypeName) with \(b.computeTypeName)")
    }
    if case .bool(let x) = a, case .bool(let y) = b {
        if op == "=" { return x == y }
        if op == "!=" { return x != y }
        throw ComputeEvalError("Unsupported operator '\(op)' for booleans")
    }
    if a.boolValue != nil || b.boolValue != nil {
        throw ComputeEvalError("Type mismatch: cannot compare boolean with \(b.computeTypeName)")
    }
    let c: Int?
    if case .string(let x) = a, case .string(let y) = b {
        c = same(x, y) ? 0 : (codePointLess(x, y) ? -1 : 1)
    } else if a.isComputeNumber {
        c = compareNumbers(a, b) // nil for NaN: only != holds
    } else {
        throw ComputeEvalError("Unsupported comparison between \(a.computeTypeName) and \(b.computeTypeName)")
    }
    guard let c else { return op == "!=" }
    switch op {
    case "=": return c == 0
    case "!=": return c != 0
    case "<": return c < 0
    case "<=": return c <= 0
    case ">": return c > 0
    case ">=": return c >= 0
    default: throw ComputeEvalError("Unsupported comparison between \(a.computeTypeName) and \(b.computeTypeName)")
    }
}

private func flattenAnd(_ c: ComputeCond) -> [ComputeCond] {
    if case .and(let l, let r) = c.kind { return flattenAnd(l) + flattenAnd(r) }
    return [c]
}

private func isItemCond(_ c: ComputeCond, _ listName: String) -> Bool {
    let paths = c.paths
    if paths.isEmpty { return false }
    for p in paths {
        if p.parts[0] != listName || p.parts.count < 2 { return false }
        if p.parts.count == 2 && (p.parts[1] == "length" || p.parts[1] == "size") { return false }
    }
    return true
}

func evalCond(_ cond: ComputeCond, _ row: JDogoValue) throws -> Bool {
    switch cond.kind {
    case .or(let l, let r):
        return try evalCond(l, row) || evalCond(r, row)
    case .and:
        let conjuncts = flattenAnd(cond)
        var handled = Set<ObjectIdentifier>()
        if case .object(let o) = row {
            // Conditions on fields of one list hold together for one item: items.sku = "A" and items.qty > 2.
            for (key, value) in o.entries {
                guard case .array(let items) = value else { continue }
                let itemConds = conjuncts.filter { isItemCond($0, key) }
                if itemConds.count > 1 {
                    var matched = false
                    for item in items {
                        let sub = JDogoValue.object(JDogoObject([(key, .array([item]))]))
                        if try itemConds.allSatisfy({ try evalCond($0, sub) }) {
                            matched = true
                            break
                        }
                    }
                    if !matched { return false }
                    for c in itemConds { handled.insert(ObjectIdentifier(c)) }
                }
            }
        }
        for c in conjuncts where !handled.contains(ObjectIdentifier(c)) {
            if try !evalCond(c, row) { return false }
        }
        return true
    case .not(let inner):
        return try !evalCond(inner, row)
    case .compare(let path, let op, let value):
        for v in try pathValues(row, path.parts[...]) {
            if try compareValues(v, op, value) { return true }
        }
        return false
    case .isIn(let path, let targets):
        for v in try pathValues(row, path.parts[...]) where !v.isNull {
            for t in targets {
                if try compareValues(v, "=", t) { return true }
            }
        }
        return false
    case .isNull(let path):
        return try pathValues(row, path.parts[...]).contains { $0.isNull }
    case .isNotNull(let path):
        return try pathValues(row, path.parts[...]).contains { !$0.isNull }
    case .isMissing(let path):
        return !fieldPresent(row, path.parts[...]).contains(true)
    case .isPresent(let path):
        return fieldPresent(row, path.parts[...]).contains(true)
    }
}

/// The values of an aggregate in one row. When the path goes through a list of objects, only items that pass the
/// item-level conditions count.
func collectAggregateValues(_ row: JDogoValue, _ aggPath: [String], _ cond: ComputeCond?) throws -> [JDogoValue] {
    let top = aggPath[0]
    if case .object(let o) = row, case .array(let items)? = o[top] {
        var res: [JDogoValue] = []
        for item in items {
            var matches = true
            if let cond {
                do {
                    matches = try evalCond(cond, .object(JDogoObject([(top, .array([item]))])))
                } catch is ComputeEvalError {
                    matches = true // the condition looks at fields outside this item
                }
            }
            if matches { res += try pathValues(item, aggPath.dropFirst()) }
        }
        return res
    }
    return try pathValues(row, aggPath[...])
}

/// The top-level unique ID column used for row references: named id, *_id or *Id, with no empty value.
func findIdColumn(_ data: [JDogoValue]) -> String? {
    guard case .object(let first)? = data.first else { return nil }
    for c in first.keys {
        let lower = c.lowercased()
        guard lower == "id" || lower.hasSuffix("_id") || c.hasSuffix("Id") else { continue }
        var seen = Set<ExactString>()
        var ok = true
        for row in data {
            let v = row.objectValue?[c] ?? .null
            switch v {
            case .null: ok = false
            case .string(let s) where s.isEmpty: ok = false
            case .double(let d) where d.isNaN: ok = false
            default: break
            }
            if !ok { break }
            seen.insert(ExactString(v.computeText))
        }
        if ok && seen.count == data.count { return c }
    }
    return nil
}

// ------------------------------------------------------------------ evaluator

let computeMaxRows = 1_000_000
let computeRowRefsCap = 1000

private func success(_ value: JDogoValue, _ matched: Int, _ refs: [JDogoValue], _ capped: Bool) -> JDogoComputeResult {
    JDogoComputeResult(ok: true, value: value, matchedRows: matched, rowRefs: refs, rowRefsCapped: capped, error: nil)
}

func computeFailure(_ error: String) -> JDogoComputeResult {
    JDogoComputeResult(ok: false, value: .null, matchedRows: 0, rowRefs: [], rowRefsCapped: false, error: error)
}

private func minMax(_ values: [JDogoValue], max: Bool) -> JDogoValue {
    var best = values[0]
    for v in values.dropFirst() {
        let c: Int
        if case .string(let x) = v, case .string(let y) = best {
            c = same(x, y) ? 0 : (codePointLess(x, y) ? -1 : 1)
        } else {
            c = compareNumbers(v, best) ?? 0
        }
        if max ? c > 0 : c < 0 { best = v }
    }
    return best
}

func computeEvaluate(_ query: ComputeQuery, _ data: [JDogoValue], withRefs: Bool) -> JDogoComputeResult {
    if case .ratio(let r) = query.agg { return evaluateRatio(r, data, withRefs: withRefs) }
    do {
        let aggName = query.agg.name
        if data.isEmpty {
            switch query.agg {
            case .groupBy(let g):
                let many = g.rankAll || g.having != nil || (g.limit ?? 1) > 1
                return success(many ? .array([]) : .null, 0, [], false)
            default:
                return success(["count", "count_distinct", "sum"].contains(aggName) ? .int(0) : .null, 0, [], false)
            }
        }

        var paths: [ComputePath] = []
        switch query.agg {
        case .groupBy(let g):
            paths.append(g.groupPath)
            if let p = g.agg.path { paths.append(p) }
        case .agg(let a):
            if let p = a.path { paths.append(p) }
        case .ratio: break
        }
        paths += query.cond?.paths ?? []
        for p in paths { try validatePath(p, data) }

        let matching: [JDogoValue]
        if let cond = query.cond {
            matching = try data.filter { try evalCond(cond, $0) }
        } else {
            matching = data
        }
        let matched = matching.count
        var refs: [JDogoValue] = []
        if withRefs {
            let idCol = findIdColumn(data)
            for (idx, row) in data.enumerated() {
                if refs.count >= computeRowRefsCap { break }
                if try query.cond == nil || evalCond(query.cond!, row) {
                    if let idCol, case .object(let o) = row, let id = o[idCol] {
                        refs.append(id)
                    } else {
                        refs.append(.int(Int64(idx)))
                    }
                }
            }
        }
        let capped = withRefs && matched > computeRowRefsCap

        if case .groupBy(let g) = query.agg {
            return try evaluateGroupBy(g, query.cond, matching, matched, refs, capped)
        }
        guard case .agg(let agg) = query.agg else { return computeFailure("Unknown aggregate \(aggName)") }

        if aggName == "count" { return success(.int(Int64(matched)), matched, refs, capped) }

        guard let aggPath = agg.path?.parts else { return computeFailure("Aggregate '\(aggName)' requires path") }

        if aggName == "count_distinct" {
            var unique = Set<ExactString>()
            for r in matching {
                for v in try collectAggregateValues(r, aggPath, query.cond) where !v.isNull {
                    switch v {
                    case .bool(let b): unique.insert(ExactString("b:" + (b ? "1" : "0")))
                    case .int, .bigInt, .double: unique.insert(ExactString("n:" + numberKey(v)))
                    case .string(let s): unique.insert(ExactString("s:" + s))
                    default: throw ComputeOtherError("unhashable type: '\(v.computeTypeName)'")
                    }
                }
            }
            return success(.int(Int64(unique.count)), matched, refs, capped)
        }

        var values: [JDogoValue] = []
        for r in matching {
            for v in try collectAggregateValues(r, aggPath, query.cond) where !v.isNull {
                if case .string = v, aggName == "min" || aggName == "max" {
                    values.append(v) // text and ISO timestamps compare as text
                    continue
                }
                if !v.isComputeNumber { return computeFailure("Non-numeric value in \(aggName): \(v.computeText)") }
                values.append(v)
            }
        }
        if !values.isEmpty, aggName == "min" || aggName == "max" {
            let text = values.filter { $0.stringValue != nil }.count
            if text > 0 && text < values.count { return computeFailure("Mixed text and numbers in \(aggName)") }
        }
        if values.contains(where: { if case .double(let d) = $0 { return !d.isFinite } else { return false } }) {
            return computeFailure("Value out of range in \(aggName): a value is not a finite number")
        }
        switch aggName {
        case "sum":
            return success(values.isEmpty ? .int(0) : exactSum(values), matched, refs, capped)
        case "avg":
            if values.isEmpty { return success(.null, matched, refs, capped) }
            let avg = exactAverage(values)
            if !avg.isFinite { return computeFailure("Value out of range in avg: the result is not a finite number") }
            return success(.double(avg), matched, refs, capped)
        case "min", "max":
            if values.isEmpty { return success(.null, matched, refs, capped) }
            return success(minMax(values, max: aggName == "max"), matched, refs, capped)
        case "median":
            if values.isEmpty { return success(.null, matched, refs, capped) }
            let ordered = values.enumerated().sorted { x, y in
                let c = compareNumbers(x.element, y.element) ?? 0
                return c != 0 ? c < 0 : x.offset < y.offset
            }.map { $0.element }
            let mid = ordered.count / 2
            if ordered.count % 2 == 1 { return success(ordered[mid], matched, refs, capped) }
            // halve first: the midpoint of two large values does not overflow
            return success(.double(computeDouble(ordered[mid - 1]) / 2 + computeDouble(ordered[mid]) / 2), matched, refs, capped)
        default:
            return computeFailure("Unknown aggregate \(aggName)")
        }
    } catch let e as ComputeEvalError {
        return computeFailure(e.message)
    } catch let e as ComputeOtherError {
        return computeFailure("Evaluation error: \(e.message)")
    } catch {
        return computeFailure("Evaluation error: \(error)")
    }
}

private func evaluateGroupBy(_ g: ComputeGroupBy, _ cond: ComputeCond?, _ matching: [JDogoValue], _ matched: Int,
                             _ refs: [JDogoValue], _ capped: Bool) throws -> JDogoComputeResult {
    var keys: [JDogoValue] = []
    var rowsOf: [[JDogoValue]] = []
    var index: [ExactString: Int] = [:]
    for r in matching {
        for gv in try pathValues(r, g.groupPath.parts[...]) where !gv.isNull {
            let k = try groupKey(gv)
            if let i = index[k] {
                rowsOf[i].append(r)
            } else {
                index[k] = keys.count
                keys.append(gv)
                rowsOf.append([r])
            }
        }
    }
    if keys.isEmpty { return success(.null, matched, refs, capped) }

    let sub = g.agg
    var scores: [(score: Double, idx: Int, key: JDogoValue)] = []
    for (i, key) in keys.enumerated() {
        var score: Double?
        if sub.name == "count" {
            score = Double(rowsOf[i].count)
        } else {
            var vals: [JDogoValue] = []
            for r in rowsOf[i] {
                for v in try collectAggregateValues(r, sub.path!.parts, cond) where !v.isNull {
                    if !v.isComputeNumber { return computeFailure("Non-numeric value in \(sub.name): \(v.computeText)") }
                    vals.append(v)
                }
            }
            if vals.isEmpty {
                score = sub.name == "sum" ? 0 : nil
            } else if vals.contains(where: { if case .double(let d) = $0 { return !d.isFinite } else { return false } }) {
                let total = vals.map(computeDouble).reduce(0, +)
                score = sub.name == "sum" ? total : total / Double(vals.count)
            } else if sub.name == "sum" {
                // the exact total, rounded once: groups rank by the totals they report
                var total = ExactDecimal.zero
                for v in vals { if let d = ExactDecimal(asWritten: v) { total = total + d } }
                score = total.double
            } else {
                score = exactAverage(vals)
            }
        }
        if let score { scores.append((score, i, key)) }
    }

    if let having = g.having {
        var out: [JDogoValue] = []
        for s in scores {
            if try compareValues(.double(s.score), having.op, having.bound) { out.append(s.key) }
        }
        return success(.array(out), matched, refs, capped)
    }
    if g.rankAll {
        let ordered = scores.sorted { $0.score != $1.score ? $0.score > $1.score : $0.idx < $1.idx }
        return success(.array(ordered.map { $0.key }), matched, refs, capped)
    }
    if let limit = g.limit, limit > 1 {
        let top = g.order == "top"
        let ordered = scores.sorted { $0.score != $1.score ? (top ? $0.score > $1.score : $0.score < $1.score) : $0.idx < $1.idx }
        if ordered.count > limit && ordered[limit - 1].score == ordered[limit].score {
            let cut = ordered[limit - 1].score
            let tied = ordered.filter { $0.score == cut }.map { $0.key.computeText }
            return computeFailure("Tie at position \(limit) between groups: \(tied.joined(separator: ", "))")
        }
        return success(.array(ordered.prefix(limit).map { $0.key }), matched, refs, capped)
    }
    if scores.isEmpty { return success(.null, matched, refs, capped) }
    let top = g.order == "top"
    let ordered = scores.sorted { $0.score != $1.score ? (top ? $0.score > $1.score : $0.score < $1.score) : $0.idx < $1.idx }
    let win = ordered[0].score
    let tied = ordered.filter { $0.score == win }
    if tied.count > 1 {
        let names = tied.sorted { $0.idx < $1.idx }.map { $0.key.computeText }
        return computeFailure("Tie between groups: \(names.joined(separator: ", "))")
    }
    return success(ordered[0].key, matched, refs, capped)
}

private func evaluateRatio(_ r: ComputeRatio, _ data: [JDogoValue], withRefs: Bool) -> JDogoComputeResult {
    if r.den == nil && r.num.agg.name != "count" {
        let numAgg = describeAggregate(r.num.agg)
        return computeFailure("\(r.name) of \(numAgg) needs a denominator, for example \(r.name)(\(describeQuery(r.num)), \(numAgg))")
    }
    let num = computeEvaluate(r.num, data, withRefs: withRefs)
    if !num.ok { return num }
    let denValue: JDogoValue
    if let den = r.den {
        let d = computeEvaluate(den, data, withRefs: false)
        if !d.ok { return d }
        denValue = d.value
    } else {
        denValue = .int(Int64(data.count))
    }
    for v in [num.value, denValue] where !v.isComputeNumber {
        return computeFailure("\(r.name) needs numeric parts, got \(v.computeRepr)")
    }
    if compareNumbers(denValue, .int(0)) == 0 { return computeFailure("\(r.name): the denominator is 0") }
    let value = computeDouble(num.value) / computeDouble(denValue)
    return JDogoComputeResult(ok: true, value: .double(r.percent ? value * 100 : value), matchedRows: num.matchedRows,
                              rowRefs: num.rowRefs, rowRefsCapped: num.rowRefsCapped, error: nil)
}

// ------------------------------------------------------------------ printing queries (for messages)

func describeAggregate(_ a: ComputeAggregate) -> String {
    switch a {
    case .agg(let x):
        if x.name == "count_distinct", let p = x.path { return "count distinct(\(p.joined))" }
        if let p = x.path { return "\(x.name)(\(p.joined))" }
        return x.name
    case .groupBy(let g):
        let lead = g.rankAll ? "rank " : ((g.limit ?? 0) > 1 ? "\(g.order) \(g.limit!) " : (g.order == "bottom" ? "bottom " : ""))
        let tail = g.having.map { " having \($0.op) \($0.bound.computeText)" } ?? ""
        return "\(lead)group by \(g.groupPath.joined) with \(describeAggregate(.agg(g.agg)))\(tail)"
    case .ratio(let r):
        return "\(r.name)(\(describeQuery(r.num))\(r.den.map { ", " + describeQuery($0) } ?? ""))"
    }
}

func describeQuery(_ q: ComputeQuery) -> String {
    guard let c = q.cond else { return describeAggregate(q.agg) }
    return "\(describeAggregate(q.agg)) where \(describeCond(c))"
}

private func describeLiteral(_ v: JDogoValue) -> String {
    if case .string(let s) = v { return pyJSONString(s) }
    return v.computeText
}

func describeCond(_ c: ComputeCond) -> String {
    switch c.kind {
    case .or(let l, let r): return "(\(describeCond(l)) or \(describeCond(r)))"
    case .and(let l, let r): return "(\(describeCond(l)) and \(describeCond(r)))"
    case .not(let i): return "not \(describeCond(i))"
    case .compare(let p, let op, let v): return "\(p.joined) \(op) \(describeLiteral(v))"
    case .isIn(let p, let vs): return "\(p.joined) in [\(vs.map(describeLiteral).joined(separator: ", "))]"
    case .isNull(let p): return "\(p.joined) is null"
    case .isNotNull(let p): return "\(p.joined) is not null"
    case .isMissing(let p): return "\(p.joined) is missing"
    case .isPresent(let p): return "\(p.joined) is present"
    }
}
