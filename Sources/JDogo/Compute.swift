// Compute mode: a model answers a question about a table with a short query expression ("count where status =
// \"SHIPPED\""), and JDogo evaluates it exactly over the data. Model text is parsed, never executed.

/// The result of `JDogoCompute.run`.
public struct JDogoComputeResult: Sendable, Equatable {
    /// True when the expression parsed and evaluated.
    public let ok: Bool
    /// The answer: a number, text (min/max of text, or an exact total as decimal digits when no number type holds
    /// it), a group key, a list of group keys, or null.
    public let value: JDogoValue
    /// How many rows passed the filter.
    public let matchedRows: Int
    /// With `withRefs`: the ID (or else the index) of up to 1,000 rows that passed the filter.
    public let rowRefs: [JDogoValue]
    /// True when more rows passed than `rowRefs` holds.
    public let rowRefsCapped: Bool
    /// Why it failed, when `ok` is false.
    public let error: String?
}

/// Compute mode, the same in every JDogo SDK (shared vectors in jdogo-spec `fixtures/compute_vectors.json`).
///
/// The Swift SDK has no model client, so there is no `ask`: build the prompt with `prompt` or `routingPrompt`,
/// send it to a model, read the reply with `parseAnswer`, evaluate it with `run`, and check it with `verify`.
public enum JDogoCompute {
    /// The instruction for a compute prompt (byte-identical in every SDK).
    public static let instruction =
        """
        Write a query expression to answer the question: count | count distinct(col) | sum(col) | avg(col) | min(col) | max(col) | [top|bottom] group by col with count|sum(col)|avg(col).
        Operators: = != < <= > >= in [..] and or not. is null (null or missing) / is not null / is missing (no such field) / is present (field there, even if null)
        min(col) and max(col) also work on text and timestamps. Nested fields: write customer.city.
        For lists items[], write items.sku or items.length. Use double quotes for strings.
        Examples:
          count where status = "SHIPPED"
          count distinct(city)
          group by team with sum(points)
          count where items.length >= 3
        Always answer with an expression, even when the schema already shows the number.
        Answer with one line: the expression only.
        """

    /// The instruction for a routing prompt: an expression, or NEED_ROWS when the question needs the rows.
    public static let routingInstruction =
        """
        Write a query expression to answer the question: count | count distinct(col) | sum(col) | avg(col) | min(col) | max(col).
        Operators: = != < <= > >= in [..] and or not. is null (null or missing) / is not null / is missing (no such field) / is present (field there, even if null)
        min(col) and max(col) also work on text and timestamps. Nested fields: write customer.city.
        For lists items[], write items.sku or items.length. Use double quotes for strings.
        Examples:
          count where status = "SHIPPED"
          count distinct(city)
          count where items.length >= 3
        If the question asks to list records, retrieve specific fields, look up an entity, or perform operations not supported by the grammar (such as group-by, percentage/ratios, or row arithmetic like price * qty), answer: NEED_ROWS.
        Always answer with an expression when the grammar can express the question, even when the schema already shows the number.
        Answer with one line: the expression only, or NEED_ROWS.
        """

    /// The largest number of rows `run` accepts.
    public static let maxRows = computeMaxRows

    /// Parses and evaluates `expression` over `data` (an array of records, or one record).
    ///
    /// `sum` adds each value as the decimal it is written as, so 0.1 + 0.2 is 0.3 and whole totals past 2^53 stay
    /// exact; the value is a number when one holds the total exactly, else a `.bigInt` (whole) or the digits as a
    /// `.string`. `avg` divides the exact total. A NaN or infinite value in an aggregate is an error ("out of range").
    /// `rowRefs` is filled only with `withRefs`: finding the ID column costs a pass over the data.
    public static func run(_ expression: String, data: JDogoValue, withRefs: Bool = false) -> JDogoComputeResult {
        let rows: [JDogoValue]
        switch data {
        case .array(let a): rows = a
        case .object: rows = [data]
        default: return computeFailure("Data must be a list of records")
        }
        if rows.count > computeMaxRows { return computeFailure("Dataset exceeds maximum limit of 1,000,000 rows") }
        if expression.unicodeScalars.count > 2000 { return computeFailure("Expression too long") }
        let query: ComputeQuery
        do {
            query = try computeParse(expression)
        } catch let e as ComputeParseError {
            if e.message == "Expression too long" || e.message == "Expression nested too deeply" { return computeFailure(e.message) }
            return computeFailure("Parse error: \(e.message)")
        } catch {
            return computeFailure("Parse error: \(error)")
        }
        resolveQuery(query, rows)
        return computeEvaluate(query, rows, withRefs: withRefs)
    }

    /// Recomputes `expression` over `data` independently of `run` (it shares only the parser) and compares the
    /// result with `value`. Returns "passed", "mismatch: ..." or "not checked: <reason>" for queries outside the
    /// simple checker (nested paths, list fields, group-by, mixed types). Whole sums are recounted exactly, so a
    /// rounded total is a mismatch.
    public static func verify(_ expression: String, data: JDogoValue, value: JDogoValue) -> String {
        computeVerify(expression, data, value)
    }

    /// True for group-by and the forms not validated in a live routing test (ranked or filtered groups, ratio,
    /// percent, median).
    public static func isGroupByQuery(_ expression: String?) -> Bool {
        guard let expression, let q = try? computeParse(expression) else { return false }
        switch q.agg {
        case .groupBy, .ratio: return true
        case .agg(let a): return a.name == "median"
        }
    }

    /// True when a reply says NEED_ROWS (any case, as a whole word).
    public static func isNeedRows(_ text: String?) -> Bool {
        guard let text, !text.isEmpty else { return false }
        return containsNeedRows(text)
    }

    /// The schema card a compute prompt shows instead of the rows (byte-identical in every SDK).
    public static func schemaCard(_ data: JDogoValue) -> String { computeSchemaCard(data) }

    /// The question without a trailing answer-format sentence ("Respond with only the number."): the compute
    /// prompt asks for an expression, and models obey the last instruction they read.
    public static func questionForCompute(_ question: String?) -> String { computeQuestion(question) }

    /// What a compute prompt shows of the data.
    public enum PromptView: String, Sendable, CaseIterable {
        /// The schema card: row count and one line per column, no rows (the default).
        case schema
        /// The data itself, as a JDogo AUTO data block: a plain-language note on the header features the table
        /// uses, "Data (N rows):" and the readable JDogo text, as in the Python, TypeScript and Java SDKs.
        case full
    }

    /// The compute prompt: instruction, the data (`view`) and question.
    public static func prompt(question: String, data: JDogoValue, view: PromptView = .schema) -> String {
        switch view {
        case .schema: return "\(instruction)\n\nSchema:\n\(schemaCard(data))\n\nQuestion: \(questionForCompute(question))"
        case .full: return "\(instruction)\n\n\(computeDataBlock(data))\n\nQuestion: \(questionForCompute(question))"
        }
    }

    /// The routing prompt: routing instruction, schema card and question.
    public static func routingPrompt(question: String, data: JDogoValue) -> String {
        "\(routingInstruction)\n\n\(schemaCard(data))\n\nQuestion: \(questionForCompute(question))"
    }

    /// The expression in a model reply: the first whole line that parses, after code fences, a leading label
    /// ("Expression:", "Query:", "Answer:", "Compute:"), backticks and a trailing period are removed. nil for
    /// NEED_ROWS or when no line parses.
    public static func parseAnswer(_ text: String?) -> String? { computeParseAnswer(text) }
}
