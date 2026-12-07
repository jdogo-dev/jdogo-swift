<p align="center"><a href="https://jdogo.dev"><img src="https://jdogo.dev/assets/readme/hero.svg" alt="The same five records cost 121 tokens as JSON, 83 as TOON and 67 as JDogo" width="100%"></a></p>

# JDogo for Swift

[![Swift Package Index](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fjdogo-dev%2Fjdogo-swift%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/jdogo-dev/jdogo-swift)
[![License](https://img.shields.io/badge/license-Apache--2.0-green.svg)](https://www.apache.org/licenses/LICENSE-2.0)
[![Spec](https://img.shields.io/badge/spec-2.3.2-2e44d6.svg)](https://github.com/jdogo-dev/jdogo-spec)
[![Docs](https://img.shields.io/badge/docs-jdogo.dev-orange.svg)](https://jdogo.dev/docs/sdks)

JDogo is a compact, lossless text format for JSON-like data, made for LLM prompts and APIs. A list of objects becomes a table whose structure appears once, in a header, and the rows hold only values:

```text
@id+,customer,status,total
1001,Customer 0,shipped,20
1,Customer 1,pending,25
1,Customer 2,shipped,30
```

`id+` stores each id as the difference from the one above.

This package implements **JDogo spec 2.3.2**. It writes the same bytes as the [Java](https://github.com/jdogo-dev/jdogo-java), [Python](https://github.com/jdogo-dev/jdogo-python), [TypeScript](https://github.com/jdogo-dev/jdogo-js), [Go](https://github.com/jdogo-dev/jdogo-go), [Rust](https://github.com/jdogo-dev/jdogo-rust), [C#](https://github.com/jdogo-dev/jdogo-csharp), [Dart](https://github.com/jdogo-dev/jdogo-dart), [PHP](https://github.com/jdogo-dev/jdogo-php) and [Ruby](https://github.com/jdogo-dev/jdogo-ruby) SDKs on every shared vector in [jdogo-spec](https://github.com/jdogo-dev/jdogo-spec), and reads everything they write.

**[Try it on your own data in the playground →](https://jdogo.dev/playground)** · [Docs for Swift](https://jdogo.dev/docs/sdk/swift) · [Benchmarks](https://jdogo.dev/benchmarks) · [Every SDK](https://jdogo.dev/docs/sdks)

## Why JDogo

| | Measured |
|---|---|
| **Fewer tokens** | −53% prompt tokens against JSON, −30% against TOON 4.4, on 60 production payloads (o200k) |
| **Smaller on the wire** | 66% fewer bytes than minified JSON on 200 test payloads, 31% fewer after gzip and 21% smaller than Avro after gzip |
| **Lossless** | 200 of 200 round trips exact: key order, integers beyond 64 bits, every decimal digit, `null` kept apart from a missing value |
| **No schema to share** | Each document carries its own header, so a new field is a new column; Avro with an inferred schema kept 161 of the same 200 |
| **Same accuracy for models** | Five current models answered table questions about as well from JDogo as from JSON (364 vs 369 of 370, not a significant difference), with 40% fewer input tokens |
| **One format, eleven languages** | Every SDK writes the same bytes and reads every other's output, checked by shared vectors and cross-language fuzzing on every build |
| **Safe to adopt** | Any JSON is valid JDogo, so a reader accepts both and you can switch one service at a time |

## Where it fits

- **LLM prompts and agent tool results.** Encode rows before they go into a prompt: the model reads them as accurately as JSON, for about half the tokens.
- **APIs between services.** Send the body as `Content-Type: application/jdogo` to clients that ask for it with `Accept: application/jdogo`, and keep JSON for the rest. A Swift service can talk to Python, TypeScript, Java or any other JDogo SDK.
- **Queues, logs and files.** Event batches, telemetry and exports shrink the most: in the benchmark, a Kafka batch is 88% smaller than JSON and a 500-point time series 85% smaller, still 50% and 59% smaller after gzip.

## Install

Swift Package Manager:

```swift
dependencies: [
    .package(url: "https://github.com/jdogo-dev/jdogo-swift.git", from: "3.0.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "JDogo", package: "jdogo-swift")]),
]
```

Swift 5.9 or newer; iOS 15, macOS 12, tvOS 15, watchOS 8 and Linux. No dependencies.

## Quick start

```swift
import JDogo

let orders: JDogoValue = [
    ["id": 1001, "status": "shipped", "total": 20],
    ["id": 1002, "status": "pending", "total": 25.5],
]
let text = try JDogo.encode(orders)
// @id,status,total
// 1001,shipped,20
// 1002,pending,25.5

let back = try JDogo.decode(text)          // == orders
let status = back[0]?["status"]?.stringValue // "shipped"
```

Codable types work too, through JSON:

```swift
struct Order: Codable { let id: Int; let status: String }

let text = try JDogo.encode(encodable: [Order(id: 1001, status: "shipped")])
let orders = try JDogo.decode([Order].self, from: text)
```

`JSONEncoder` does not keep property order, so Codable values are written with their keys sorted. Build a `JDogoValue` (dictionary literals keep their order) to choose the order.

## Modes

| Function | Writes | Spec |
|---|---|---|
| `JDogo.encode(v)` | The compact document: column differences (`id+`), dictionaries (`status@a;b`), shared prefixes and suffixes (`email$@example.com`), constants (`n=42`), ditto marks (`^`). The default, lossless format. | 2.0, 2.3 |
| `JDogo.encode(v, timeDeltas: true)` | The same, with columns of UTC timestamps stored as differences (`ts+t`, `ts+t3`). Readers on spec 2.1 reject them, so turn it on once every reader is on 2.2. | 2.2 |
| `JDogo.encode(v, mode: .readable)` | Readable JDogo: full keys and values, no differences or dictionaries; wide sparse rows as `@:` record lines. Larger, but easy to read in logs and prompts. `JDogo.encodeReadable(v, question: q, denseRows: true)` matches the other SDKs' prompt encoder. | 2.3 §3 |
| `JDogo.encode(v, mode: .typed)` | Typed JDogo: a line `!JDOGO/2 @doc`, then the compact document. | 2.0 §8 |
| `JDogo.encodeValue(v)` | One value on one line, readable on its own (a context value, a tool payload). | 2.1 §2 |

| Function | Reads |
|---|---|
| `JDogo.decode(text)` | Everything, as in every JDogo SDK (spec 2.1 §10): ignores a byte-order mark, reads compact, readable and typed JDogo and any JSON, and falls back to the JDogo 1.x reader only when the text is not a valid document and carries a 1.x marker. |
| `JDogo.decode(T.self, from: text)` | `decode`, then `JSONDecoder`. |

The 3.0 names are the same in every JDogo SDK: `encode` with a `mode` and `decode`. `read` and `encodeTyped` still work but are deprecated until 3.1 (`read` is now `decode`). In 2.x `decode` read documents and JSON only; it now also reads typed and 1.x text, and `JDogo.decode(text, documentOnly: true)` keeps the 2.x behaviour. `timeDeltas` with a mode other than `.compact` throws `JDogoError.invalidArgument`.

Malformed text throws `JDogoError.syntax(offset:message:)` (a UTF-8 byte offset); readers never invent values such as nulls for missing cells. Documents nested deeper than 64 levels or with more than 100,000 items in one list throw `JDogoError.limit` (change the limits with `maxDepth:` and `maxCollection:`). The encoders refuse values nested deeper than 64 levels, so they never write text a reader would reject.

## Values

`JDogoValue` is an enum: `.null`, `.bool`, `.int(Int64)`, `.bigInt(String)` (integers beyond 64 bits, kept exactly as their digits), `.double`, `.string`, `.array` and `.object(JDogoObject)`, an object that keeps its keys in order. It can be written with literals, and `JDogoValue(json:)` and `.jsonString` convert to and from JSON text with key order kept.

Values compare as JSON values: numbers by value (5 equals 5.0, spec 2.1 rule 5.2). Strings and keys compare by their exact characters, as in every other JDogo SDK: unlike Swift's `String ==`, "é" and "e" followed by a combining accent are different.

Numbers follow the spec: a whole double below 10^15 is written as an integer, other doubles with the shortest digits in ECMAScript layout (`.5`, `1e-7`, `1e+21`), NaN and infinities as `null`, and a number too large for a double (`1e999`) is a parse error. A lone UTF-16 surrogate in an escape (`"\ud83d"`), which a Swift string cannot hold, reads as U+FFFD.

## Not in this release

This package is the codec. The AI helpers of the other SDKs (`ask()` and compute, the prompt builder and its instructions, the optimizer, MCP, context sync), the streaming reader and writer, and writing JDogo 1.x text are not included.

## Learn more

- [Swift on jdogo.dev](https://jdogo.dev/docs/sdk/swift): install, types, options, limits and errors
- [Service-to-service transfer](https://jdogo.dev/docs/use-transfer): measurements, setup and rollout
- [Format guide](https://jdogo.dev/docs/format) and the [specification](https://github.com/jdogo-dev/jdogo-spec)
- [Benchmarks](https://jdogo.dev/benchmarks): every payload, format and model, from recorded runs
- [Playground](https://jdogo.dev/playground): paste your own data and compare formats

## Development

```bash
git clone https://github.com/jdogo-dev/jdogo-spec.git spec   # the shared fixtures
git -C spec checkout "$(cat SPEC_COMMIT)"                      # at the commit this package pins
swift test                    # every codec vector in spec/fixtures, byte for byte
```

On Linux without a Swift toolchain, the official image works: `docker run --rm -v "$PWD":/pkg -w /pkg swift:6.0 swift test`. `JDOGO_SPEC_DIR` points the tests at another checkout of jdogo-spec. The `JDogoBench` and `JDogoFuzzBridge` executables are the Swift sides of the cross-language benchmark (`scripts/bench_codecs.py`) and of the cross-language fuzzers in the jdogo hub (`scripts/fuzz_codecs.py --sdks java,py,ts,swift`).

## License

Apache 2.0
