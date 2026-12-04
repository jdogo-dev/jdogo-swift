# Changelog

## 2.4.0 (unreleased)

First release, in step with JDogo 2.4.0 for Python and TypeScript and 2.4.1 for Java.

- The codec for JDogo spec 2.3.0: `JDogo.encode` (compact, with `timeDeltas` for spec 2.2 time columns), `encodeReadable`, `encodeTyped`, `encodeValue`, `decode` and `read` (typed JDogo and the JDogo 1.x reader as the spec requires), with Codable support through JSON.
- Passes every codec vector in jdogo-spec byte for byte: `conformance_encode_vectors` (206 values, 251 readable variants), `conformance_tests`, `conformance_wire_vectors`, `value_vectors`, `number_vectors`, `read_vectors` and `time_vectors`.
