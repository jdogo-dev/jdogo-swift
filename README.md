<p align="center">
  <a href="https://jdogo.dev">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/hero-dark.svg">
      <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/hero-light.svg">
      <img alt="JDogo: 67 tokens vs TOON 83 and JSON 121 for the same five records" src="https://jdogo.dev/assets/readme/hero.svg" width="100%">
    </picture>
  </a>
</p>

<p align="center">
  <a href="https://swiftpackageindex.com/jdogo-dev/jdogo-swift"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/spm.svg" alt="SwiftPM v3.1.1"></a>
  <a href="https://swift.org"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/swift-ver.svg" alt="Swift 5.9+"></a>
  <a href="https://github.com/jdogo-dev/jdogo-spec"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/spec.svg" alt="Spec 2.3.2"></a>
  <a href="https://www.apache.org/licenses/LICENSE-2.0"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/license.svg" alt="Apache-2.0"></a>
  <a href="https://jdogo.dev/docs/sdk/swift"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/docs.svg" alt="Docs"></a>
  <a href="https://youtu.be/r4_eN3yPzdk"><img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/badges/youtube.svg" alt="Watch Official Film"></a>
</p>

<p align="center">
  <strong>JDogo for Swift</strong> — Faster than <code>JSONSerialization</code> on both encode & decode, zero dependencies.<br>
  iOS 15+, macOS 12+, tvOS 15+, watchOS 8+, and Linux · Byte-identical across 11 languages.
</p>

<p align="center">
  <a href="https://jdogo.dev/playground"><strong>Playground</strong></a> ·
  <a href="https://jdogo.dev/docs/sdk/swift">Swift Docs</a> ·
  <a href="https://jdogo.dev/benchmarks">Benchmarks</a> ·
  <a href="https://jdogo.dev/docs/sdks">All 11 Languages</a>
</p>


<p align="center">
  <a href="https://youtu.be/r4_eN3yPzdk">
    <img src="https://raw.githubusercontent.com/jdogo-dev/jdogo/main/docs/images/readme/launch-film-thumb.jpg" alt="Watch JDogo 3.0 Official Launch Film on YouTube (−53.6% tokens, smaller than Avro, zero code changes)" width="85%">
  </a><br>
  <sub><a href="https://youtu.be/r4_eN3yPzdk">▶ Watch the official JDogo 3.0 launch film on YouTube (1:47)</a></sub>
</p>

---

## Install & Quick Start

Add `jdogo-swift` in `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/jdogo-dev/jdogo-swift.git", from: "3.1.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "JDogo", package: "jdogo-swift")]),
]
```

```swift
import JDogo

let orders: JDogoValue = [
    ["id": 1001, "status": "shipped", "total": 20],
    ["id": 1002, "status": "pending", "total": 25.5],
]
let text = try JDogo.encode(orders)
// "@id,status,total\n1001,shipped,20\n1002,pending,25.5"

let back = try JDogo.decode(text) // == orders
```

`Codable` structs work too:
```swift
struct Order: Codable { let id: Int; let status: String }

let text = try JDogo.encode(encodable: [Order(id: 1001, status: "shipped")])
let decoded = try JDogo.decode([Order].self, from: text)
```

---

## Why Swift apps & servers use JDogo

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/wire-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/wire-light.svg">
    <img alt="Wire size after gzip across 200 payloads: JDogo 332 KB vs Avro 417 KB vs JSON 480 KB" src="https://jdogo.dev/assets/readme/wire.svg" width="100%">
  </picture>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://jdogo.dev/assets/readme/sdk-speed-dark.svg">
    <source media="(prefers-color-scheme: light)" srcset="https://jdogo.dev/assets/readme/sdk-speed-light.svg">
    <img alt="JDogo 3.0.1 codec throughput across all 10 SDKs" src="https://jdogo.dev/assets/readme/sdk-speed.svg" width="100%">
  </picture>
</p>

- **−53.6% LLM prompt tokens** vs. minified JSON and **−30.9%** vs. TOON 4.4 (`o200k`).
- **−66.0% raw bytes** and **−30.8% after gzip** vs. minified JSON—smaller payloads for iOS/macOS apps and Swift servers.
- **12.3 MB/s encode · 29.3 MB/s decode** (faster than Foundation `JSONSerialization` at 3.2 / 16.9 MB/s on Linux).
- **200/200 lossless round trips** with `.bigInt` support and zero migration (any JSON is valid JDogo).

---

## Modes, timestamps & security limits

```swift
// Readable mode or delta-encoded UTC timestamps (+t / +t3):
let logs = try JDogo.encode(events, timeDeltas: true)
let readable = try JDogo.encode(events, mode: .readable)

// Safe by default (Spec 2.3.2): depth <= 64, collection <= 100k, expansion <= 50M chars
let value = try JDogo.decode(untrusted, maxExpansion: 50_000_000)
```

Full API & examples: **[jdogo.dev/docs/sdk/swift](https://jdogo.dev/docs/sdk/swift)**.

---

## Compute

A model answers a question about a table with a short expression, and JDogo works out the answer exactly over the data. Model text is only parsed, never run.

```swift
let prompt = JDogoCompute.prompt(question: "How many orders shipped?", data: orders) // schema card, not the rows
// view: .full sends the rows themselves as JDogo instead of the schema card
// ... send `prompt` to your model ...
if let expr = JDogoCompute.parseAnswer(reply) {           // "count where status = \"SHIPPED\""
    let result = JDogoCompute.run(expr, data: orders)     // result.value, result.matchedRows
    let check = JDogoCompute.verify(expr, data: orders, value: result.value) // "passed", "mismatch: ...", "not checked: ..."
}
```

`sum` adds each value as the decimal it is written as (0.1 + 0.2 is 0.3; whole totals past 2^53 stay exact). NaN or infinity in an aggregate is an error. There is no `ask()`: this package has no model client.

---

## Not in this release

This package is the codec and compute. The other AI helpers of the other SDKs (`ask()`, the prompt builder and its instructions, the optimizer, MCP, context sync), the streaming reader and writer, and writing JDogo 1.x text are not included.

<details>
<summary><strong>Values and type mapping</strong></summary>

`JDogoValue` is an enum: `.null`, `.bool`, `.int(Int64)`, `.bigInt(String)` (integers beyond 64 bits, kept exactly as their digits), `.double`, `.string`, `.array` and `.object(JDogoObject)`, an object that keeps its keys in order. It can be written with literals, and `JDogoValue(json:)` and `.jsonString` convert to and from JSON text with key order kept.

Values compare as JSON values: numbers by value (5 equals 5.0, spec 2.1 rule 5.2). Strings and keys compare by their exact characters, as in every other JDogo SDK: unlike Swift's `String ==`, "é" and "e" followed by a combining accent are different.

Numbers follow the spec: a whole double below 10^15 is written as an integer, other doubles with the shortest digits in ECMAScript layout (`.5`, `1e-7`, `1e+21`), NaN and infinities as `null`, and a number too large for a double (`1e999`) is a parse error. A lone UTF-16 surrogate in an escape (`"\ud83d"`), which a Swift string cannot hold, reads as U+FFFD.

</details>

<details>
<summary><strong>Development & testing</strong></summary>

```bash
git clone --recurse-submodules https://github.com/jdogo-dev/jdogo-swift
cd jdogo-swift
swift test
```

</details>

## More from JDogo

This package is one part of JDogo. Around the same format:

- **MCP proxy, no code changes.** [`@jdogo/mcp-proxy`](https://github.com/jdogo-dev/jdogo-mcp-proxy) sits in front of any MCP server in Claude Code, Cursor or Codex: smaller tool results, big tables kept as handles the agent asks exact questions of, only the changes on later calls, exported files as handles (`lens`), and opt-in fresh answers in long sessions. Start with `npx -y @jdogo/mcp-proxy init --client codex` (or `claude`, `cursor`).
- **Exact answers.** The compute in this SDK is the same computation and check the proxy's `jdogo_ctx` and `lens` use: the model writes a query, JDogo computes it over every row and checks the result. See [grounded compute](https://jdogo.dev/docs/grounded-compute). Known issue in proxy 4.4.0: arithmetic between columns (`price * qty`) is done in floating point and can be off while the answer says checked; the fix is [in review](https://github.com/jdogo-dev/jdogo-mcp-proxy/pull/34).
- **Measured in long agent sessions.** With data that changed every turn, agents using the proxy's handles and refresh policy answered 316 of 432 questions correctly against 182 with raw JSON (Claude Haiku) and 90 of 96 against 76 (Codex); simulated workloads, limits on the [benchmarks page](https://jdogo.dev/benchmarks#lsTitle).
- **Try it** in the [playground](https://jdogo.dev/playground), or read the [docs](https://jdogo.dev/docs).

## License

[Apache-2.0](LICENSE)
