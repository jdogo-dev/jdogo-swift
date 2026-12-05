/// JDogo: a compact, lossless text format for JSON-like data, made for LLM prompts and APIs.
///
/// This module implements JDogo spec 2.3.1 and writes the same bytes as the Python, TypeScript and Java
/// SDKs on every shared conformance vector.
///
/// ```swift
/// let rows: JDogoValue = [
///     ["id": 1, "name": "Ana", "city": "Paris"],
///     ["id": 2, "name": "Bo", "city": "Oslo"],
/// ]
/// let text = try JDogo.encode(rows)  // "@id,name,city\n1,Ana,Paris\n2,Bo,Oslo"
/// let back = try JDogo.read(text)    // == rows
/// ```
public enum JDogo {
    /// The JDogo specification this module implements.
    public static let specVersion = "2.3.1"

    /// The default limits of every JDogo reader: documents nested deeper than 64 levels or holding more
    /// than 100,000 items in one list are refused. The encoders refuse values nested deeper than
    /// `maxDepth`, so they never write text a reader would reject.
    public static let maxDepth = 64
    public static let maxCollection = 100_000

    // ---------------------------------------------------------------- writing

    /// The compact JDogo document for `value`: the lossless default format, the same bytes the other SDKs
    /// write. `read` or `decode` gives the value back.
    ///
    /// With `timeDeltas`, columns of canonical UTC timestamps ('2026-11-01T08:05:51Z', or with exactly
    /// three fraction digits) are written as '+t' / '+t3' differences (spec 2.2). Readers that only know
    /// spec 2.1 reject such documents, so turn it on once every reader is on 2.2.
    public static func encode(_ value: JDogoValue, timeDeltas: Bool = false) throws -> String {
        try checkDepth(value)
        return encodeCompact(value, timeDeltas: timeDeltas)
    }

    /// Typed JDogo: the line '!JDOGO/2 @doc' followed by the compact document. null is written as
    /// '!JDOGO/2 @mode TYPED' and a line 'null', as Java writes it.
    public static func encodeTyped(_ value: JDogoValue, timeDeltas: Bool = false) throws -> String {
        let text = try encode(value, timeDeltas: timeDeltas)
        return value.isNull ? typedV1Header + "\nnull" : typedDocMarker + "\n" + text
    }

    /// One value on one line, readable on its own (spec 2.1 section 2): a context value or a tool payload.
    /// A string that would start a document, or read as another type, is quoted.
    public static func encodeValue(_ value: JDogoValue) throws -> String {
        try checkDepth(value)
        return writeInline(value, false, true)
    }

    /// Readable JDogo: full key names and values, with no differences, dictionaries or ditto marks. It is
    /// larger than `encode`'s output but easy to read in logs and prompts, and every reader decodes it.
    /// The same output as Java's DocCodec.encodeLegibleKeys, Python's encode_readable and TypeScript's
    /// encodeReadable.
    ///
    /// `question` keeps columns verbatim when it quotes one of their values, so a model can match the
    /// text it was asked about. `denseRows` keeps wide sparse rows as one table instead of '@:' record
    /// lines.
    public static func encodeReadable(_ value: JDogoValue, question: String? = nil, denseRows: Bool = false) throws -> String {
        try checkDepth(value)
        return encodeReadableText(value, question: question, denseRows: denseRows)
    }

    // ---------------------------------------------------------------- reading

    /// Reads a JDogo document, which includes any JSON text. Empty or whitespace-only text reads as null.
    /// Text that is not a valid document throws `JDogoError.syntax`; `decode` never falls back to a looser
    /// reading. Use `read` to also accept typed JDogo and text written by JDogo 1.x.
    public static func decode(_ text: String, maxDepth: Int = maxDepth, maxCollection: Int = maxCollection) throws -> JDogoValue {
        try decodeDocument(text, maxDepth: maxDepth, maxCollection: maxCollection)
    }

    /// The default reader (spec 2.1 section 10): ignores a byte-order mark, reads typed JDogo
    /// ('!JDOGO/2') and documents, and reads text as JDogo 1.x only when it is not a valid document and
    /// carries a 1.x marker. Anything else that does not parse throws the document reader's error.
    public static func read(_ text: String, maxDepth: Int = maxDepth, maxCollection: Int = maxCollection) throws -> JDogoValue {
        let text = text.unicodeScalars.first == "\u{FEFF}" ? String(text.unicodeScalars.dropFirst()) : text
        let legacy = LegacyReader(maxDepth: maxDepth, maxCollection: maxCollection)
        if text.unicodeScalars.drop(while: { [" ", "\t", "\r", "\n"].contains($0) }).starts(with: "!JDOGO/2".unicodeScalars) {
            return try legacy.decodeTyped(text)
        }
        do {
            return try decodeDocument(text, maxDepth: maxDepth, maxCollection: maxCollection)
        } catch JDogoError.syntax(let offset, let message) {
            if looksV1(text) { return try legacy.decodeV1(text) }
            throw JDogoError.syntax(offset: offset, message: message)
        }
    }

    private static func checkDepth(_ v: JDogoValue, _ depth: Int = 0) throws {
        switch v {
        case .array(let items):
            if depth >= maxDepth { throw JDogoError.limit("Maximum recursion depth exceeded: \(depth + 1) > \(maxDepth)") }
            for e in items { try checkDepth(e, depth + 1) }
        case .object(let o):
            if depth >= maxDepth { throw JDogoError.limit("Maximum recursion depth exceeded: \(depth + 1) > \(maxDepth)") }
            for e in o.orderedValues { try checkDepth(e, depth + 1) }
        default:
            break
        }
    }
}
