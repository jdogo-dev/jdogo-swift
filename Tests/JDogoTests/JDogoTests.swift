import Foundation
import JDogo
import XCTest

final class JDogoTests: XCTestCase {
    func testNumbers() throws {
        let cases: [(JDogoValue, String)] = [
            (5.0, "5"), (.double(-0.0), "0"), (0.5, ".5"), (-0.25, "-.25"), (1e21, "1e+21"), (1e-7, "1e-7"),
            (1.5e300, "1.5e+300"), (123456789012345.0, "123456789012345"), (1e15, "1000000000000000"),
            (0.000001, ".000001"), (.double(.leastNonzeroMagnitude), "5e-324"), (.bigInt("1180591620717411303424"), "1180591620717411303424"),
        ]
        for (v, want) in cases { XCTAssertEqual(try JDogo.encodeValue(v), want, "\(v)") }
        XCTAssertEqual(try JDogo.encodeReadable([0.5, 5.0, 1e7]), "[0.5,5.0,1.0E7]")
        let v = try JDogo.decode("[1e-400,9223372036854775808,-9223372036854775808,007]")
        XCTAssertEqual(v, [0.0, .bigInt("9223372036854775808"), .int(.min), 7])
        XCTAssertEqual(v[2], .int(Int64.min))
    }

    /// Written as the digits 100000000000001000 (spec 2.3 rule 1.3), read back as an integer.
    func testWholeDoubleBeyond2To53ReadsBackEqual() throws {
        let v: JDogoValue = [.double(100000000000001000.0)]
        XCTAssertEqual(try JDogo.encode(v), "[100000000000001000]")
        XCTAssertEqual(try JDogo.decode(JDogo.encode(v)), v)
    }

    /// Record lines keep the leading zero, so fractions read back as numbers, not as the text ".5".
    func testRecordLinesKeepTheLeadingZero() throws {
        let rows: JDogoValue = [["A": 0.5], ["A": 0.5]]
        XCTAssertEqual(try JDogo.encodeReadable(rows), "@:A\n0.5\n0.5")
        XCTAssertEqual(try JDogo.decode(JDogo.encodeReadable(rows)), rows)
    }

    func testStringsRoundTrip() throws {
        for s in ["", " x", "x ", "true", "~", "^", "@x", "007", "1e5", "a,b", "[x]", "{a:1}", "line\nbreak", "cr\r\nlf",
            "\u{8}\u{C}\u{1}", "é東😀", "a\\b", "\"q\"", "x=y", "$ref", "e\u{301}"]
        {
            let rows: JDogoValue = [["v": .string(s)], ["v": .string(s)], ["v": "other"]]
            for text in [try JDogo.encode(rows), try JDogo.encodeReadable(rows), try JDogo.encodeValue(rows)] {
                XCTAssertEqual(try JDogo.decode(text), rows, text)
            }
        }
    }

    /// Swift's String == treats "é" and "e" + U+0301 as equal; JDogo, like every other SDK, does not.
    func testKeysAreNotNormalized() throws {
        var o = JDogoObject()
        o["\u{E9}"] = 1
        o["e\u{301}"] = 2
        XCTAssertEqual(o.count, 2)
        let v = JDogoValue.object(o)
        XCTAssertEqual(try JDogo.decode(JDogo.encode(v)), v)
        XCTAssertNotEqual(JDogoValue.string("\u{E9}"), .string("e\u{301}"))
        let column: JDogoValue = [["k": "\u{E9}"], ["k": "e\u{301}"], ["k": "\u{E9}"], ["k": "e\u{301}"]]
        XCTAssertEqual(try JDogo.decode(JDogo.encode(column)), column)
    }

    func testDittoAndDifferences() throws {
        let cities = ["Berlin", "Paris", "Rome"]
        let rows = JDogoValue.array((0..<7).map { i in
            ["id": .int(Int64(1000 + i)), "city": .string(cities[i % 3] + String(repeating: "x", count: i)), "n": i < 5 ? 42 : 7]
        })
        let text = try JDogo.encode(rows)
        XCTAssertEqual(text, "@id+,city,n\n1000,Berlin,42\n1,Parisx,^\n1,Romexx,^\n1,Berlinxxx,^\n1,Parisxxxx,^\n1,Romexxxxx,7\n1,Berlinxxxxxx,7")
        XCTAssertEqual(try JDogo.decode(text), rows)
    }

    struct Item: Codable, Equatable {
        let sku: String
        let qty: Int
    }

    func testCodable() throws {
        let items = [Item(sku: "A-1", qty: 2), Item(sku: "A-2", qty: 1)]
        let text = try JDogo.encode(encodable: items)
        XCTAssertEqual(text, "@qty,sku\n2,A-1\n1,A-2") // keys sorted, as JSONEncoder sorts them
        XCTAssertEqual(try JDogo.decode([Item].self, from: text), items)
    }

    /// A literal goes to the JDogoValue overload, not the Codable one, so its keys keep their order.
    func testLiteralsKeepKeyOrder() throws {
        XCTAssertEqual(try JDogo.encode(["b": 1, "a": 2]), "{b:1,a:2}")
    }

    func testValueAPI() throws {
        var o: JDogoObject = ["a": 1, "b": 2, "c": 3]
        XCTAssertEqual(o.removeValue(forKey: "b"), 2)
        XCTAssertNil(o.removeValue(forKey: "zz"))
        o["d"] = nil
        XCTAssertEqual(o.keys, ["a", "c", "d"])
        XCTAssertEqual(o["c"], 3)
        XCTAssertEqual(o["d"], .null)
        let v: JDogoValue = ["n": 2.5, "i": 7, "big": .bigInt("123456789012345678901"), "f": 3.0, "s": "x", "b": true, "l": [1]]
        XCTAssertEqual(v["n"]?.doubleValue, 2.5)
        XCTAssertEqual(v["i"]?.int64Value, 7)
        XCTAssertEqual(v["f"]?.int64Value, 3)
        XCTAssertNil(v["n"]?.int64Value)
        XCTAssertEqual(v["big"]?.doubleValue, 123456789012345678901.0)
        XCTAssertEqual(v["b"]?.boolValue, true)
        XCTAssertEqual(v["l"]?[0], 1)
        XCTAssertNil(v["l"]?[5])
        XCTAssertNil(v["s"]?["x"])
        // Numbers compare by value across representations (spec 2.1 rule 5.2).
        XCTAssertEqual(JDogoValue.int(5), .double(5.0))
        XCTAssertNotEqual(JDogoValue.int(5), .double(5.5))
        XCTAssertEqual(JDogoValue.bigInt("9223372036854775808"), .double(9223372036854775808.0))
        XCTAssertNotEqual(JDogoValue.bigInt("-9223372036854775809"), .int(.min))
        XCTAssertNotEqual(JDogoValue.double(.nan), .double(.nan))
        XCTAssertNotEqual(JDogoValue.double(.infinity), .bigInt("1" + String(repeating: "0", count: 400)))
        XCTAssertNotEqual(JDogoValue.string("1"), .int(1))
    }

    func testValueIsCodable() throws {
        // JSONEncoder does not keep key order from run to run; .sortedKeys makes its output stable (and these
        // keys are already sorted). jsonString is the way to keep a JDogoValue's own order.
        let v: JDogoValue = ["a": [1, 2.5, "x", nil, true], "b": ["c": 1]]
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(v)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), v.jsonString)
        XCTAssertEqual(try JSONDecoder().decode(JDogoValue.self, from: data), v)
        XCTAssertEqual(try JDogoValue(json: String(decoding: data, as: UTF8.self)), v)
        XCTAssertThrowsError(try JDogoValue(json: "[1,"))
        XCTAssertThrowsError(try JDogoValue(json: "01"))
        XCTAssertThrowsError(try JDogoValue(json: "1 2"))
        XCTAssertEqual(try JDogoValue(json: " {\"k\" : [ ] , \"m\":{}} "), ["k": [], "m": [:]])
    }

    func testErrors() throws {
        XCTAssertThrowsError(try JDogo.decode("@a,b\n1")) { error in
            guard case JDogoError.syntax = error else { return XCTFail("\(error)") }
            XCTAssert("\(error)".hasPrefix("Invalid JDogo document at offset"))
        }
        XCTAssertThrowsError(try JDogo.decode(String(repeating: "[", count: 65) + String(repeating: "]", count: 65))) {
            guard case JDogoError.limit = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try JDogo.decode("[1,2,3]", maxCollection: 2)) {
            guard case JDogoError.limit = $0 else { return XCTFail("\($0)") }
        }
        var deep: JDogoValue = "x"
        for _ in 0..<65 { deep = [deep] }
        XCTAssertThrowsError(try JDogo.encode(deep))
    }

    func testTyped() throws {
        XCTAssertEqual(try JDogo.encode(nil, mode: .typed), "!JDOGO/2 @mode TYPED\nnull")
        XCTAssertEqual(try JDogo.encode(["a": 1], mode: .typed), "!JDOGO/2 @doc\n{a:1}")
        XCTAssertEqual(try JDogo.decode("!JDOGO/2 @mode TYPED\r\n@fields id:int32,name:string\r\n1|Ana\r\n2|B\\|o"),
                       [["id": 1, "name": "Ana"], ["id": 2, "name": "B|o"]])
    }

    func testRandomValuesRoundTrip() throws {
        var r = SeededRandom(seed: 1)
        for _ in 0..<3000 {
            let v = randomValue(&r, 0)
            for text in [try JDogo.encode(v), try JDogo.encode(v, timeDeltas: true), try JDogo.encodeReadable(v), try JDogo.encode(v, mode: .typed)] {
                let back = try JDogo.decode(text)
                XCTAssertEqual(back, v, "value \(v.jsonString)\nwritten \(text)\nread \(back.jsonString)")
            }
        }
    }

    /// Expected strings are the Java codec's own output: a letter before a prefix digit is one UTF-16 unit (never
    /// half of 𝐀), the digit is any Unicode Nd ("٣", not "²"), a no-break space is not whitespace, and a non-empty
    /// value costs at least one token.
    func testColumnChoicesMatchJava() throws {
        let cases: [([String], String)] = [
            (["𝐀1", "𝐀2", "𝐀3"], "@c\n𝐀1\n𝐀2\n𝐀3"),
            (["ab٣", "ab٤", "ab٥"], "@c^ab\n٣\n٤\n٥"),
            (["xé²1", "xé²2", "xé²3"], "@c\nxé²1\nxé²2\nxé²3"),
            (["é-", "é-", "é-\u{00a0}"], "@c^é-\n\"\"\n\"\"\n\u{00a0}"),
            ([" é_", " é_", " ", " "], "@c@\" é_\";\" \"\n0\n0\n1\n1"),
        ]
        for (col, want) in cases {
            let rows = JDogoValue.array(col.map { .object(["c": .string($0)]) })
            let enc = try JDogo.encode(rows)
            XCTAssertEqual(enc, want, "\(col)")
            XCTAssertEqual(try JDogo.decode(enc), rows)
        }
    }
}

// ------------------------------------------------------------------ random values aimed at the format's edges

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 { // splitmix64
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let tricky = [
    "true", "false", "null", "~", "^", "007", "1e5", ".5", "-0", "0", "1.0", "-1", "+1", "NaN", "", " ", "  x  ", "a b",
    "ORD-0001", "SKU-100", "x,y", "é", "東京", "١٢٣", "😀", "\u{0}", "\u{1f}", "\"quoted\"", "a\\b", "@id", "$ref", "=x",
    "x=", "-", ".", "e", "1e", "1.", "[a]", "{a:1}", "(x)", "a;b", "line\nbreak", "tab\there", "cr\r\nlf",
    "2026-11-01T08:05:51Z", "2026-11-01T08:05:51.123Z", "user_77", "e\u{301}",
]
private let alphabet = Array(",;[]{}()\"\\\n\r\t~^@$+=:?#|/' abcXYZ019-_.é東😀".unicodeScalars)

private func randomString(_ r: inout SeededRandom) -> String {
    if Double.random(in: 0..<1, using: &r) < 0.4 { return tricky.randomElement(using: &r)! }
    var s = String.UnicodeScalarView()
    for _ in 0..<Int.random(in: 0..<10, using: &r) { s.append(alphabet.randomElement(using: &r)!) }
    return String(s)
}

private func randomScalar(_ r: inout SeededRandom) -> JDogoValue {
    switch Int.random(in: 0..<9, using: &r) {
    case 0: return .null
    case 1: return .bool(Bool.random(using: &r))
    case 2: return .int(Int64.random(in: -50..<150, using: &r))
    case 3: return .int([1 << 31, .min, .max, 9_007_199_254_740_993].randomElement(using: &r)!)
    case 4: return .bigInt(Bool.random(using: &r) ? "1234567890123456789012345" : "-1234567890123456789012345")
    case 5: return .double([0.5, -0.25, 1e21, 1e-7, 5.0, 123.456, 1e300, -0.0].randomElement(using: &r)!)
    case 6: return .double(Double.random(in: 0..<1000, using: &r))
    default: return .string(randomString(&r))
    }
}

private func randomValue(_ r: inout SeededRandom, _ depth: Int) -> JDogoValue {
    let k = depth > 3 ? 0 : Int.random(in: 0..<10, using: &r)
    if k < 4 { return randomScalar(&r) }
    if k < 7 { return randomTable(&r, depth) }
    if k == 7 { return .array((0..<Int.random(in: 0..<4, using: &r)).map { _ in randomValue(&r, depth + 1) }) }
    var o = JDogoObject()
    for _ in 0..<Int.random(in: 0..<4, using: &r) { o[randomString(&r)] = randomValue(&r, depth + 1) }
    return .object(o)
}

/// Rows that share columns, with constants, prefixes, sequences, nulls and missing cells.
private func randomTable(_ r: inout SeededRandom, _ depth: Int) -> JDogoValue {
    let cols = (0..<Int.random(in: 1...4, using: &r)).map { _ in randomString(&r) }
    let styles = cols.map { _ in Int.random(in: 0..<6, using: &r) }
    return .array((0..<Int.random(in: 1...8, using: &r)).map { row in
        var o = JDogoObject()
        for (c, name) in cols.enumerated() where Double.random(in: 0..<1, using: &r) > 0.1 {
            switch styles[c] {
            case 0: o[name] = .string("ORD-\(1000 + row)")
            case 1: o[name] = .int(Int64(1000 + row * 3))
            case 2: o[name] = "same"
            case 3: o[name] = .string(["a", "b"].randomElement(using: &r)!)
            case 4 where depth < 2: o[name] = randomValue(&r, depth + 1)
            default: o[name] = randomScalar(&r)
            }
        }
        return .object(o)
    })
}
