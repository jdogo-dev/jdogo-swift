// The data block of a JDogo query prompt, used by the full view of JDogoCompute.prompt: the readable JDogo text
// of the data under a plain-language instruction naming only the header features it uses, with the row count in
// the data label ("Data (3 rows):") and numbered rows from 20 rows. A port of Python's instruction_for and
// layout_counted (_legible.py) and Java's JDogoAI.instructionFor: the text is byte for byte theirs.
//
// The text is scanned as UTF-8 bytes: every delimiter is ASCII, so the results are those of Python's code-point
// scans, and "\r\n" is not one character as it is for Swift's String.

private let conciseInstruction = "JDogo: '@' header (^P prefix, $S suffix), rows newline-separated, '~' null."
private let dictInstruction = "JDogo: '@' header (dictionary '@v1;v2' indexed 0,1..), rows newline-separated, '~' null."
private let constNote = "'col=V' means every row has value V; that column is not repeated in the rows."
private let numberRowsFrom = 20
private let rowNumberNote =
    "Rows are numbered 1., 2., ... to help counting; the numbers are not part of the data, and answers should not quote rows."

private typealias Bytes = [UInt8]

private struct HeaderError: Error {}

private final class HeaderSpec {
    var raw = ""
    var name = ""
    var prefix: String?
    var suffix: String?
    var constant: String?
    var kind = 0
    var wrapped = false
    var sub: [HeaderSpec] = []
}

/// Python's format_query_prompt("", data, mode="auto") without its trailing "Question: " line.
func computeDataBlock(_ data: JDogoValue) -> String {
    let body: String
    switch data {
    case .array, .object: body = encodeReadableText(data, question: "", denseRows: false)
    default: body = data.computeText
    }
    let prompt = Bytes(layoutCounted(instructionFor(body), body, "").utf8)
    let cut = find(prompt, Bytes("\n\nQuestion:".utf8), from: 0) ?? prompt.count
    return pyStrip(text(prompt[0..<cut]))
}

// ------------------------------------------------------------------ byte helpers

private func text<C: Collection>(_ b: C) -> String where C.Element == UInt8 { String(decoding: b, as: UTF8.self) }

private func find(_ s: Bytes, _ needle: Bytes, from: Int) -> Int? {
    guard needle.count <= s.count else { return nil }
    var i = from
    while i + needle.count <= s.count {
        if s[i..<(i + needle.count)].elementsEqual(needle) { return i }
        i += 1
    }
    return nil
}

private func has(_ s: Bytes, _ needle: String) -> Bool { find(s, Bytes(needle.utf8), from: 0) != nil }

private func starts(_ s: Bytes, _ prefix: String, at i: Int = 0) -> Bool {
    let p = Bytes(prefix.utf8)
    return i + p.count <= s.count && s[i..<(i + p.count)].elementsEqual(p)
}

private func ends(_ s: Bytes, _ suffix: String) -> Bool {
    let p = Bytes(suffix.utf8)
    return p.count <= s.count && s[(s.count - p.count)...].elementsEqual(p)
}

private func lines(_ s: Bytes) -> [Bytes] { s.split(separator: 0x0A, omittingEmptySubsequences: false).map { Bytes($0) } }

private func byte(_ c: Character) -> UInt8 { c.asciiValue! }

// ------------------------------------------------------------------ instruction

private func instructionFor(_ payloadText: String) -> String {
    let payload = Bytes(payloadText.utf8)
    if payload.isEmpty || payload[0] != byte("@") { return conciseInstruction }
    let nl = payload.firstIndex(of: 0x0A)
    if starts(payload, "@:") {
        let cols = text(payload[2..<(nl ?? payload.count)])
        let rows = payload.filter { $0 == 0x0A }.count
        let lead = cols.isEmpty ? "Each row lists" : "Each row starts with \(cols.replacingAll(",", ", ")) (comma-separated), then lists"
        let nullNote = has(payload, "=~") || has(payload, ",~") ? " '~' is null." : ""
        return "Data has \(countText(rows)), one per line after the '@:' header line. \(lead) only the other fields it has,"
            + " as name=value separated by spaces; a field not listed is missing from that row.\(nullNote)"
    }
    var header = Bytes(payload[1..<(nl ?? payload.count)])
    let body = nl.map { Bytes(payload[($0 + 1)...]) } ?? []
    if header.contains(byte(";")) || header.contains(byte("+")) {
        return header.contains(byte(";")) ? dictInstruction : conciseInstruction
    }
    let keyed = starts(header, "{}")
    if keyed { header = Bytes(header[2...]) }
    guard let specs = try? parseHeader(header) else { return conciseInstruction }
    let nulls = starts(body, "~,") || has(body, ",~,") || has(body, ",~\n") || has(body, "\n~,") || ends(body, ",~")
    let bodyLines = lines(body)
    let rows = bodyLines.filter { !$0.isEmpty }.count
    let empty = bodyLines.contains { starts($0, ",") || ends($0, ",") || has($0, ",,") }
    var cells: [String] = []
    var notes: [String] = []
    let nested = describe(specs, &cells, &notes, "", "")
    let rowsText = countText(rows)
    var out: String
    if nested {
        let key = keyed ? "key, " : ""
        out = "Data is a table of \(rowsText), one per line after the '@' header line. Each row's cells, in order: "
            + "\(key)\(cells.joined(separator: ", "))."
    } else {
        out = "Data is a CSV table of \(rowsText): the first line (after '@') names the columns, then one row per line."
        if keyed { out += " '@{}': each row starts with its key name." }
    }
    for n in notes { out += " " + n }
    if nulls { out += " '~' is null." }
    if empty { out += " An empty cell means the row does not have that field." }
    return out
}

/// "all N rows (the complete result...)": told only "N rows", a model that cannot count the lines by eye takes the
/// table for a summary or a cut-off page and fetches again.
private func countText(_ rows: Int) -> String {
    if rows < 2 { return rows == 1 ? "1 row" : "\(rows) rows" }
    return "all \(rows) rows (the complete result; nothing was left out)"
}

private func describe(_ specs: [HeaderSpec], _ cells: inout [String], _ notes: inout [String], _ rel: String, _ abs: String) -> Bool {
    var nested = false
    for s in specs {
        if s.constant != nil {
            if !notes.contains(constNote) { notes.append(constNote) }
            continue
        }
        if s.kind == 1 && !s.wrapped {
            nested = true
            _ = describe(s.sub, &cells, &notes, rel + s.name + ".", abs + s.name + ".")
            continue
        }
        let path = abs + s.name
        let name = rel + s.name
        cells.append(Bytes(name.utf8).contains(byte(",")) ? "\"" + name + "\"" : name)
        if s.kind == 1 || s.kind == 2 {
            nested = true
            var sub: [String] = []
            var inner: [String] = []
            _ = describe(s.sub, &sub, &inner, "", path + ".")
            if s.kind == 1 {
                notes.append("\(path) is written as (\(sub.joined(separator: ","))), left empty when missing.")
            } else {
                let fields = sub.joined(separator: ",")
                let entry = s.wrapped ? "(\(fields)) or ~" : fields
                notes.append("\(path) is a list in [ ] with one entry per ';'; each entry is \(entry).")
            }
            for n in inner where n != constNote || !notes.contains(n) { notes.append(n) }
        } else if s.prefix != nil || s.suffix != nil {
            let what: String
            if let p = s.prefix, let x = s.suffix {
                what = "starts with '\(p)' and ends with '\(x)'"
            } else if let p = s.prefix {
                what = "starts with '" + p + "'"
            } else {
                what = "ends with '" + s.suffix! + "'"
            }
            notes.append("In column \(path) (header '\(s.raw)'), every value \(what); the rows leave that part out.")
        }
    }
    return nested
}

// ------------------------------------------------------------------ header parser

private func scanHeaderValue(_ h: Bytes, _ start: Int, _ stops: String) -> Int {
    let stopBytes = Bytes(stops.utf8)
    var p = start
    var depth = 0
    while p < h.count {
        let c = h[p]
        if c == byte("\"") {
            p += 1
            while p < h.count && h[p] != byte("\"") {
                if h[p] == byte("\\") { p += 1 }
                p += 1
            }
            p += 1
            continue
        }
        if c == byte("[") || c == byte("{") || c == byte("(") {
            if depth == 0 && stopBytes.contains(c) { return p }
            depth += 1
        } else if c == byte("]") || c == byte("}") || c == byte(")") {
            if depth == 0 { return p }
            depth -= 1
        } else if depth == 0 && stopBytes.contains(c) {
            return p
        }
        p += 1
    }
    return p
}

/// h[from..<to] without its quotes; ends past the header (after an unclosed quote) are clamped, as Python slices.
private func unquoteHeader(_ h: Bytes, _ from: Int, _ to: Int) -> String {
    let lo = min(from, h.count)
    let s = Bytes(h[lo..<max(lo, min(to, h.count))])
    if s.count >= 2 && s[0] == byte("\"") && s[s.count - 1] == byte("\"") {
        return text(s[1..<(s.count - 1)]).replacingAll("\\\"", "\"").replacingAll("\\\\", "\\")
    }
    return text(s)
}

private func parseHeader(_ h: Bytes) throws -> [HeaderSpec] {
    var p = 0
    let out = try parseSpecs(h, &p, false)
    if p != h.count { throw HeaderError() }
    return out
}

private func parseSpecs(_ h: Bytes, _ p: inout Int, _ inner: Bool) throws -> [HeaderSpec] {
    var out: [HeaderSpec] = []
    while p < h.count {
        let s = HeaderSpec()
        let start = p
        var e = scanHeaderValue(h, p, "{[?^$=,")
        s.name = unquoteHeader(h, p, e)
        p = e
        if p < h.count && (h[p] == byte("{") || starts(h, "?{", at: p)) {
            s.kind = 1
            s.wrapped = h[p] == byte("?")
            p += s.wrapped ? 2 : 1
            s.sub = try parseSpecs(h, &p, true)
        } else if starts(h, "[]", at: p) {
            s.kind = 2
            p += 2
            if p < h.count && h[p] == byte("?") {
                s.wrapped = true
                p += 1
            }
            if p >= h.count || h[p] != byte("{") { throw HeaderError() }
            p += 1
            s.sub = try parseSpecs(h, &p, true)
        } else {
            if p < h.count && h[p] == byte("=") {
                e = scanHeaderValue(h, p + 1, ",")
                s.constant = unquoteHeader(h, p + 1, e)
                p = e
            }
            if p < h.count && h[p] == byte("^") {
                e = scanHeaderValue(h, p + 1, "$,")
                s.prefix = unquoteHeader(h, p + 1, e)
                p = e
            }
            if p < h.count && h[p] == byte("$") {
                e = scanHeaderValue(h, p + 1, ",")
                s.suffix = unquoteHeader(h, p + 1, e)
                p = e
            }
        }
        s.raw = text(h[min(start, h.count)..<min(max(start, p), h.count)])
        out.append(s)
        if p >= h.count { break }
        let c = h[p]
        if c == byte(",") {
            p += 1
            continue
        }
        if c == byte("}") && inner {
            p += 1
            return out
        }
        throw HeaderError()
    }
    if inner { throw HeaderError() }
    return out
}

// ------------------------------------------------------------------ layout

/// Data rows of a JDogo table payload (lines after the '@' header), or -1 when it is not a row table.
private func tableRows(_ data: Bytes) -> Int {
    if data.count < 2 || data[0] != byte("@") || starts(data, "@=") { return -1 }
    guard let nl = data.firstIndex(of: 0x0A) else { return -1 }
    return lines(Bytes(data[(nl + 1)...])).filter { !$0.isEmpty }.count
}

private func layoutCounted(_ instruction: String, _ dataText: String, _ question: String) -> String {
    let rows = tableRows(Bytes(dataText.utf8))
    var head = instruction.isEmpty ? "" : instruction + "\n\n"
    if rows < 0 { return "\(head)Data:\n\(dataText)\n\nQuestion: \(question)" }
    var data = dataText
    if rows >= numberRowsFrom {
        let all = lines(Bytes(dataText.utf8)).map { text($0) }
        data = all[0]
        for (i, line) in all.dropFirst().enumerated() { data += "\n\(i + 1). " + line }
        head = instruction.isEmpty ? "\(rowNumberNote)\n\n" : "\(instruction) \(rowNumberNote)\n\n"
    }
    let label = rows == 1 ? "1 row" : "\(rows) rows"
    return "\(head)Data (\(label)):\n\(data)\n\nQuestion: \(question)"
}

private extension String {
    /// Every occurrence of `target` replaced, left to right, without Foundation (Python's str.replace).
    func replacingAll(_ target: String, _ replacement: String) -> String {
        let s = Bytes(utf8)
        let t = Bytes(target.utf8)
        let r = Bytes(replacement.utf8)
        var out = Bytes()
        var i = 0
        while i < s.count {
            if i + t.count <= s.count && s[i..<(i + t.count)].elementsEqual(t) {
                out += r
                i += t.count
            } else {
                out.append(s[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
