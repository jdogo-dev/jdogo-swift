// The shared 3.0 API vectors (spec fixtures/api_vectors.json): the same encode and decode results in every
// JDogo SDK.
import Foundation
import JDogo
import XCTest

final class APIVectorTests: XCTestCase {
    private let modes: [String: JDogo.Mode] = ["compact": .compact, "readable": .readable, "typed": .typed]

    private func isKind(_ error: Error, _ kind: String) -> Bool {
        switch (error as? JDogoError, kind) {
        case (.syntax?, "decode"), (.limit?, "limit"), (.invalidArgument?, "argument"): return true
        default: return false
        }
    }

    private func section(_ name: String) throws -> [JDogoValue] {
        let cases = try fixture("api_vectors.json").cases(name)
        XCTAssertFalse(cases.isEmpty, name)
        return cases
    }

    func testEncode() throws {
        for c in try section("encode") {
            let name = c.str("name"), value = c["value"]!
            let text = try JDogo.encode(value, mode: modes[c.str("mode")]!, timeDeltas: c["timeDeltas"] == true)
            XCTAssertEqual(text, c.str("expected"), name)
            assertSame(value, try JDogo.decode(text), name + ": decode")
        }
    }

    func testEncodeErrors() throws {
        for c in try section("encodeErrors") {
            let name = c.str("name")
            guard let mode = modes[c.str("mode")] else {
                // Mode is an enum: an unknown mode such as "v1" cannot be written, so the compiler refuses it.
                XCTAssertEqual(c.str("error"), "argument", name)
                continue
            }
            var value = c["value"] ?? .null
            if case .int(let n)? = c["nest"] {
                value = 1
                for _ in 0..<n { value = .array([value]) }
            }
            XCTAssertThrowsError(try JDogo.encode(value, mode: mode, timeDeltas: c["timeDeltas"] == true), name) {
                XCTAssert(self.isKind($0, c.str("error")), "\(name): want a \(c.str("error")) error, got \($0)")
            }
        }
    }

    func testDecode() throws {
        for c in try section("decode") {
            assertSame(c["expected"]!, try JDogo.decode(c.str("text")), c.str("name"))
        }
    }

    func testDecodeErrors() throws {
        for c in try section("decodeErrors") {
            let name = c.str("name")
            XCTAssertThrowsError(try JDogo.decode(c.str("text")), name) {
                XCTAssert(self.isKind($0, c.str("error")), "\(name): want a \(c.str("error")) error, got \($0)")
            }
        }
    }

    func testDocumentOnlyKeepsThe2xDecode() throws {
        for text in [try JDogo.encode(["a": 1], mode: .typed), "@id,name\n1|Ana", "@"] {
            XCTAssertNoThrow(try JDogo.decode(text), text)
            XCTAssertThrowsError(try JDogo.decode(text, documentOnly: true), text) {
                guard case .syntax? = $0 as? JDogoError else { return XCTFail("\(text): want a syntax error, got \($0)") }
            }
        }
        XCTAssertEqual(try JDogo.decode("@id\n1", documentOnly: true), [["id": 1]])
    }

    @available(*, deprecated)
    func testTheTwoXNamesStillWorkUntil31() throws {
        XCTAssertEqual(try JDogo.encodeTyped(["a": 1]), try JDogo.encode(["a": 1], mode: .typed))
        XCTAssertEqual(try JDogo.read("@id\n1\n2"), try JDogo.decode("@id\n1\n2"))
    }
}
