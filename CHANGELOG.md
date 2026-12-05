# Changelog

## Unreleased

Spec 2.3.1 (round trips), with Java, Python and TypeScript:
- Record lines (`@:`) read a list or object followed by another field (`a=[1] b=2` failed), and write a fraction with its leading zero (`b=-0.25`; `-.25` read back as text).
- The readable encoder quotes a prefix/suffix middle that starts with `~` or `^` (it read back as null or a ditto mark).
- A top-level string that starts with U+FEFF or `!JDOGO/` is quoted (the BOM was dropped; `"!JDOGO/2 @mode TYPED"` read back as null).
- Tests run the spec's `round_trip_vectors.json`.

## 2.4.0 (2026-12-05)

First release, in step with JDogo 2.4.0 for Python and TypeScript and 2.4.1 for Java.

- The codec for JDogo spec 2.3.0: `JDogo.encode` (compact, with `timeDeltas` for spec 2.2 time columns), `encodeReadable`, `encodeTyped`, `encodeValue`, `decode` and `read` (typed JDogo and the JDogo 1.x reader as the spec requires), with Codable support through JSON.
- Passes every codec vector in jdogo-spec byte for byte: `conformance_encode_vectors` (206 values, 251 readable variants), `conformance_tests`, `conformance_wire_vectors`, `value_vectors`, `number_vectors`, `read_vectors`, `time_vectors` and the 63 shared reader edge cases in `read_edge_cases`.
- Encodes at about 10 MB/s and decodes at about 23 MB/s of equivalent JSON on the shared values (one Linux laptop).
