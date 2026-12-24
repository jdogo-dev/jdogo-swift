// The shared compute vectors (spec fixtures/compute_vectors.json): the same results, checks, schema cards and
// reply parsing in every JDogo SDK. Compared as the Python and Java conformance tests compare them.
import Foundation
import JDogo
import XCTest

/// Sign, significant digits and exponent of a decimal written as "-?digits(.digits)?(e[+-]?digits)?", so equal
/// decimals compare equal however they are spelled ("1.7e+308" and "17" followed by 307 zeros).
func decimalKey(_ text: String) -> String? {
    var s = Substring(text)
    var negative = false
    if s.first == "-" { negative = true; s = s.dropFirst() }
    var exponent = 0
    if let e = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
        guard let x = Int(s[s.index(after: e)...].replacingOccurrences(of: "+", with: "")) else { return nil }
        exponent = x
        s = s[..<e]
    }
    let pieces = s.split(separator: ".", omittingEmptySubsequences: false)
    guard pieces.count <= 2, pieces.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }) else { return nil }
    var digits = String(pieces[0]) + (pieces.count == 2 ? String(pieces[1]) : "")
    exponent += pieces[0].count
    while digits.first == "0" { digits.removeFirst(); exponent -= 1 }
    while digits.last == "0" { digits.removeLast() }
    if digits.isEmpty { return "0" }
    return (negative ? "-" : "") + digits + "e" + String(exponent)
}

func decimalText(_ v: JDogoValue) -> String? {
    switch v {
    case .int(let i): return String(i)
    case .bigInt(let s), .string(let s): return s
    case .double(let d): return d.description
    default: return nil
    }
}

final class ComputeVectorsTests: XCTestCase {
    func testAllComputeVectors() throws {
        let vectors = try fixture("compute_vectors.json").cases()
        XCTAssertEqual(vectors.count, 218)
        var checked = 0
        for v in vectors {
            let name = v.str("name"), type = v.str("type")
            switch type {
            case "eval":
                let expr = v.str("expression"), exp = v["expected"]!
                let res = JDogoCompute.run(expr, data: v["data"]!, withRefs: v["with_refs"] == true)
                let wantOK = exp["ok"] == true
                XCTAssertEqual(res.ok, wantOK, "[\(name)] ok on \(expr): \(res.error ?? "")")
                guard res.ok == wantOK else { continue }
                if wantOK {
                    if let exact = exp["exact_value"]?.stringValue {
                        // the result must equal these decimal digits exactly (an integer, a double or digits in a string)
                        let got = decimalText(res.value).flatMap(decimalKey)
                        XCTAssertNotNil(got, "[\(name)] exact value on \(expr): got \(res.value.jsonString)")
                        XCTAssertEqual(got, decimalKey(exact), "[\(name)] exact value on \(expr): got \(res.value.jsonString)")
                    } else if let want = exp["value"] {
                        switch want {
                        case .null:
                            XCTAssertEqual(res.value, .null, "[\(name)] value on \(expr)")
                        case .int, .double, .bigInt:
                            guard let g = res.value.doubleValue, let w = want.doubleValue else {
                                XCTFail("[\(name)] value on \(expr): want \(want.jsonString), got \(res.value.jsonString)")
                                continue
                            }
                            XCTAssertEqual(g, w, accuracy: 5e-6, "[\(name)] value on \(expr)")
                        default:
                            assertSame(want, res.value, "[\(name)] value on \(expr)")
                        }
                    }
                    if let m = exp["matched_rows"]?.int64Value {
                        XCTAssertEqual(res.matchedRows, Int(m), "[\(name)] matched_rows")
                    }
                    if let refs = exp["row_refs"] {
                        assertSame(refs, .array(res.rowRefs), "[\(name)] row_refs")
                    }
                    if let capped = exp["row_refs_capped"]?.boolValue {
                        XCTAssertEqual(res.rowRefsCapped, capped, "[\(name)] row_refs_capped")
                    }
                } else {
                    XCTAssertNotNil(res.error, "[\(name)] expected an error on \(expr)")
                    if let want = exp["error_contains"]?.stringValue, !want.isEmpty {
                        XCTAssert((res.error ?? "").lowercased().contains(want.lowercased()),
                                  "[\(name)] error on \(expr): want '\(want)', got '\(res.error ?? "")'")
                    }
                }
            case "check":
                let status = JDogoCompute.verify(v.str("expression"), data: v["data"]!, value: v["value"]!)
                let want = v["expected"]!.str("check_status")
                XCTAssert(status.hasPrefix(want), "[\(name)] check gave '\(status)', want '\(want)'")
            case "schema_card":
                XCTAssertEqual(JDogoCompute.schemaCard(v["data"]!), v.str("expected_card"), "[\(name)] schema card")
            case "compute_question":
                XCTAssertEqual(JDogoCompute.questionForCompute(v.str("question")), v.str("expected_question"), "[\(name)] question")
            case "parse_answer":
                let want = v["expected_expression"]?.stringValue
                XCTAssertEqual(JDogoCompute.parseAnswer(v["text"]?.stringValue), want, "[\(name)] reply \(v.str("text").debugDescription)")
            default:
                XCTFail("[\(name)] unknown case type \(type)")
                continue
            }
            checked += 1
        }
        XCTAssertEqual(checked, 218)
    }

    func testInstructionsMatchSpecFixture() throws {
        var cases: [String: String] = [:]
        for c in try fixture("instruction_vectors.json").cases("cases") { cases[c.str("constant")] = c.str("text") }
        XCTAssertEqual(JDogoCompute.routingInstruction, cases["COMPUTE_ROUTING_INSTRUCTION"])
        XCTAssertEqual(JDogoCompute.instruction, cases["COMPUTE_INSTRUCTION"])
    }
}

/// SDK-local cases: values JSON cannot hold, limits, and the exact-sum rules end to end.
final class ComputeLocalTests: XCTestCase {
    private func rows(_ values: [JDogoValue]) -> JDogoValue { .array(values.map { JDogoValue.object(["v": $0]) }) }

    func testNonFiniteValuesAreOutOfRange() {
        for bad in [Double.infinity, -Double.infinity, Double.nan] {
            for agg in ["sum", "avg", "min", "max", "median"] {
                let res = JDogoCompute.run("\(agg)(v)", data: rows([1, .double(bad)]))
                XCTAssertFalse(res.ok, "\(agg) with \(bad)")
                XCTAssert(res.error?.contains("out of range") == true, "\(agg) with \(bad): \(res.error ?? "")")
            }
            XCTAssert(JDogoCompute.verify("sum(v)", data: rows([1, .double(bad)]), value: 1).hasPrefix("not checked"))
        }
        // a NaN or infinity outside the aggregated column does not matter
        let ok = JDogoCompute.run("sum(v) where k = 1", data: [["v": 2, "k": 1], ["v": .double(.nan), "k": 2]])
        XCTAssertTrue(ok.ok)
        XCTAssertEqual(ok.value, 2)
    }

    func testExactSums() {
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([0.1, 0.2])).value, .double(0.3))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([1.5, 2.5])).value, .double(4.0))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([.int(.max), 1])).value, .bigInt("9223372036854775808"))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([1e16, 0.5])).value, .string("10000000000000000.5"))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([1e16, 1])).value, .int(10000000000000001))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([.bigInt("100000000000000000000"), 1])).value,
                       .bigInt("100000000000000000001"))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([1e308, 1e308])).value,
                       .bigInt("2" + String(repeating: "0", count: 308)))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: rows([-0.1, 0.1])).value, .double(0))
        XCTAssertEqual(JDogoCompute.run("avg(v)", data: rows([1e308, 1e308])).value, .double(1e308))
        XCTAssertEqual(JDogoCompute.run("median(v)", data: rows([1.7e308, 1.7e308])).value, .double(1.7e308))
        XCTAssertEqual(JDogoCompute.run("sum(v)", data: .array([])).value, 0)
    }

    func testVerifyRecountsWholeSumsExactly() {
        let data = rows([9007199254740993, 1])
        XCTAssertEqual(JDogoCompute.verify("sum(v)", data: data, value: 9007199254740994), "passed")
        XCTAssert(JDogoCompute.verify("sum(v)", data: data, value: .double(9007199254740994)).hasPrefix("passed"))
        XCTAssert(JDogoCompute.verify("sum(v)", data: data, value: 9007199254740992).hasPrefix("mismatch"))
        XCTAssert(JDogoCompute.verify("sum(v)", data: data, value: "9007199254740994").hasPrefix("passed"))
        XCTAssert(JDogoCompute.verify("count", data: data, value: true).hasPrefix("not checked"))
    }

    func testGroupByRanksExactTotals() {
        let data: JDogoValue = [["team": "A", "v": 100000000000000], ["team": "A", "v": 0.001],
                                ["team": "A", "v": -100000000000000], ["team": "B", "v": 0.0005]]
        XCTAssertEqual(JDogoCompute.run("top group by team with sum(v)", data: data).value, "A")
        XCTAssertEqual(JDogoCompute.run("bottom group by team with sum(v)", data: data).value, "B")
        XCTAssertEqual(JDogoCompute.verify("sum(v) where team = \"A\"", data: data, value: 0.001), "passed")
        XCTAssert(JDogoCompute.verify("sum(v) where team = \"A\"", data: data, value: 0).hasPrefix("mismatch"))
    }

    func testNeedRows() {
        XCTAssertTrue(JDogoCompute.isNeedRows("NEED_ROWS"))
        XCTAssertTrue(JDogoCompute.isNeedRows("NEED_ROWS."))
        XCTAssertTrue(JDogoCompute.isNeedRows("`NEED_ROWS`"))
        XCTAssertTrue(JDogoCompute.isNeedRows("The answer is NEED_ROWS for this dataset"))
        XCTAssertTrue(JDogoCompute.isNeedRows("need_rows"))
        XCTAssertFalse(JDogoCompute.isNeedRows("count where status = 'ACTIVE'"))
        XCTAssertFalse(JDogoCompute.isNeedRows(nil))
        XCTAssertFalse(JDogoCompute.isNeedRows(""))
    }

    func testLimits() {
        let long = "count where " + Array(repeating: "active = true", count: 600).joined(separator: " and ")
        XCTAssertEqual(JDogoCompute.run(long, data: [["active": true]]).error, "Expression too long")
        let deep = "count where " + String(repeating: "(", count: 33) + "active = true" + String(repeating: ")", count: 33)
        XCTAssertEqual(JDogoCompute.run(deep, data: [["active": true]]).error, "Expression nested too deeply")
        let huge = JDogoValue.array(Array(repeating: JDogoValue.object(["active": true]), count: 1_000_001))
        XCTAssertEqual(JDogoCompute.run("count", data: huge).error, "Dataset exceeds maximum limit of 1,000,000 rows")
        XCTAssertEqual(JDogoCompute.run("count", data: "text").error, "Data must be a list of records")
    }

    func testFullViewPrompt() {
        let rows: JDogoValue = [["status": "SHIPPED", "amount": 10], ["status": "OPEN", "amount": nil]]
        let p = JDogoCompute.prompt(question: "How many shipped? Respond with only the number.", data: rows, view: .full)
        XCTAssertEqual(p, JDogoCompute.instruction + "\n\n"
            + "Data is a CSV table of all 2 rows (the complete result; nothing was left out): the first line (after '@')"
            + " names the columns, then one row per line. '~' is null.\n\n"
            + "Data (2 rows):\n@status,amount\nSHIPPED,10\nOPEN,~\n\nQuestion: How many shipped?")
        XCTAssertEqual(JDogoCompute.prompt(question: "q", data: rows), JDogoCompute.prompt(question: "q", data: rows, view: .schema))
        XCTAssertEqual(JDogoCompute.PromptView(rawValue: "full"), .full)
    }

    /// The full view of the Python SDK, byte for byte (Tests/Fixtures/compute_full_view_vectors.json).
    func testFullViewVectors() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures").appendingPathComponent("compute_full_view_vectors.json")
        let v = try JDogoValue(json: String(decoding: FileManager.default.contents(atPath: url.path)!, as: UTF8.self))
        let cases = v.cases("cases")
        XCTAssertGreaterThan(cases.count, 10)
        for c in cases {
            let got = JDogoCompute.prompt(question: v.str("question"), data: c["data"]!, view: .full)
            XCTAssertEqual(got, JDogoCompute.instruction + "\n\n" + c.str("prompt"), c.str("name"))
        }
    }

    func testPromptsAndGroupByDetection() {
        let data: JDogoValue = [["status": "SHIPPED"], ["status": "NEW"]]
        let p = JDogoCompute.prompt(question: "How many shipped? Respond with only the number.", data: data)
        XCTAssert(p.hasPrefix(JDogoCompute.instruction + "\n\nSchema:\nTable: 2 rows\nColumns:\n"))
        XCTAssert(p.hasSuffix("\n\nQuestion: How many shipped?"))
        let r = JDogoCompute.routingPrompt(question: "How many?", data: data)
        XCTAssert(r.hasPrefix(JDogoCompute.routingInstruction + "\n\nTable: 2 rows"))
        XCTAssertTrue(JDogoCompute.isGroupByQuery("group by status with count"))
        XCTAssertTrue(JDogoCompute.isGroupByQuery("median(v)"))
        XCTAssertTrue(JDogoCompute.isGroupByQuery("ratio(count where a = 1, count)"))
        XCTAssertFalse(JDogoCompute.isGroupByQuery("count"))
        XCTAssertFalse(JDogoCompute.isGroupByQuery("not an expression"))
    }
}
