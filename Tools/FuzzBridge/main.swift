// The Swift side of the cross-language fuzzers in the jdogo hub (scripts/fuzz_codecs.py,
// scripts/fuzz_malformed.py). It speaks the same protocol as the other bridges:
//
//   swift run JDogoFuzzBridge encode in.json out.json    in: JSON array of JSON texts;          out: [{ok, text | error}]
//   timeencode                                            the same, with spec 2.2 time columns turned on
//   reencode                                              in: documents; decode each and encode it again
//   swift run JDogoFuzzBridge decode in.json out.json    in: JSON array of documents (or null); out: [{ok, json | error}]
//   typedencode / typeddecode                             the same, for typed JDogo
//   legacydecode                                          decode with the default reader (1.x fallback)
//
// Each result also carries "ms", the time the call took.
import Foundation
import JDogo

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: JDogoFuzzBridge <mode> in.json out.json\n".utf8))
    exit(2)
}
let (mode, inFile, outFile) = (args[1], args[2], args[3])
let items = try JDogoValue(json: String(decoding: FileManager.default.contents(atPath: inFile)!, as: UTF8.self)).arrayValue!

func run(_ item: JDogoValue) -> JDogoObject {
    do {
        guard case .string(let text) = item else { throw JDogoError.unsupported("no input") }
        switch mode {
        case "encode": return ["ok": true, "text": .string(try JDogo.encode(JDogoValue(json: text)))]
        case "timeencode": return ["ok": true, "text": .string(try JDogo.encode(JDogoValue(json: text), timeDeltas: true))]
        case "reencode": return ["ok": true, "text": .string(try JDogo.encode(JDogo.decode(text, documentOnly: true)))]
        case "typedencode": return ["ok": true, "text": .string(try JDogo.encode(JDogoValue(json: text), mode: .typed))]
        case "decode": return ["ok": true, "json": .string(try JDogo.decode(text, documentOnly: true).jsonString)]
        case "typeddecode", "legacydecode": return ["ok": true, "json": .string(try JDogo.decode(text).jsonString)]
        default: throw JDogoError.unsupported("unknown mode \(mode)")
        }
    } catch {
        let type = error is JDogoError ? "JDogoError" : String(describing: Swift.type(of: error))
        let message = "\(error)".split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return ["ok": false, "error": .string("\(type): \(message)"), "errorType": .string(type)]
    }
}

var results: [JDogoValue] = []
for item in items {
    let start = DispatchTime.now().uptimeNanoseconds
    var r = run(item)
    r["ms"] = .double(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
    results.append(.object(r))
}
_ = FileManager.default.createFile(atPath: outFile, contents: Data(JDogoValue.array(results).jsonString.utf8))
