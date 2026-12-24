// Compute expressions: lexer, recursive descent parser and syntax tree. Model text is only ever parsed, never run.

struct ComputeParseError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// A field path such as customer.city. A class: resolving a short leaf name completes it in place.
final class ComputePath {
    var parts: [String]
    init(_ parts: [String]) { self.parts = parts }
    var joined: String { parts.joined(separator: ".") }
}

final class ComputeAgg {
    let name: String // count, count_distinct, sum, avg, min, max, median
    let path: ComputePath?
    init(_ name: String, _ path: ComputePath? = nil) {
        self.name = name.lowercased()
        self.path = path
    }
}

/// Group rows by a key and score each group with count / sum / avg.
final class ComputeGroupBy {
    let groupPath: ComputePath
    let agg: ComputeAgg
    let order: String
    let limit: Int?
    let rankAll: Bool
    let having: (op: String, bound: JDogoValue)?
    init(_ groupPath: ComputePath, _ agg: ComputeAgg, order: String, limit: Int?, rankAll: Bool,
         having: (op: String, bound: JDogoValue)?) {
        self.groupPath = groupPath
        self.agg = agg
        self.order = order.lowercased()
        self.limit = limit
        self.rankAll = rankAll
        self.having = having
    }
}

/// ratio(A, B) = A / B, percent(A) = 100 * A / count, percent(A, B) = 100 * A / B.
final class ComputeRatio {
    let num: ComputeQuery
    let den: ComputeQuery?
    let percent: Bool
    init(_ num: ComputeQuery, _ den: ComputeQuery?, percent: Bool) {
        self.num = num
        self.den = den
        self.percent = percent
    }
    var name: String { percent ? "percent" : "ratio" }
}

/// A condition. A class, so the evaluator can tell conjuncts apart by identity.
final class ComputeCond {
    enum Kind {
        case or(ComputeCond, ComputeCond)
        case and(ComputeCond, ComputeCond)
        case not(ComputeCond)
        case compare(ComputePath, String, JDogoValue)
        case isIn(ComputePath, [JDogoValue])
        case isNull(ComputePath)
        case isNotNull(ComputePath)
        case isMissing(ComputePath)
        case isPresent(ComputePath)
    }
    let kind: Kind
    init(_ kind: Kind) { self.kind = kind }

    /// The paths of every comparison, left to right.
    var paths: [ComputePath] {
        switch kind {
        case .or(let l, let r), .and(let l, let r): return l.paths + r.paths
        case .not(let c): return c.paths
        case .compare(let p, _, _), .isIn(let p, _), .isNull(let p), .isNotNull(let p), .isMissing(let p),
             .isPresent(let p):
            return [p]
        }
    }
}

enum ComputeAggregate {
    case agg(ComputeAgg)
    case groupBy(ComputeGroupBy)
    case ratio(ComputeRatio)

    var name: String {
        switch self {
        case .agg(let a): return a.name
        case .groupBy: return "group_by"
        case .ratio(let r): return r.name
        }
    }
}

final class ComputeQuery {
    let agg: ComputeAggregate
    let cond: ComputeCond?
    init(_ agg: ComputeAggregate, _ cond: ComputeCond? = nil) {
        self.agg = agg
        self.cond = cond
    }
}

// ------------------------------------------------------------------ lexer

private let computeKeywords: Set<String> = [
    "count", "sum", "avg", "min", "max",
    "where", "or", "and", "not", "in", "is",
    "null", "true", "false",
    "distinct", "group", "by", "with", "top", "bottom",
]

struct ComputeToken {
    let type: String // LPAREN, OP, STRING, NUMBER, IDENT, a keyword in capitals, EOF
    let text: String // the word, operator or string contents
    let number: JDogoValue
    let pos: Int
    init(_ type: String, _ text: String, _ pos: Int, number: JDogoValue = .null) {
        self.type = type
        self.text = text
        self.pos = pos
        self.number = number
    }
}

private func isDigit(_ c: Unicode.Scalar) -> Bool { c.value >= 0x30 && c.value <= 0x39 }
private func isAlpha(_ c: Unicode.Scalar) -> Bool { c.properties.isAlphabetic }
private func isAlnum(_ c: Unicode.Scalar) -> Bool { c.properties.isAlphabetic || c.properties.numericType != nil }

func computeTokenize(_ s: String) throws -> [ComputeToken] {
    let u = Array(s.unicodeScalars)
    var tokens: [ComputeToken] = []
    var i = 0
    let n = u.count
    func single(_ type: String) {
        tokens.append(ComputeToken(type, String(Character(u[i])), i))
        i += 1
    }
    while i < n {
        let c = u[i]
        if c.properties.isWhitespace {
            i += 1
            continue
        }
        switch c {
        case "(": single("LPAREN")
        case ")": single("RPAREN")
        case "[": single("LBRACKET")
        case "]": single("RBRACKET")
        case ",": single("COMMA")
        case ".": single("DOT")
        case "=": single("OP")
        case "!":
            guard i + 1 < n, u[i + 1] == "=" else { throw ComputeParseError("Unexpected character '!' at pos \(i)") }
            tokens.append(ComputeToken("OP", "!=", i))
            i += 2
        case "<", ">":
            if i + 1 < n, u[i + 1] == "=" {
                tokens.append(ComputeToken("OP", String(Character(c)) + "=", i))
                i += 2
            } else {
                single("OP")
            }
        case "\"", "'":
            let quote = c
            let start = i
            i += 1
            var chars = String.UnicodeScalarView()
            while i < n, u[i] != quote {
                if u[i] == "\\", i + 1 < n { i += 1 }
                chars.append(u[i])
                i += 1
            }
            if i >= n { throw ComputeParseError("Unterminated string literal at pos \(start)") }
            i += 1
            tokens.append(ComputeToken("STRING", String(chars), start))
        default:
            if isDigit(c) || (c == "-" && i + 1 < n && isDigit(u[i + 1])) {
                let start = i
                i += 1
                while i < n, isDigit(u[i]) || u[i] == "." { i += 1 }
                let text = String(String.UnicodeScalarView(u[start..<i]))
                if text.contains(".") {
                    guard let d = Double(text.hasSuffix(".") ? text + "0" : text) else {
                        throw ComputeParseError("could not convert string to float: '\(text)'")
                    }
                    tokens.append(ComputeToken("NUMBER", text, start, number: .double(d)))
                } else {
                    tokens.append(ComputeToken("NUMBER", text, start, number: integerValue(text)))
                }
            } else if isAlpha(c) || c == "_" {
                let start = i
                while i < n, isAlnum(u[i]) || u[i] == "_" { i += 1 }
                let word = String(String.UnicodeScalarView(u[start..<i]))
                let lower = word.lowercased()
                if computeKeywords.contains(lower) {
                    tokens.append(ComputeToken(lower.uppercased(), lower, start))
                } else {
                    tokens.append(ComputeToken("IDENT", word, start))
                }
            } else {
                throw ComputeParseError("Unexpected character '\(c)' at pos \(i)")
            }
        }
    }
    tokens.append(ComputeToken("EOF", "", n))
    return tokens
}

// ------------------------------------------------------------------ parser

private let identLikeKeywords: Set<String> = ["GROUP", "BY", "TOP", "BOTTOM", "WITH", "DISTINCT"]

struct ComputeParser {
    let tokens: [ComputeToken]
    var pos = 0
    var depth = 0

    init(_ tokens: [ComputeToken]) { self.tokens = tokens }

    var current: ComputeToken { tokens[pos] }

    func peekType(_ offset: Int = 0) -> String { tokens[min(pos + offset, tokens.count - 1)].type }

    @discardableResult
    mutating func consume(_ expected: String? = nil) throws -> ComputeToken {
        let tok = current
        if let expected, tok.type != expected {
            throw ComputeParseError("Expected \(expected) but got \(tok.type) at pos \(tok.pos)")
        }
        pos += 1
        return tok
    }

    mutating func consumeIdent() throws -> ComputeToken {
        let tok = current
        if tok.type == "IDENT" || identLikeKeywords.contains(tok.type) {
            pos += 1
            return tok
        }
        throw ComputeParseError("Expected identifier but got \(tok.type) at pos \(tok.pos)")
    }

    mutating func parsePath() throws -> ComputePath {
        let tok = try consumeIdent()
        if peekType() == "LBRACKET" {
            try consume("LBRACKET")
            try consume("RBRACKET")
        }
        var parts = [tok.text]
        while peekType() == "DOT" {
            try consume("DOT")
            let sub = try consumeIdent()
            if peekType() == "LBRACKET" {
                try consume("LBRACKET")
                try consume("RBRACKET")
            }
            parts.append(sub.text)
        }
        return ComputePath(parts)
    }

    mutating func parseValue() throws -> JDogoValue {
        let tok = current
        switch tok.type {
        case "STRING": try consume(); return .string(tok.text)
        case "NUMBER": try consume(); return tok.number
        case "TRUE": try consume(); return .bool(true)
        case "FALSE": try consume(); return .bool(false)
        default: throw ComputeParseError("Expected value literal but got \(tok.type) at pos \(tok.pos)")
        }
    }

    mutating func parseRatio() throws -> ComputeQuery {
        let percent = try consume().text.lowercased() == "percent"
        try consume("LPAREN")
        let num = try parseSimpleQuery()
        var den: ComputeQuery?
        if peekType() == "COMMA" {
            try consume("COMMA")
            den = try parseSimpleQuery()
        } else if !percent {
            throw ComputeParseError("ratio needs two aggregates: ratio(A, B)")
        }
        try consume("RPAREN")
        if peekType() != "EOF" {
            let tok = current
            throw ComputeParseError("Unexpected token \(tok.type) after \(percent ? "percent" : "ratio")(...) at pos \(tok.pos)")
        }
        return ComputeQuery(.ratio(ComputeRatio(num, den, percent: percent)))
    }

    mutating func parseSimpleQuery() throws -> ComputeQuery {
        let agg = try parseAgg()
        var cond: ComputeCond?
        if peekType() == "WHERE" {
            try consume("WHERE")
            cond = try parseCond()
        }
        return ComputeQuery(.agg(agg), cond)
    }

    mutating func parseHaving() throws -> (op: String, bound: JDogoValue)? {
        let tok = current
        guard tok.type == "IDENT", tok.text.lowercased() == "having" else { return nil }
        try consume()
        let op = current
        if op.type != "OP" { throw ComputeParseError("having needs a comparison such as '> 10' at pos \(op.pos)") }
        try consume()
        let num = current
        if num.type != "NUMBER" { throw ComputeParseError("having compares the group score with a number, at pos \(num.pos)") }
        try consume()
        return (op.text, num.number)
    }

    private static func checkGroupAgg(_ a: ComputeAgg) throws {
        if !["count", "sum", "avg"].contains(a.name) {
            throw ComputeParseError("group by only supports count, sum, avg; got \(a.name)")
        }
    }

    mutating func parseQuery() throws -> ComputeQuery {
        var tok = current
        // 'ratio', 'percent' and 'rank' are not reserved: they only start a query in these positions.
        if tok.type == "IDENT", ["ratio", "percent"].contains(tok.text.lowercased()), peekType(1) == "LPAREN" {
            return try parseRatio()
        }
        var rankAll = false
        if tok.type == "IDENT", tok.text.lowercased() == "rank", peekType(1) == "GROUP" {
            try consume()
            rankAll = true
            tok = current
        }
        var order = "top"
        var hasOrder = false
        var limit: Int?
        if tok.type == "TOP" || tok.type == "BOTTOM", !rankAll {
            order = try consume().text.lowercased()
            hasOrder = true
            if peekType() == "NUMBER" {
                let numTok = try consume()
                guard case .int(let k) = numTok.number, k >= 1, k <= Int64(Int32.max) else {
                    throw ComputeParseError("\(order) needs a whole number of groups, got \(numTok.text)")
                }
                limit = Int(k)
            }
        }

        tok = current
        var cond: ComputeCond?
        let agg: ComputeAggregate
        if tok.type == "GROUP" {
            try consume("GROUP")
            try consume("BY")
            let groupPath = try parsePath()
            try consume("WITH")
            let sub = try parseAgg()
            try ComputeParser.checkGroupAgg(sub)
            var having = try parseHaving()
            if peekType() == "WHERE" {
                try consume("WHERE")
                cond = try parseCond()
            }
            if having == nil { having = try parseHaving() }
            agg = .groupBy(ComputeGroupBy(groupPath, sub, order: order, limit: limit, rankAll: rankAll, having: having))
        } else {
            let first = try parseAgg()
            if peekType() == "WHERE" {
                try consume("WHERE")
                cond = try parseCond()
            }
            if peekType() == "GROUP" {
                try consume("GROUP")
                try consume("BY")
                let groupPath = try parsePath()
                var sub = first
                if peekType() == "WITH" {
                    try consume("WITH")
                    sub = try parseAgg()
                }
                try ComputeParser.checkGroupAgg(sub)
                var having = try parseHaving()
                if peekType() == "WHERE" {
                    try consume("WHERE")
                    let c2 = try parseCond()
                    cond = cond.map { ComputeCond(.and($0, c2)) } ?? c2
                }
                if having == nil { having = try parseHaving() }
                agg = .groupBy(ComputeGroupBy(groupPath, sub, order: order, limit: limit, rankAll: rankAll, having: having))
            } else if hasOrder || rankAll {
                throw ComputeParseError("\(rankAll ? "rank" : order) only supported with group by")
            } else {
                agg = .agg(first)
            }
        }

        if peekType() != "EOF" {
            let t = current
            throw ComputeParseError("Unexpected token \(t.type) after query at pos \(t.pos)")
        }
        return ComputeQuery(agg, cond)
    }

    mutating func parseAgg() throws -> ComputeAgg {
        let tok = current
        if tok.type == "COUNT" {
            try consume("COUNT")
            if peekType() == "DISTINCT" {
                try consume("DISTINCT")
                try consume("LPAREN")
                let path = try parsePath()
                try consume("RPAREN")
                return ComputeAgg("count_distinct", path)
            } else if peekType() == "LPAREN" {
                try consume("LPAREN")
                if peekType() == "DISTINCT" {
                    try consume("DISTINCT")
                    let path = try parsePath()
                    try consume("RPAREN")
                    return ComputeAgg("count_distinct", path)
                } else if peekType() == "RPAREN" {
                    try consume("RPAREN")
                    return ComputeAgg("count")
                }
                let path = try parsePath()
                try consume("RPAREN")
                return ComputeAgg("count", path)
            }
            return ComputeAgg("count")
        }
        if tok.type == "IDENT", tok.text.lowercased() == "median", peekType(1) == "LPAREN" {
            // 'median' is not a reserved word: it is an aggregate only when followed by '('.
            try consume()
            try consume("LPAREN")
            let path = try parsePath()
            try consume("RPAREN")
            return ComputeAgg("median", path)
        }
        if ["SUM", "AVG", "MIN", "MAX"].contains(tok.type) {
            let name = try consume().text.lowercased()
            try consume("LPAREN")
            if peekType() == "DISTINCT" { throw ComputeParseError("distinct is only supported with count") }
            let path = try parsePath()
            try consume("RPAREN")
            return ComputeAgg(name, path)
        }
        throw ComputeParseError("Expected aggregate function at pos \(tok.pos)")
    }

    mutating func parseCond() throws -> ComputeCond {
        var left = try parseTerm()
        while peekType() == "OR" {
            try consume("OR")
            left = ComputeCond(.or(left, try parseTerm()))
        }
        return left
    }

    mutating func parseTerm() throws -> ComputeCond {
        var left = try parseFactor()
        while peekType() == "AND" {
            try consume("AND")
            left = ComputeCond(.and(left, try parseFactor()))
        }
        return left
    }

    mutating func parseFactor() throws -> ComputeCond {
        if peekType() == "NOT" {
            try consume("NOT")
            depth += 1
            if depth > 32 { throw ComputeParseError("Expression nested too deeply") }
            let inner = try parseFactor()
            depth -= 1
            return ComputeCond(.not(inner))
        }
        if peekType() == "LPAREN" {
            try consume("LPAREN")
            depth += 1
            if depth > 32 { throw ComputeParseError("Expression nested too deeply") }
            let inner = try parseCond()
            try consume("RPAREN")
            depth -= 1
            return inner
        }
        return try parseCompare()
    }

    mutating func parseCompare() throws -> ComputeCond {
        let path = try parsePath()
        let tok = current
        switch tok.type {
        case "IS":
            try consume("IS")
            let next = current
            if next.type == "IDENT", ["missing", "present"].contains(next.text.lowercased()) {
                // 'missing' and 'present' are not reserved words; they only mean this after 'is'
                try consume()
                return ComputeCond(next.text.lowercased() == "missing" ? .isMissing(path) : .isPresent(path))
            }
            if peekType() == "NOT" {
                try consume("NOT")
                try consume("NULL")
                return ComputeCond(.isNotNull(path))
            }
            try consume("NULL")
            return ComputeCond(.isNull(path))
        case "IN":
            try consume("IN")
            try consume("LBRACKET")
            var values = [try parseValue()]
            while peekType() == "COMMA" {
                try consume("COMMA")
                values.append(try parseValue())
            }
            try consume("RBRACKET")
            return ComputeCond(.isIn(path, values))
        case "OP":
            let op = try consume("OP").text
            return ComputeCond(.compare(path, op, try parseValue()))
        default:
            throw ComputeParseError("Expected comparison operator at pos \(tok.pos)")
        }
    }
}

/// Parses one expression (at most 2,000 characters).
func computeParse(_ expr: String) throws -> ComputeQuery {
    if expr.unicodeScalars.count > 2000 { throw ComputeParseError("Expression too long") }
    var parser = ComputeParser(try computeTokenize(expr))
    return try parser.parseQuery()
}
