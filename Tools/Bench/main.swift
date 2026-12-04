// The Swift side of the cross-language codec benchmark in the jdogo hub (scripts/bench_codecs.py). Every
// SDK's bench program does the same:
//
//   swift run -c release JDogoBench <conformance_encode_vectors.json> <out.json>
//
// It reads the 206 shared values, checks that its compact output equals the shared bytes, then times one
// pass over all values for each operation: compact encode, decode of the compact documents, readable
// encode, and Foundation's JSONSerialization encode and decode as a baseline. Each time is the median of
// 11 batches of at least 200 ms, after 1 s of warm-up. It writes nanoseconds per pass.
import Foundation
import JDogo

var sink: Any?

func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

func median(_ op: () throws -> Void) rethrows -> Double {
    let warm = now()
    while now() - warm < 1_000_000_000 { try op() }
    let one = now()
    try op()
    let per = max(1, Int(200_000_000 / max(1, now() - one)))
    var batches: [Double] = []
    for _ in 0..<11 {
        let start = now()
        for _ in 0..<per { try op() }
        batches.append(Double(now() - start) / Double(per))
    }
    return batches.sorted()[5]
}

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write(Data("usage: JDogoBench <conformance_encode_vectors.json> <out.json>\n".utf8))
    exit(2)
}
let raw = FileManager.default.contents(atPath: args[1])!
let vectors = try JDogoValue(json: String(decoding: raw, as: UTF8.self)).arrayValue!
let values = vectors.map { $0["data"]! }
let compact = vectors.map { $0["compact"]!.stringValue! }
let plain = (try JSONSerialization.jsonObject(with: raw) as! [[String: Any]]).map { $0["data"]! }
let jsonTexts = try plain.map { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
let mismatches = try zip(values, compact).filter { try JDogo.encode($0.0) != $0.1 }.count

let ns: [String: Double] = [
    "encode": try median { for v in values { sink = try JDogo.encode(v) } },
    "decode": try median { for c in compact { sink = try JDogo.decode(c) } },
    "readable": try median { for v in values { sink = try JDogo.encodeReadable(v) } },
    "json_encode": try median { for v in plain { sink = try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed]) } },
    "json_decode": try median { for t in jsonTexts { sink = try JSONSerialization.jsonObject(with: t, options: [.fragmentsAllowed]) } },
]
let result: [String: Any] = ["sdk": "swift", "values": values.count, "mismatches": mismatches, "ns": ns]
_ = FileManager.default.createFile(atPath: args[2], contents: try JSONSerialization.data(withJSONObject: result))
