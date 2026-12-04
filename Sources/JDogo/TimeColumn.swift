// Time columns (spec 2.2, '+t' and '+t3'): canonical UTC timestamps stored as differences in seconds or
// milliseconds. Integer calendar arithmetic (proleptic Gregorian, UTC), identical in every SDK, so a
// timestamp always comes back as the exact same string. Foundation's dates are not used: they accept
// and normalize too much.

let unitSeconds = 0 // '+t':  YYYY-MM-DDTHH:MM:SSZ
let unitMillis = 3 // '+t3': YYYY-MM-DDTHH:MM:SS.sssZ

private let daysInMonth: [Int64] = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]

private func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
    let q = a / b
    return (a % b != 0 && (a < 0) != (b < 0)) ? q - 1 : q
}

private func daysFromCivil(_ y0: Int64, _ m: Int64, _ d: Int64) -> Int64 {
    let y = m <= 2 ? y0 - 1 : y0
    let era = floorDiv(y, 400)
    let yoe = y - era * 400
    let doy = (153 * (m > 2 ? m - 3 : m + 9) + 2) / 5 + d - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}

private func civilFromDays(_ z0: Int64) -> (Int64, Int64, Int64) {
    let z = z0 + 719468
    let era = floorDiv(z, 146097)
    let doe = z - era * 146097
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
    let mp = (5 * doy + 2) / 153
    let d = doy - (153 * mp + 2) / 5 + 1
    let m = mp < 10 ? mp + 3 : mp - 9
    return (yoe + era * 400 + (m <= 2 ? 1 : 0), m, d)
}

private let minSeconds = daysFromCivil(1, 1, 1) * 86400
private let maxSeconds = daysFromCivil(9999, 12, 31) * 86400 + 86399

/// (unit, value) for a canonical UTC timestamp: seconds since 1970 for 'YYYY-MM-DDTHH:MM:SSZ' (unit 0) or
/// milliseconds for 'YYYY-MM-DDTHH:MM:SS.sssZ' (unit 3); nil for anything else, including dates that
/// do not exist, leap seconds and the year 0000.
func parseTimestamp(_ s: String) -> (unit: Int, value: Int64)? {
    let u = Array(s.utf8)
    let shape: String
    switch u.count {
    case 20: shape = "dddd-dd-ddTdd:dd:ddZ"
    case 24: shape = "dddd-dd-ddTdd:dd:dd.dddZ"
    default: return nil
    }
    for (c, want) in zip(u, shape.utf8) {
        if want == UInt8(ascii: "d") ? !isAsciiDigit(c) : c != want { return nil }
    }
    func num(_ from: Int, _ to: Int) -> Int64 { u[from..<to].reduce(0) { $0 * 10 + Int64($1 - 0x30) } }
    let (y, mo, d, h, mi, sec) = (num(0, 4), num(5, 7), num(8, 10), num(11, 13), num(14, 16), num(17, 19))
    if y < 1 || mo < 1 || mo > 12 || h > 23 || mi > 59 || sec > 59 { return nil }
    let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
    let dim = mo == 2 && leap ? 29 : daysInMonth[Int(mo) - 1]
    if d < 1 || d > dim { return nil }
    let seconds = daysFromCivil(y, mo, d) * 86400 + h * 3600 + mi * 60 + sec
    return u.count == 20 ? (unitSeconds, seconds) : (unitMillis, seconds * 1000 + num(20, 23))
}

/// The canonical string for a '+t' (unit 0) or '+t3' (unit 3) value; nil outside the years 0001-9999.
func formatTimestamp(_ unit: Int, _ value: Int64) -> String? {
    let seconds = unit == unitSeconds ? value : floorDiv(value, 1000)
    let millis = unit == unitSeconds ? 0 : value - seconds * 1000
    guard seconds >= minSeconds, seconds <= maxSeconds else { return nil }
    let days = floorDiv(seconds, 86400)
    let rem = seconds - days * 86400
    let (y, mo, d) = civilFromDays(days)
    func pad(_ n: Int64, _ w: Int) -> String {
        let s = String(n)
        return String(repeating: "0", count: max(0, w - s.count)) + s
    }
    let out = "\(pad(y, 4))-\(pad(mo, 2))-\(pad(d, 2))T\(pad(rem / 3600, 2)):\(pad(rem / 60 % 60, 2)):\(pad(rem % 60, 2))"
    return unit == unitMillis ? out + "." + pad(millis, 3) + "Z" : out + "Z"
}

/// The unit when every value is a canonical timestamp of the same precision.
func timeColumn(_ vals: [JDogoValue]) -> Int? {
    var unit: Int?
    for v in vals {
        guard case .string(let s) = v, let t = parseTimestamp(s), unit == nil || t.unit == unit else { return nil }
        unit = t.unit
    }
    return unit
}
