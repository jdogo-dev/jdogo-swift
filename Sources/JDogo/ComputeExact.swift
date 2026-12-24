// Exact decimal arithmetic for compute sums: a small big integer with a decimal scale. Foundation's Decimal holds
// 38 digits, and a sum such as 1e308 + 1e308 needs 309, so this file carries its own (no dependency).

/// A non-negative integer in base 10^9 limbs, least significant first, with no trailing zero limbs (zero is []).
struct BigNat: Equatable {
    private(set) var limbs: [UInt32] = []
    static let base: UInt64 = 1_000_000_000

    init() {}

    init(_ v: UInt64) {
        var v = v
        while v > 0 {
            limbs.append(UInt32(v % BigNat.base))
            v /= BigNat.base
        }
    }

    /// ASCII decimal digits (already checked).
    init<S: Collection>(digits: S) where S.Element == UInt8 {
        let d = Array(digits)
        var end = d.count
        while end > 0 {
            let start = max(0, end - 9)
            var limb: UInt32 = 0
            for i in start..<end { limb = limb * 10 + UInt32(d[i] - 0x30) }
            limbs.append(limb)
            end = start
        }
        trim()
    }

    var isZero: Bool { limbs.isEmpty }

    private mutating func trim() {
        while let last = limbs.last, last == 0 { limbs.removeLast() }
    }

    /// self *= m, for m < 2^32.
    mutating func multiply(by m: UInt32) {
        if m == 0 { limbs = []; return }
        var carry: UInt64 = 0
        for i in limbs.indices {
            let p = UInt64(limbs[i]) * UInt64(m) + carry
            limbs[i] = UInt32(p % BigNat.base)
            carry = p / BigNat.base
        }
        while carry > 0 {
            limbs.append(UInt32(carry % BigNat.base))
            carry /= BigNat.base
        }
    }

    /// self *= 10^k.
    mutating func multiplyByPowerOfTen(_ k: Int) {
        guard k > 0, !isZero else { return }
        let whole = k / 9, rest = k % 9
        if whole > 0 { limbs.insert(contentsOf: repeatElement(0, count: whole), at: 0) }
        if rest > 0 {
            var p: UInt32 = 1
            for _ in 0..<rest { p *= 10 }
            multiply(by: p)
        }
    }

    /// self * 2^k.
    mutating func multiplyByPowerOfTwo(_ k: Int) {
        var k = k
        while k >= 30 { multiply(by: 1 << 30); k -= 30 }
        if k > 0 { multiply(by: UInt32(1) << UInt32(k)) }
    }

    /// The quotient, truncated, for 0 < d < 2^32.
    func divided(by d: UInt32) -> BigNat {
        var out = BigNat()
        out.limbs = Array(repeating: 0, count: limbs.count)
        var rem: UInt64 = 0
        for i in stride(from: limbs.count - 1, through: 0, by: -1) {
            let cur = rem * BigNat.base + UInt64(limbs[i])
            out.limbs[i] = UInt32(cur / UInt64(d))
            rem = cur % UInt64(d)
        }
        out.trim()
        return out
    }

    static func compare(_ a: BigNat, _ b: BigNat) -> Int {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count ? -1 : 1 }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) where a.limbs[i] != b.limbs[i] {
            return a.limbs[i] < b.limbs[i] ? -1 : 1
        }
        return 0
    }

    static func + (a: BigNat, b: BigNat) -> BigNat {
        var out = BigNat()
        let n = max(a.limbs.count, b.limbs.count)
        out.limbs.reserveCapacity(n + 1)
        var carry: UInt32 = 0
        for i in 0..<n {
            var s = carry
            if i < a.limbs.count { s += a.limbs[i] }
            if i < b.limbs.count { s += b.limbs[i] }
            carry = s >= 1_000_000_000 ? 1 : 0
            out.limbs.append(carry == 1 ? s - 1_000_000_000 : s)
        }
        if carry > 0 { out.limbs.append(carry) }
        return out
    }

    /// a - b, for a >= b.
    static func - (a: BigNat, b: BigNat) -> BigNat {
        var out = BigNat()
        out.limbs.reserveCapacity(a.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<a.limbs.count {
            var s = Int64(a.limbs[i]) - borrow - (i < b.limbs.count ? Int64(b.limbs[i]) : 0)
            borrow = s < 0 ? 1 : 0
            if s < 0 { s += 1_000_000_000 }
            out.limbs.append(UInt32(s))
        }
        out.trim()
        return out
    }

    /// The decimal digits ("0" for zero).
    var digits: String {
        guard let top = limbs.last else { return "0" }
        var s = String(top)
        for i in stride(from: limbs.count - 2, through: 0, by: -1) {
            let part = String(limbs[i])
            s += String(repeating: "0", count: 9 - part.count) + part
        }
        return s
    }
}

/// A decimal number: (negative ? -1 : 1) × magnitude × 10^-scale, scale >= 0.
struct ExactDecimal {
    var negative = false
    var magnitude = BigNat()
    var scale = 0

    static let zero = ExactDecimal()

    init() {}

    init(_ i: Int64) {
        negative = i < 0
        magnitude = BigNat(i.magnitude)
    }

    /// Parses "-?digits(.digits)?(e[+-]?digits)?", as JSON integers and Swift's Double.description write them.
    init?(text: String) {
        var u = Array(text.utf8)[...]
        if u.first == UInt8(ascii: "-") { negative = true; u = u.dropFirst() }
        var mantissa: [UInt8] = []
        var fraction = 0, seenPoint = false, seenDigit = false
        while let c = u.first, c != UInt8(ascii: "e"), c != UInt8(ascii: "E") {
            if c == UInt8(ascii: ".") {
                if seenPoint { return nil }
                seenPoint = true
            } else if c >= 0x30 && c <= 0x39 {
                mantissa.append(c)
                seenDigit = true
                if seenPoint { fraction += 1 }
            } else {
                return nil
            }
            u = u.dropFirst()
        }
        guard seenDigit else { return nil }
        var exponent = 0
        if !u.isEmpty {
            u = u.dropFirst()
            var expNegative = false
            if u.first == UInt8(ascii: "+") || u.first == UInt8(ascii: "-") {
                expNegative = u.first == UInt8(ascii: "-")
                u = u.dropFirst()
            }
            guard !u.isEmpty, u.count < 6, u.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
            for c in u { exponent = exponent * 10 + Int(c - 0x30) }
            if expNegative { exponent = -exponent }
        }
        magnitude = BigNat(digits: mantissa)
        scale = fraction - exponent
        if scale < 0 {
            magnitude.multiplyByPowerOfTen(-scale)
            scale = 0
        }
    }

    /// A number as the decimal it is written as: 0.1 is 0.1, and 1e308 is 10^308 (not the double's binary value).
    /// nil for a value that is not a finite number.
    init?(asWritten v: JDogoValue) {
        switch v {
        case .int(let i): self.init(i)
        case .bigInt(let s): self.init(text: s)
        case .double(let d) where d.isFinite: self.init(text: d.description)
        default: return nil
        }
    }

    static func + (a: ExactDecimal, b: ExactDecimal) -> ExactDecimal {
        var x = a, y = b
        if x.scale < y.scale {
            x.magnitude.multiplyByPowerOfTen(y.scale - x.scale)
            x.scale = y.scale
        } else if y.scale < x.scale {
            y.magnitude.multiplyByPowerOfTen(x.scale - y.scale)
            y.scale = x.scale
        }
        var out = ExactDecimal()
        out.scale = x.scale
        if x.negative == y.negative {
            out.magnitude = x.magnitude + y.magnitude
            out.negative = x.negative
        } else {
            let c = BigNat.compare(x.magnitude, y.magnitude)
            if c >= 0 {
                out.magnitude = x.magnitude - y.magnitude
                out.negative = x.negative
            } else {
                out.magnitude = y.magnitude - x.magnitude
                out.negative = y.negative
            }
        }
        if out.magnitude.isZero { out.negative = false }
        return out
    }

    /// Integer digits and fraction digits (trailing zeros dropped).
    private var parts: (whole: String, fraction: String) {
        var d = magnitude.digits
        if scale == 0 { return (d, "") }
        if d.count <= scale { d = String(repeating: "0", count: scale - d.count + 1) + d }
        let cut = d.index(d.endIndex, offsetBy: -scale)
        var fraction = Substring(d[cut...])
        while fraction.last == "0" { fraction = fraction.dropLast() }
        return (String(d[..<cut]), String(fraction))
    }

    var isWhole: Bool { parts.fraction.isEmpty }

    /// Plain digits without exponent or trailing zeros: "200", "0.3", "-10000000000000000.5".
    var plain: String {
        let p = parts
        if magnitude.isZero { return "0" }
        return (negative ? "-" : "") + p.whole + (p.fraction.isEmpty ? "" : "." + p.fraction)
    }

    /// The nearest Double (correctly rounded by the platform's decimal reader).
    var double: Double {
        Double((negative ? "-" : "") + magnitude.digits + "e-" + String(scale)) ?? .nan
    }

    /// self / n, rounded once to a Double (from 50 significant digits).
    func divided(by n: Int) -> Double {
        var m = magnitude
        let k = max(0, 50 - m.digits.count + String(n).count)
        m.multiplyByPowerOfTen(k)
        let q = m.divided(by: UInt32(n))
        return Double((negative ? "-" : "") + q.digits + "e-" + String(scale + k)) ?? .nan
    }
}

/// The exact integer digits of a whole, finite double (1e20 is "100000000000000000000", 1e23 its binary value).
func wholeDoubleDigits(_ d: Double) -> String {
    if abs(d) < 9.2e18 { return String(Int64(d)) }
    var m = BigNat(d.significandBitPattern | (UInt64(1) << 52))
    m.multiplyByPowerOfTwo(Int(d.exponent) - 52)
    return (d < 0 ? "-" : "") + m.digits
}

/// The sum of numbers (each finite) without floating-point drift. Integers add exactly; otherwise each value adds as
/// the decimal it is written as, so 0.1 + 0.2 is 0.3. The result is a Double when a Double holds the total exactly,
/// else an integer (`.int`, or `.bigInt` past 64 bits) for a whole total, else its decimal digits as a string.
func exactSum(_ values: [JDogoValue]) -> JDogoValue {
    var allInt = true
    var small: Int64 = 0, overflow = false
    for v in values {
        switch v {
        case .int(let i):
            if !overflow {
                let (s, o) = small.addingReportingOverflow(i)
                if o { overflow = true } else { small = s }
            }
        case .bigInt: overflow = true
        default: allInt = false
        }
        if !allInt { break }
    }
    if allInt && !overflow { return .int(small) }
    var total = ExactDecimal.zero
    for v in values {
        if let d = ExactDecimal(asWritten: v) { total = total + d }
    }
    let text = total.plain
    if allInt { return integerValue(text) }
    let f = total.double
    if f.isFinite, let back = ExactDecimal(text: f.description), back.plain == text {
        return .double(f) // a total a double holds stays a double (1.5 + 2.5 is 4.0)
    }
    if total.isWhole { return integerValue(text) }
    return .string(text)
}

/// The mean from the exact total, rounded once.
func exactAverage(_ values: [JDogoValue]) -> Double {
    var total = ExactDecimal.zero
    for v in values {
        if let d = ExactDecimal(asWritten: v) { total = total + d }
    }
    return total.divided(by: values.count)
}

/// math.fsum: the correctly rounded sum of doubles (Shewchuk's partials, as in CPython). nil on an intermediate
/// overflow.
func exactlyRoundedSum(_ values: [Double]) -> Double? {
    var partials: [Double] = []
    for value in values {
        var x = value
        var i = 0
        for j in partials.indices {
            var y = partials[j]
            if abs(x) < abs(y) { swap(&x, &y) }
            let hi = x + y
            let lo = y - (hi - x)
            if lo != 0 {
                partials[i] = lo
                i += 1
            }
            x = hi
        }
        partials.removeSubrange(i...)
        partials.append(x)
        if !x.isFinite { return nil }
    }
    var n = partials.count
    var hi = 0.0
    if n > 0 {
        n -= 1
        hi = partials[n]
        var lo = 0.0
        while n > 0 {
            let x = hi
            n -= 1
            let y = partials[n]
            hi = x + y
            let yr = hi - x
            lo = y - yr
            if lo != 0 { break }
        }
        if n > 0 && ((lo < 0 && partials[n - 1] < 0) || (lo > 0 && partials[n - 1] > 0)) {
            let y = lo * 2
            let x = hi + y
            let yr = x - hi
            if y == yr { hi = x }
        }
    }
    return hi
}
