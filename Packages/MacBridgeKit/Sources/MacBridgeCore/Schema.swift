/// A JSON Schema fragment for tool inputs.
///
/// Schemas stay inside the subset every supported client accepts: `type`,
/// `properties`, `required`, `items`, `enum`, `description`, `minimum`,
/// `maximum`, `minItems`, `maxItems`, `minLength`, `maxLength`. No `oneOf`/`$ref`.
///
/// The same schema validates arguments at runtime (see ``validate(_:path:)``), so
/// limits are declared once and the assistant gets precise errors.
public indirect enum Schema: Sendable {
    case string(description: String?, allowed: [String]?, minLength: Int?, maxLength: Int?)
    case integer(description: String?, minimum: Int?, maximum: Int?)
    case number(description: String?, minimum: Double?, maximum: Double?)
    case boolean(description: String?)
    case array(items: Schema, description: String?, minItems: Int?, maxItems: Int?)
    case object(properties: [(String, Schema)], required: Set<String>, description: String?)

    // MARK: Builders

    public static func string(_ description: String? = nil, oneOf allowed: [String]? = nil, minLength: Int? = nil, maxLength: Int? = nil) -> Schema {
        .string(description: description, allowed: allowed, minLength: minLength, maxLength: maxLength)
    }

    public static func integer(_ description: String? = nil, min: Int? = nil, max: Int? = nil) -> Schema {
        .integer(description: description, minimum: min, maximum: max)
    }

    public static func number(_ description: String? = nil, min: Double? = nil, max: Double? = nil) -> Schema {
        .number(description: description, minimum: min, maximum: max)
    }

    public static func boolean(_ description: String? = nil) -> Schema {
        .boolean(description: description)
    }

    public static func array(of items: Schema, _ description: String? = nil, minItems: Int? = nil, maxItems: Int? = nil) -> Schema {
        .array(items: items, description: description, minItems: minItems, maxItems: maxItems)
    }

    public static func object(_ description: String? = nil, _ properties: KeyValuePairs<String, Schema>, required: Set<String> = []) -> Schema {
        .object(properties: Array(properties).map { ($0.key, $0.value) }, required: required, description: description)
    }

    // MARK: Common fields

    public static let limit = integer("Maximum results to return (default 20).", min: 1, max: 100)
    public static let cursor = string("Opaque cursor from a previous response's next_cursor, to fetch the next page.")
    public static let idempotencyKey = string(
        "Optional client-chosen key. Retrying with the same key and arguments returns the original result instead of creating duplicates; a partly finished batch resumes where it stopped.",
        minLength: 1,
        maxLength: 200
    )
    public static let timeZone = string(
        "IANA time zone, such as “America/Los_Angeles”. Interprets date-times without an offset and formats results. Defaults to the Mac's time zone."
    )

    // MARK: JSON

    public var json: JSONValue {
        switch self {
        case let .string(description, allowed, minLength, maxLength):
            return .compact([
                "type": "string",
                "description": description.map(JSONValue.string) ?? .null,
                "enum": allowed.map { .array($0.map(JSONValue.string)) } ?? .null,
                "minLength": minLength.map(JSONValue.int) ?? .null,
                "maxLength": maxLength.map(JSONValue.int) ?? .null,
            ])
        case let .integer(description, minimum, maximum):
            return .compact([
                "type": "integer",
                "description": description.map(JSONValue.string) ?? .null,
                "minimum": minimum.map(JSONValue.int) ?? .null,
                "maximum": maximum.map(JSONValue.int) ?? .null,
            ])
        case let .number(description, minimum, maximum):
            return .compact([
                "type": "number",
                "description": description.map(JSONValue.string) ?? .null,
                "minimum": minimum.map(JSONValue.double) ?? .null,
                "maximum": maximum.map(JSONValue.double) ?? .null,
            ])
        case let .boolean(description):
            return .compact(["type": "boolean", "description": description.map(JSONValue.string) ?? .null])
        case let .array(items, description, minItems, maxItems):
            return .compact([
                "type": "array",
                "items": items.json,
                "description": description.map(JSONValue.string) ?? .null,
                "minItems": minItems.map(JSONValue.int) ?? .null,
                "maxItems": maxItems.map(JSONValue.int) ?? .null,
            ])
        case let .object(properties, required, description):
            var members: [String: JSONValue] = [
                "type": "object",
                "properties": .object(Dictionary(properties.map { ($0.0, $0.1.json) }) { first, _ in first }),
            ]
            if !required.isEmpty { members["required"] = .array(required.sorted().map(JSONValue.string)) }
            if let description { members["description"] = .string(description) }
            return .object(members)
        }
    }

    /// Property names, for object schemas.
    public var propertyNames: [String] {
        if case let .object(properties, _, _) = self { properties.map(\.0) } else { [] }
    }

    // MARK: Validation

    /// Checks `value` against this schema. `path` names the value in error messages.
    /// Unknown object members are rejected so typos in argument names surface immediately.
    public func validate(_ value: JSONValue, path: String) throws(ToolError) {
        switch self {
        case let .string(_, allowed, minLength, maxLength):
            guard let string = value.stringValue else { throw Self.typeError(path, "a string") }
            if let allowed, !allowed.contains(string) {
                throw .invalidArgument("“\(path)” must be one of: \(allowed.joined(separator: ", ")).")
            }
            if let minLength, string.count < minLength {
                throw .invalidArgument(minLength == 1 ? "“\(path)” cannot be empty." : "“\(path)” must be at least \(minLength) characters.")
            }
            if let maxLength, string.count > maxLength {
                throw .invalidArgument("“\(path)” must be at most \(maxLength) characters.")
            }
        case let .integer(_, minimum, maximum):
            guard let number = value.intValue else { throw Self.typeError(path, "an integer") }
            if let minimum, number < minimum { throw .invalidArgument("“\(path)” must be at least \(minimum).") }
            if let maximum, number > maximum { throw .invalidArgument("“\(path)” must be at most \(maximum).") }
        case let .number(_, minimum, maximum):
            guard let number = value.doubleValue, number.isFinite else { throw Self.typeError(path, "a number") }
            if let minimum, number < minimum { throw .invalidArgument("“\(path)” must be at least \(minimum).") }
            if let maximum, number > maximum { throw .invalidArgument("“\(path)” must be at most \(maximum).") }
        case .boolean:
            guard value.boolValue != nil else { throw Self.typeError(path, "true or false") }
        case let .array(items, _, minItems, maxItems):
            guard let elements = value.arrayValue else { throw Self.typeError(path, "an array") }
            if let minItems, elements.count < minItems {
                throw .invalidArgument("“\(path)” must have at least \(minItems) item\(minItems == 1 ? "" : "s").")
            }
            if let maxItems, elements.count > maxItems {
                throw .invalidArgument("“\(path)” can have at most \(maxItems) items.")
            }
            for (index, element) in elements.enumerated() {
                try items.validate(element, path: "\(path)[\(index)]")
            }
        case let .object(properties, required, _):
            guard let members = value.objectValue else { throw Self.typeError(path, "an object") }
            try Self.validateMembers(members, properties: properties, required: required, prefix: "\(path).")
        }
    }

    /// Validates a top-level arguments object. Explicit `null` counts as absent.
    public func validateArguments(_ arguments: [String: JSONValue]) throws(ToolError) {
        guard case let .object(properties, required, _) = self else { return }
        try Self.validateMembers(arguments, properties: properties, required: required, prefix: "")
    }

    private static func validateMembers(
        _ members: [String: JSONValue],
        properties: [(String, Schema)],
        required: Set<String>,
        prefix: String
    ) throws(ToolError) {
        let known = Dictionary(properties) { first, _ in first }
        for key in members.keys.sorted() where known[key] == nil {
            let valid = properties.map(\.0).sorted().joined(separator: ", ")
            throw .invalidArgument(
                "Unknown argument “\(prefix)\(key)”.",
                remedy: valid.isEmpty ? "This tool takes no arguments." : "Valid arguments: \(valid)."
            )
        }
        for key in required.sorted() where members[key] == nil || members[key] == .null {
            throw .invalidArgument("“\(prefix)\(key)” is required.")
        }
        for (key, schema) in properties {
            guard let member = members[key], member != .null else { continue }
            try schema.validate(member, path: "\(prefix)\(key)")
        }
    }

    private static func typeError(_ path: String, _ expected: String) -> ToolError {
        .invalidArgument("“\(path)” must be \(expected).")
    }
}
