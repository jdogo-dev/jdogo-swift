// Every shared vector in jdogo-spec/fixtures that applies to the codec. A case one SDK fails is a bug in
// that SDK or in the spec, never something to skip. The fixtures come from a jdogo-spec checkout in spec/,
// at the commit SPEC_COMMIT names, or from the directory JDOGO_SPEC_DIR names.
import Foundation
import JDogo
import XCTest

func fixture(_ name: String, file: StaticString = #filePath) throws -> JDogoValue {
    let root = URL(fileURLWithPath: "\(file)").deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let dir = ProcessInfo.processInfo.environment["JDOGO_SPEC_DIR"].map { URL(fileURLWithPath: $0) } ?? root.appendingPathComponent("spec")
    let url = dir.appendingPathComponent("fixtures").appendingPathComponent(name)
    guard let data = FileManager.default.contents(atPath: url.path) else {
        throw XCTSkip("missing \(url.path): clone jdogo-spec into spec/ at SPEC_COMMIT, or set JDOGO_SPEC_DIR")
    }
    return try JDogoValue(json: String(decoding: data, as: UTF8.self))
}

extension JDogoValue {
    func cases(_ key: String? = nil) -> [JDogoValue] { (key.map { self[$0]! } ?? self).arrayValue! }
    func str(_ key: String) -> String { self[key]?.stringValue ?? "" }
}

/// {"$num": "NaN"} and the like stand for the doubles JSON cannot hold.
func special(_ v: JDogoValue) -> JDogoValue {
    switch v {
    case .array(let a): return .array(a.map(special))
    case .object(let o):
        if o.count == 1, let n = o["$num"]?.stringValue {
            return .double(n == "NaN" ? .nan : (n == "Infinity" ? .infinity : -.infinity))
        }
        return .object(JDogoObject(o.entries.map { ($0.key, special($0.value)) }))
    default: return v
    }
}

func assertSame(_ expected: JDogoValue, _ actual: JDogoValue, _ id: String, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssert(expected == actual, "\(id):\nwant \(expected.jsonString.prefix(300))\ngot  \(actual.jsonString.prefix(300))", file: file, line: line)
}

func assertThrows(_ id: String, containing message: String?, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> JDogoValue) {
    do {
        let v = try body()
        XCTFail("\(id): want an error, got \(v.jsonString)", file: file, line: line)
    } catch {
        if let message, !message.isEmpty {
            XCTAssert("\(error)".contains(message), "\(id): want an error containing '\(message)', got \(error)", file: file, line: line)
        }
    }
}

final class ConformanceTests: XCTestCase {
    func testEncodeVectors() throws {
        let vectors = try fixture("conformance_encode_vectors.json").cases()
        XCTAssertGreaterThanOrEqual(vectors.count, 200)
        for vec in vectors {
            let id = vec.str("id"), data = vec["data"]!
            XCTAssertEqual(try JDogo.encode(data), vec.str("compact"), "\(id): compact bytes")
            assertSame(data, try JDogo.decode(vec.str("compact")), "\(id): decode compact")
            for variant in vec.cases("variants") {
                let q = variant["question"]?.stringValue
                XCTAssertEqual(try JDogo.encodeReadable(data, question: q), variant.str("legible_keys"), "\(id): readable (\(q ?? "-"))")
                XCTAssertEqual(try JDogo.encodeReadable(data, question: q, denseRows: true), variant.str("dense"), "\(id): dense")
                assertSame(data, try JDogo.decode(variant.str("legible_keys")), "\(id): decode readable")
            }
        }
    }

    func testConformanceRoundTrip() throws {
        for vec in try fixture("conformance_tests.json").cases() {
            let data = vec["data"]!
            assertSame(data, try JDogo.decode(JDogo.encode(data)), vec.str("id"))
            assertSame(data, try JDogo.decode(JDogo.encode(data, mode: .typed)), vec.str("id") + " typed")
        }
    }

    func testWireVectors() throws {
        for vec in try fixture("conformance_wire_vectors.json").cases() {
            assertSame(vec["data"]!, try JDogo.decode(vec.str("wire")), vec.str("id"))
        }
    }

    func testValueVectors() throws {
        let f = try fixture("value_vectors.json")
        for c in f.cases("standalone") {
            let text = try JDogo.encodeValue(c["value"]!)
            XCTAssertEqual(text, c.str("standalone"), c.str("name"))
            assertSame(c["value"]!, try JDogo.decode(text), c.str("name") + " read back")
        }
        for c in f.cases("decode") {
            assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
        }
    }

    func testNumberVectors() throws {
        let f = try fixture("number_vectors.json")
        for c in f.cases("encode") {
            XCTAssertEqual(try JDogo.encode(special(c["value"]!)), c.str("expected"), c.str("name"))
        }
        for c in f.cases("decode") {
            let name = c.str("name"), text = c.str("text")
            if let message = c["error"]?.stringValue {
                assertThrows(name, containing: message) { try JDogo.decode(text) }
            } else if let exact = c["exact"]?.stringValue {
                XCTAssertEqual(try JDogo.decode(text), .bigInt(exact), name)
                guard case .bigInt(let digits) = try JDogo.decode(text) else { return XCTFail("\(name): not exact") }
                XCTAssertEqual(digits, exact, name)
            } else {
                assertSame(c["equals"]!, try JDogo.decode(text), name)
            }
        }
    }

    func testReadVectors() throws {
        for c in try fixture("read_vectors.json").cases("cases") {
            if c["expected"] == "error" {
                assertThrows(c.str("name"), containing: nil) { try JDogo.decode(c.str("text")) }
            } else {
                assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
            }
        }
    }

    func testTimeVectors() throws {
        let f = try fixture("time_vectors.json")
        for c in f.cases("encode") {
            let name = c.str("name"), value = c["value"]!
            let text = try JDogo.encode(value, timeDeltas: true)
            XCTAssertEqual(text, c.str("expected"), name)
            assertSame(value, try JDogo.decode(text), name + " decode")
            XCTAssertFalse(try JDogo.encode(value).contains("+t"), name + ": time columns only with the option")
        }
        for c in f.cases("decode") {
            assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
        }
        for c in f.cases("invalid") {
            assertThrows(c.str("name"), containing: c["error"]?.stringValue) { try JDogo.decode(c.str("text")) }
        }
    }

    /// The shared reader edge cases (spec fixtures/read_edge_cases.json: 1.x text, escapes, every document kind,
    /// CRLF, malformed input), then Tests/Fixtures/read_edge_cases_extra.json: cases where the spec leaves the
    /// result open and this SDK reads as Python and TypeScript do (typed text, 1.x details, 1e-400).
    func testReadEdgeCases() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent("read_edge_cases_extra.json")
        let local = try JDogoValue(json: String(decoding: FileManager.default.contents(atPath: url.path)!, as: UTF8.self))
        let all = try fixture("read_edge_cases.json").cases("cases") + local.cases("cases")
        XCTAssertGreaterThanOrEqual(all.count, 80)
        for c in all {
            if c["error"] == true {
                assertThrows(c.str("name"), containing: nil) { try JDogo.decode(c.str("text")) }
            } else {
                assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
            }
        }
    }

    /// Spec 2.3 section 7 (round_trip_vectors.json): every value written byte for byte and read back.
    func testRoundTripVectors() throws {
        let f = try fixture("round_trip_vectors.json")
        for c in f.cases("encode") {
            let value = c["value"]!
            let text: String
            switch c.str("mode") {
            case "compact": text = try JDogo.encode(value)
            case "readable": text = try JDogo.encodeReadable(value)
            default: text = try JDogo.encodeValue(value)
            }
            XCTAssertEqual(text, c.str("expected"), c.str("name"))
            assertSame(value, try JDogo.decode(text), c.str("name") + " (read back)")
        }
        for c in f.cases("decode") {
            assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
        }
    }
}
