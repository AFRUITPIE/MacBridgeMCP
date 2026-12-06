import Foundation

/// Small JSON Schema builder. Schemas stay within the subset both Claude Desktop
/// and Gemini CLI accept: type, properties, required, items, enum, description,
/// minimum/maximum. No oneOf/anyOf/$ref.
enum Schema {
    static func object(_ properties: [String: JSONValue], required: [String] = [], description: String? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { o["required"] = .strings(required) }
        if let description { o["description"] = .string(description) }
        return .object(o)
    }

    static func string(_ description: String, enum values: [String]? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "string", "description": .string(description)]
        if let values { o["enum"] = .strings(values) }
        return .object(o)
    }

    static func integer(_ description: String, min: Int? = nil, max: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "integer", "description": .string(description)]
        if let min { o["minimum"] = .int(min) }
        if let max { o["maximum"] = .int(max) }
        return .object(o)
    }

    static func number(_ description: String) -> JSONValue {
        ["type": "number", "description": .string(description)]
    }

    static func boolean(_ description: String) -> JSONValue {
        ["type": "boolean", "description": .string(description)]
    }

    static func array(_ items: JSONValue, _ description: String, minItems: Int? = nil, maxItems: Int? = nil) -> JSONValue {
        var o: [String: JSONValue] = ["type": "array", "items": items, "description": .string(description)]
        if let minItems { o["minItems"] = .int(minItems) }
        if let maxItems { o["maxItems"] = .int(maxItems) }
        return .object(o)
    }

    static func stringArray(_ description: String, maxItems: Int? = nil) -> JSONValue {
        array(["type": "string"], description, maxItems: maxItems)
    }

    // MARK: Common fields

    static let limit = integer("Maximum results to return (default 20).", min: 1, max: 100)
    static let cursor = string("Opaque cursor from a previous response's next_cursor, to fetch the next page.")
    static let idempotencyKey = string("Optional client-chosen key (1–200 chars). Retrying with the same key and arguments returns the original outcome instead of creating duplicates; partially completed batches resume where they stopped.")
    static let timeZone = string("IANA time zone, e.g. “America/Los_Angeles”. Used to interpret date-times without an offset and to format results. Defaults to the Mac's time zone.")

    // MARK: Output schemas (kept permissive: object + documented properties)

    static func output(_ properties: [String: JSONValue], required: [String] = []) -> JSONValue {
        object(properties, required: required)
    }

    static func listOutput(_ key: String, item: JSONValue, paged: Bool = true) -> JSONValue {
        var props: [String: JSONValue] = [key: ["type": "array", "items": item]]
        if paged { props["next_cursor"] = ["type": "string", "description": "Present when more results are available."] }
        return output(props, required: [key])
    }

    static let anyObject: JSONValue = ["type": "object"]
}
