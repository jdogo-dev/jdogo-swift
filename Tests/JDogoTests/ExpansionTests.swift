import Foundation
import JDogo
import XCTest

// Spec 2.3.2 section 8: the expansion limit (expansion_vectors.json) and the public collection limit.
final class ExpansionTests: XCTestCase {
    private func textOf(_ c: JDogoValue) -> String {
        var text = c.str("text")
        if let rep = c["repeat"], case .int(let n)? = rep["count"] {
            text += String(repeating: "\n" + rep.str("line"), count: Int(n))
        }
        return text
    }

    func testEveryExpansionVector() throws {
        let cases = try fixture("expansion_vectors.json").cases("cases")
        XCTAssertGreaterThanOrEqual(cases.count, 30)
        for c in cases {
            var limit = JDogo.maxExpansion
            if case .int(let n)? = c["options"]?["maxExpansion"] { limit = Int(n) }
            if let expected = c["expected"] {
                assertSame(expected, try JDogo.decode(textOf(c), maxExpansion: limit), c.str("name"))
            } else {
                XCTAssertThrowsError(try JDogo.decode(textOf(c), maxExpansion: limit), c.str("name")) { error in
                    guard case JDogoError.limit(let message) = error else { return XCTFail("\(c.str("name")): \(error)") }
                    XCTAssertTrue(message.contains("expansion"), c.str("name"))
                }
            }
        }
    }

    func testCollectionLimitCanBeRaised() throws {
        let big = "@a" + String(repeating: "\n1", count: 150_000)
        XCTAssertThrowsError(try JDogo.decode(big))
        XCTAssertEqual(try JDogo.decode(big, maxCollection: 200_000).arrayValue?.count, 150_000)
    }
}
