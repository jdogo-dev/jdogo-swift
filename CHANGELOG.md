# Changelog


## 3.1.1 (2026-12-25)

All 11 JDogo SDKs are released together as 3.1.1, on jdogo-spec `471a217`. The only code change is in jdogo-js (TypeScript / JavaScript).

- No changes in this SDK; it is released so every SDK keeps one version.

## 3.1.0 (2026-12-24)

All 11 JDogo SDKs are released together as 3.1.0, on jdogo-spec `471a217` (218 shared compute cases).

- **Compute (`JDogoCompute`), new.** The compute mode of the Python, TypeScript and Java SDKs: `run(_:data:withRefs:)` evaluates a model's query expression (count, count distinct, sum, avg, min, max, median, group by, ratio, percent) over records, `verify(_:data:value:)` recomputes it independently ("passed", "mismatch: ...", "not checked: ..."), `schemaCard`, `prompt` and `routingPrompt` build the prompt, and `parseAnswer`, `isNeedRows` and `questionForCompute` read the question and the reply. Model text is only parsed, never run. There is no `ask()`: this package has no model client.
- **Exact sums, as in jdogo-js 3.0.3.** `sum` adds each value as the decimal it is written as: 0.1 + 0.2 is 0.3, and whole totals past 2^53 (and 1e308 + 1e308) are exact. The value is a `.double` when a double holds the total exactly, else a `.int` or `.bigInt` for a whole total, else its digits as a `.string`. `avg` divides the exact total, `median` takes its midpoint without overflowing, and NaN or infinity in an aggregate is an error ("Value out of range"). `verify` recounts whole sums exactly, so a rounded total is a `mismatch`.
- **Exact group-by scores.** `top`/`bottom`/`rank` group by `sum` or `avg` rank groups by their exact totals (A with 1e14 + 0.001 - 1e14 beats B with 0.0005), and ties compare exactly; `verify` recounts decimal sums and averages from the values as written, so a total of 0.001 after cancellation is `passed`.
- **Full data view.** `prompt(question:data:view: .full)` sends the data itself instead of the schema card: the instruction, then a JDogo AUTO data block (a plain-language note on the header features the table uses, `Data (N rows):` and the readable JDogo text, rows numbered from 20 rows), then the question, byte for byte the Python, TypeScript and Java full view. `JDogoCompute.PromptView` is `.schema` (the default) or `.full`. Tests check 16 prompts made by the Python SDK (`Tests/Fixtures/compute_full_view_vectors.json`).
- Tests run all 218 shared compute vectors (`spec/fixtures/compute_vectors.json`) and check both instructions against `instruction_vectors.json`. `SPEC_COMMIT` moves to jdogo-spec `471a217`.

## 3.0.2 (2026-12-08)

Spec 2.3.2. No output changes: every document is written with the same bytes as 3.0.1.

- No code changes.
- Tests run (`SPEC_COMMIT`) the shared vectors of spec commit `89e5317` (6 new API cases).

## 3.0.1 (2026-12-06)

Spec 2.3.2. No output changes: every document is written with the same bytes as 3.0.0.

- **Security: expansion limit (spec 2.3.2 section 8).** Column constants, dictionary entries, prefixes, suffixes and `^` cells let a short document stand for far more data: 0.3 MB could read as 10 GB. `JDogo.decode` now counts what these copy (in UTF-8 bytes) and throws `JDogoError.limit` past 50,000,000 (`maxExpansion:`, `JDogo.maxExpansion`).
## 3.0.0 (2026-12-05)

The 3.0 names, the same in every JDogo SDK. The format does not change: the bytes are those of 2.4.0 (spec 2.3.1).

- **`encode` takes a mode:** `JDogo.encode(v, mode: .readable)`, `JDogo.encode(v, mode: .typed)`; `.compact` is the default. `timeDeltas` with another mode throws the new `JDogoError.invalidArgument` (a new case: a `switch` over `JDogoError` needs it).
- **`decode` reads everything** (typed JDogo, documents, any JSON, and JDogo 1.x when the text carries a 1.x marker), as `read` did and as `decode` does in every SDK. In 2.x it read documents and JSON only. `decode(T.self, from:)` uses it.
- **`documentOnly: true`** keeps 2.x `decode`: documents and JSON only; typed and 1.x text throw `JDogoError.syntax`.
- **Deprecated until 3.1:** `read` (now `decode`) and `encodeTyped` (`encode` with `.typed`). `encodeReadable` stays for its `question` and `denseRows` options.
- Tests run the shared 3.0 API vectors (`spec/fixtures/api_vectors.json`, 56 cases).
- **No git submodule:** SwiftPM clones a package's submodules, and the private jdogo-spec submodule would make the package fail to resolve. The spec commit the tests use is now in `SPEC_COMMIT`; CI checks it out into `spec/`.

## 2.4.0 (2026-12-05)

First release, in step with JDogo 2.4.0 for Python and TypeScript and 2.4.1 for Java.

- The codec for JDogo spec 2.3.1: `JDogo.encode` (compact, with `timeDeltas` for spec 2.2 time columns), `encodeReadable`, `encodeTyped`, `encodeValue`, `decode` and `read` (typed JDogo and the JDogo 1.x reader as the spec requires), with Codable support through JSON.
- Passes every codec vector in jdogo-spec byte for byte: `conformance_encode_vectors` (206 values, 251 readable variants), `conformance_tests`, `conformance_wire_vectors`, `value_vectors`, `number_vectors`, `read_vectors`, `time_vectors` and the 63 shared reader edge cases in `read_edge_cases`.
- Encodes at about 10 MB/s and decodes at about 23 MB/s of equivalent JSON on the shared values (one Linux laptop).
- Spec 2.3.1 round trips, with Java, Python and TypeScript:
  - Record lines (`@:`) read a list or object followed by another field (`a=[1] b=2` failed), and write a fraction with its leading zero (`b=-0.25`; `-.25` read back as text).
  - The readable encoder quotes a prefix/suffix middle that starts with `~` or `^` (it read back as null or a ditto mark).
  - A top-level string that starts with U+FEFF or `!JDOGO/` is quoted (the BOM was dropped; `"!JDOGO/2 @mode TYPED"` read back as null).
  - Tests run the spec's `round_trip_vectors.json`.
