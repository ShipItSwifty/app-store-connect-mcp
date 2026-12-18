import AppStoreConnectKit
import Foundation
import MCP

extension ContentBlock {
    var isText: Bool {
        if case .text = self { return true }
        return false
    }

    var text: String? {
        guard case .text(let text, _, _) = self else { return nil }
        return text
    }
}

/// One argument of a ``ToolSpec``, from which the JSON Schema is generated.
struct ToolArgument: Sendable {
    /// The JSON Schema type this argument accepts.
    enum Kind: Sendable {
        case string
        case integer
        case boolean
        /// Query parameters: a JSON object whose values are strings, numbers, booleans
        /// or arrays of those, or a string holding such an object or a URL query string.
        case queryParameters

        /// The schema keywords, other than `description`, that describe this kind.
        var schema: [String: Value] {
            switch self {
            case .string:
                return ["type": .string("string")]
            case .integer:
                return ["type": .string("integer")]
            case .boolean:
                return ["type": .string("boolean")]
            case .queryParameters:
                let scalar: [Value] = [.string("string"), .string("number"), .string("boolean")]
                return [
                    "type": .array([.string("object"), .string("string")]),
                    "additionalProperties": .object([
                        "type": .array(scalar + [.string("array")]),
                        "items": .object(["type": .array(scalar)]),
                    ]),
                ]
            }
        }
    }

    let name: String
    let kind: Kind
    let description: String
    let isRequired: Bool

    static func string(_ name: String, _ description: String, required: Bool = false) -> ToolArgument {
        ToolArgument(name: name, kind: .string, description: description, isRequired: required)
    }

    static func integer(_ name: String, _ description: String) -> ToolArgument {
        ToolArgument(name: name, kind: .integer, description: description, isRequired: false)
    }

    static func boolean(_ name: String, _ description: String) -> ToolArgument {
        ToolArgument(name: name, kind: .boolean, description: description, isRequired: false)
    }

    static func queryParameters(_ name: String, _ description: String) -> ToolArgument {
        ToolArgument(name: name, kind: .queryParameters, description: description, isRequired: false)
    }
}

/// Typed access to the arguments of one tool call.
///
/// Every accessor is strict about JSON types. An argument that is present with a type
/// it cannot be read as throws, naming the argument and the type it takes, rather than
/// reading as absent: an optional filter that read as absent would run the tool
/// unfiltered and answer a different question than the one asked. A few unambiguous
/// coercions that models commonly need are accepted: a numeric string for an integer,
/// an integral number for a string, and `"true"` or `"false"` for a boolean. `null`
/// and an empty string both mean "not provided".
struct ToolArguments: Sendable {
    @TaskLocal static var task: TaskContext?

    func progress(_ step: Double, _ message: String) async throws {
        try Task.checkCancellation()
        try await Self.task?.reportProgress(step, message: message)
    }

    private let values: [String: Value]

    init(_ values: [String: Value]) {
        self.values = values
    }

    /// A required string argument.
    ///
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` when absent or empty, so a
    ///   caller that forgot an argument gets a usable message instead of a decode error,
    ///   and when present with a type that is not a string.
    func require(_ key: String) throws -> String {
        guard let value = try string(key) else {
            throw ASCError.invalidConfiguration(reason: "Missing required argument '\(key)'.")
        }
        return value
    }

    /// An optional string argument. An integral number reads as its decimal digits, so
    /// a numeric id sent as a JSON number still works.
    ///
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for a boolean, a fractional
    ///   number, an array or an object.
    func string(_ key: String) throws -> String? {
        guard let value = provided(key) else { return nil }
        switch value {
        case .string(let string):
            return string
        case .int(let number):
            return String(number)
        case .double(let number):
            if let integral = Int(exactly: number) { return String(integral) }
        case .null, .bool, .array, .object:
            break
        }
        throw Self.wrongType(key, value, expected: "a string")
    }

    /// An optional integer argument, falling back to `defaultValue`. A string of
    /// decimal digits reads as the number it spells.
    ///
    /// The value is clamped to `1...max`: a host that sends `limit: 0` would otherwise
    /// get an empty list back with no explanation, and one that sends `limit: 100000`
    /// would walk every page of a collection and burn the hourly rate limit.
    ///
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for a fractional number, a
    ///   string that is not an integer, a boolean, an array or an object.
    func int(_ key: String, default defaultValue: Int, max maxValue: Int = 200) throws -> Int {
        guard let value = provided(key) else { return defaultValue }
        let number: Int?
        switch value {
        case .int(let integer):
            number = integer
        case .double(let double):
            number = Int(exactly: double)
        case .string(let string):
            number = Int(string.trimmingCharacters(in: .whitespaces))
        case .null, .bool, .array, .object:
            number = nil
        }
        guard let number else { throw Self.wrongType(key, value, expected: "an integer") }
        return min(max(number, 1), maxValue)
    }

    /// An optional boolean argument, `false` when not provided. Tolerates the strings
    /// `"true"` and `"false"` in any case, which some MCP hosts send for a boolean field.
    ///
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for any other string, a
    ///   number, an array or an object.
    func bool(_ key: String) throws -> Bool {
        guard let value = provided(key) else { return false }
        switch value {
        case .bool(let bool):
            return bool
        case .string(let string) where string.lowercased() == "true":
            return true
        case .string(let string) where string.lowercased() == "false":
            return false
        case .null, .int, .double, .string, .array, .object:
            throw Self.wrongType(key, value, expected: "a boolean (true or false)")
        }
    }

    /// Query parameters for a request, keyed by parameter name.
    ///
    /// Accepts a JSON object whose values are strings, numbers, booleans, or arrays of
    /// those (an array joins with commas, as Apple's `fields[…]` and `filter[…]`
    /// parameters expect); a string holding such an object; or a URL query string such
    /// as `limit=5&filter[platform]=IOS`, with or without a leading `?`. Numbers render
    /// without a fractional part when they are integral and booleans as `true` or
    /// `false`. A `null` member is left out. Empty when the argument is not provided.
    ///
    /// - Throws: ``ASCError/invalidConfiguration(reason:)`` for any other shape, naming
    ///   the argument and showing the accepted form.
    func queryParameters(_ key: String) throws -> [String: String] {
        guard let value = provided(key) else { return [:] }
        switch value {
        case .object(let object):
            return try Self.queryParameters(object, key)
        case .string(let raw):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix("{") {
                guard let object = try? JSONDecoder().decode(Value.self, from: Data(text.utf8)).objectValue else {
                    throw Self.wrongQuery(key, "a string that is not valid JSON")
                }
                return try Self.queryParameters(object, key)
            }
            if let parameters = Self.parseQueryString(text.hasPrefix("?") ? String(text.dropFirst()) : text) {
                return parameters
            }
        case .null, .bool, .int, .double, .array:
            break
        }
        throw Self.wrongQuery(key, Self.describe(value))
    }

    /// The argument's value, or nil when it is absent, `null`, or an empty string.
    private func provided(_ key: String) -> Value? {
        guard let value = values[key] else { return nil }
        switch value {
        case .null:
            return nil
        case .string(let string) where string.isEmpty:
            return nil
        default:
            return value
        }
    }

    private static func queryParameters(_ object: [String: Value], _ key: String) throws -> [String: String] {
        try object.reduce(into: [String: String]()) { result, member in
            guard let rendered = try queryValue(member.value, parameter: member.key, argument: key) else { return }
            result[member.key] = rendered
        }
    }

    /// One query parameter's value as it goes on the wire, or nil to leave it out.
    private static func queryValue(_ value: Value, parameter: String, argument: String) throws -> String? {
        switch value {
        case .null:
            return nil
        case .array(let items):
            let rendered = try items.map { item in
                guard let scalar = queryScalar(item) else {
                    throw ASCError.invalidConfiguration(
                        reason: "Query parameter '\(parameter)' in '\(argument)' is an array holding "
                            + "\(describe(item)); its items must be strings, numbers or booleans."
                    )
                }
                return scalar
            }
            return rendered.isEmpty ? nil : rendered.joined(separator: ",")
        default:
            guard let scalar = queryScalar(value) else {
                throw ASCError.invalidConfiguration(
                    reason: "Query parameter '\(parameter)' in '\(argument)' must be a string, number, boolean, "
                        + "or an array of those (joined with commas); got \(describe(value))."
                )
            }
            return scalar
        }
    }

    private static func queryScalar(_ value: Value) -> String? {
        switch value {
        case .string(let string):
            return string
        case .int(let number):
            return String(number)
        case .double(let number):
            return Int(exactly: number).map(String.init) ?? String(number)
        case .bool(let bool):
            return bool ? "true" : "false"
        case .null, .array, .object:
            return nil
        }
    }

    /// Parses `name=value&name=value`, percent-decoding each part. Nil when any
    /// non-empty pair has no `=` or no name, so a bare word is refused, not sent.
    private static func parseQueryString(_ text: String) -> [String: String]? {
        let pairs = text.split(separator: "&", omittingEmptySubsequences: true)
        guard !pairs.isEmpty else { return nil }
        var parameters: [String: String] = [:]
        for pair in pairs {
            guard let separator = pair.firstIndex(of: "="), separator != pair.startIndex else { return nil }
            let name = String(pair[..<separator])
            let value = String(pair[pair.index(after: separator)...])
            parameters[name.removingPercentEncoding ?? name] = value.removingPercentEncoding ?? value
        }
        return parameters
    }

    private static func wrongQuery(_ key: String, _ got: String) -> ASCError {
        .invalidConfiguration(
            reason: "Argument '\(key)' must be a JSON object of query parameters, such as "
                + "{\"limit\":5,\"filter[platform]\":\"IOS\",\"fields[apps]\":[\"name\",\"bundleId\"]}, "
                + "or a query string such as limit=5&filter[platform]=IOS; got \(got)."
        )
    }

    private static func wrongType(_ key: String, _ value: Value, expected: String) -> ASCError {
        .invalidConfiguration(reason: "Argument '\(key)' must be \(expected); got \(describe(value)).")
    }

    /// A short description of a JSON value for an error message.
    private static func describe(_ value: Value) -> String {
        switch value {
        case .null:
            return "null"
        case .bool(let bool):
            return "the boolean \(bool)"
        case .int(let number):
            return "the number \(number)"
        case .double(let number):
            return "the number \(number)"
        case .string(let string):
            let shown = string.count > 40 ? String(string.prefix(40)) + "…" : string
            return "the string \"\(shown)\""
        case .array:
            return "an array"
        case .object:
            return "an object"
        }
    }
}

/// A tool's schema and its implementation, declared together.
///
/// Keeping the two in one value means the catalog the server advertises and the
/// dispatcher that serves it cannot drift apart — there is no separate `switch` to
/// forget a case in, and the JSON Schema is derived from the same argument list the
/// handler reads.
struct ToolSpec: Sendable {
    typealias Handler = @Sendable (ToolArguments, CITools.ClientProvider) async throws -> CallTool.Result

    let name: String
    let title: String
    let description: String
    let arguments: [ToolArgument]
    /// Whether the tool only reads. Advertised to the host as `readOnlyHint`, which is
    /// what lets a client auto-approve a call instead of prompting for every lookup —
    /// worth carrying, since an investigation is dozens of calls deep.
    let isReadOnly: Bool
    /// JSON Schema of the result, for tools whose payload is one of this package's own
    /// report models. When set, the tool advertises it as `outputSchema` and its result
    /// carries the payload as `structuredContent` too. See ``OutputSchemas``.
    let outputSchema: Value?
    let handler: Handler

    init(
        name: String,
        description: String,
        arguments: [ToolArgument] = [],
        title: String? = nil,
        isReadOnly: Bool = true,
        outputSchema: Value? = nil,
        handler: @escaping Handler
    ) {
        self.name = name
        let words = name.replacingOccurrences(of: "asc_", with: "").split(separator: "_")
        let labels = ["ci": "Xcode Cloud", "api": "API", "testflight": "TestFlight", "whats": "What's"]
        self.title = title ?? words.map { labels[String($0)] ?? $0.capitalized }.joined(separator: " ")
        self.description = description
        self.arguments = arguments
        self.isReadOnly = isReadOnly
        self.outputSchema = outputSchema
        self.handler = handler
    }

    /// The MCP tool advertised to the host, with its schema generated from ``arguments``.
    static let backgroundTools: Set<String> = [
        "asc_ci_failure_report", "asc_ci_failure_report_with_logs", "asc_ci_latest_failure", "asc_ci_analyze_log",
        "asc_get_analytics_report", "asc_list_analytics_reports",
    ]

    var tool: Tool {
        let properties: [String: Value] = Dictionary(
            uniqueKeysWithValues: arguments.map { argument in
                (
                    argument.name,
                    .object(argument.kind.schema.merging(["description": .string(argument.description)]) { _, new in new })
                )
            })

        var schema: [String: Value] = [
            "type": .string("object"),
            "properties": .object(properties),
        ]
        let required = arguments.filter(\.isRequired).map { Value.string($0.name) }
        if !required.isEmpty {
            schema["required"] = .array(required)
        }

        var tool = Tool(
            name: name,
            description: description,
            inputSchema: .object(schema),
            title: title,
            annotations: .init(
                title: title,
                readOnlyHint: isReadOnly,
                destructiveHint: !isReadOnly,
                idempotentHint: isReadOnly,
                // Every tool talks to Apple's servers, whose state this server does not own.
                openWorldHint: true
            ),
            outputSchema: outputSchema,
            execution: Self.backgroundTools.contains(name) ? .taskOptional : nil
        )
        if ReportView.tools.contains(name) { tool.ui = UIToolMetadata(resourceURI: ReportView.uri) }
        return tool
    }
}

extension CallTool.Result {
    /// This result with its JSON payload also attached as `structuredContent`.
    ///
    /// The text block stays, as the spec asks, for hosts that only read `content`.
    /// Only a JSON object qualifies — `structuredContent` must be one — and an error
    /// result is returned unchanged.
    func addingStructuredContent() -> CallTool.Result {
        guard isError != true else { return self }
        let structured =
            content
            .filter(\.isText)
            .compactMap(\.text)
            .compactMap { try? JSONDecoder().decode(Value.self, from: Data($0.utf8)) }
            .filter { $0.objectValue != nil }
            .first
        guard let structured else { return self }
        // `Optional.some` pins the non-throwing overload; a bare `Value` would match
        // the SDK's generic `Codable` initializer, which throws.
        return CallTool.Result(content: content, structuredContent: Optional.some(structured), isError: isError, meta: meta)
    }
}
