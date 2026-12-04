// Number spelling (spec 2.1 rule 5, spec 2.3 rule 1).

/// The shortest decimal digits that read back as |x|, and n with |x| = 0.d1d2... × 10^n. x must be finite
/// and not zero. Swift's description already gives the shortest round-trip digits.
func shortestDigits(_ x: Double) -> (digits: String, n: Int) {
    let text = abs(x).description // "123.456", "1e-07", "1.5e+300", "5.0"
    let parts = text.split(separator: "e", maxSplits: 1)
    let exp = parts.count > 1 ? Int(parts[1])! : 0
    let mantissa = parts[0].split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    var digits = Array(mantissa[0].utf8) + (mantissa.count > 1 ? Array(mantissa[1].utf8) : [])
    var n = mantissa[0].utf8.count + exp
    while digits.count > 1, digits.first == UInt8(ascii: "0") {
        digits.removeFirst()
        n -= 1
    }
    while digits.count > 1, digits.last == UInt8(ascii: "0") { digits.removeLast() }
    return (String(decoding: digits, as: UTF8.self), n)
}

private func zeros(_ count: Int) -> String { String(repeating: "0", count: max(0, count)) }

/// A finite double as ECMAScript's Number.prototype.toString spells it: a plain decimal when
/// 1e-7 <= |x| < 1e21, otherwise d.ddde+N / d.ddde-N (spec 2.3 rule 1.3).
func esNumber(_ x: Double) -> String {
    if x == 0 { return "0" }
    let (ds, n) = shortestDigits(x)
    let k = ds.count
    let sign = x < 0 ? "-" : ""
    if k <= n && n <= 21 { return sign + ds + zeros(n - k) }
    if 0 < n && n <= 21 { return sign + ds.prefix(n) + "." + ds.dropFirst(n) }
    if -6 < n && n <= 0 { return sign + "0." + zeros(-n) + ds }
    let e = n - 1
    let mantissa = k > 1 ? ds.prefix(1) + "." + ds.dropFirst() : ds
    return sign + mantissa + "e" + (e >= 0 ? "+" : "-") + String(abs(e))
}

/// A double as Java's Double.toString spells it: a plain decimal with at least one fraction digit when
/// 1e-3 <= |x| < 1e7, otherwise d.dddE<exp>. The readable encoder writes doubles this way.
func javaDouble(_ x: Double) -> String {
    if !x.isFinite { return "null" }
    if x == 0 { return x.sign == .minus ? "-0.0" : "0.0" }
    let (ds, n) = shortestDigits(x)
    let sign = x < 0 ? "-" : ""
    let a = abs(x)
    if a >= 1e-3 && a < 1e7 {
        if n <= 0 { return sign + "0." + zeros(-n) + ds }
        if n >= ds.count { return sign + ds + zeros(n - ds.count) + ".0" }
        return sign + ds.prefix(n) + "." + ds.dropFirst(n)
    }
    let frac = ds.count > 1 ? String(ds.dropFirst()) : "0"
    return sign + ds.prefix(1) + "." + frac + "E" + String(n - 1)
}

/// A double with no fraction and magnitude below 10^15, which writers spell as an integer (spec 2.3
/// rule 1.1).
func wholeUnder1e15(_ x: Double) -> Bool { x.isFinite && x == x.rounded(.towardZero) && abs(x) < 1e15 }

/// Writes '0.5' as '.5' and '-0.5' as '-.5' (spec 2.1 rule 5.6).
func dropLeadingZero(_ s: String) -> String {
    if s.hasPrefix("0.") { return String(s.dropFirst()) }
    if s.hasPrefix("-0.") { return "-" + s.dropFirst(2) }
    return s
}

/// A double in a compact document: NaN and infinities as null (spec 2.1 rule 5.4), whole numbers below
/// 10^15 as integers with -0 as 0, anything else in ECMAScript spelling without the leading zero.
func compactDouble(_ x: Double) -> String {
    if !x.isFinite { return "null" }
    if wholeUnder1e15(x) { return String(Int64(x)) }
    return dropLeadingZero(esNumber(x))
}
