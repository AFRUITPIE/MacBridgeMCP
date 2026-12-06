public import Foundation

/// A tool's arguments, decoded from the JSON the assistant sent.
///
/// `schema` is the single declaration of names, types and limits: it is advertised
/// to clients and enforced before decoding. `CodingKeys` must list exactly the
/// schema's properties (a test checks every tool), so the two cannot drift.
public protocol ToolInput: Decodable, Sendable {
    associatedtype CodingKeys: CodingKey & CaseIterable
    static var schema: Schema { get }
}

/// For tools that take no arguments.
public struct NoInput: ToolInput {
    public enum CodingKeys: CodingKey, CaseIterable {}
    public static let schema = Schema.object(nil, [:])
    public init() {}
}

/// An update to an optional field: leave it, clear it (`null`), or set it.
///
/// Decoding distinguishes a missing key from an explicit `null`, which plain
/// `Optional` cannot.
public enum Patch<Value: Sendable>: Sendable {
    case unchanged
    case clear
    case set(Value)

    public var isUnchanged: Bool {
        if case .unchanged = self { true } else { false }
    }

    /// The new value: `nil` when cleared, `fallback` when unchanged.
    public func resolved(_ fallback: Value?) -> Value? {
        switch self {
        case .unchanged: fallback
        case .clear: nil
        case .set(let value): value
        }
    }
}

extension Patch: Decodable where Value: Decodable {
    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = container.decodeNil() ? .clear : .set(try container.decode(Value.self))
    }
}

extension Patch: Equatable where Value: Equatable {}

extension KeyedDecodingContainer {
    /// Synthesized `Decodable` conformances pick this overload for `Patch` properties.
    public func decode<Value: Decodable>(_ type: Patch<Value>.Type, forKey key: Key) throws -> Patch<Value> {
        guard contains(key) else { return .unchanged }
        if try decodeNil(forKey: key) { return .clear }
        return .set(try decode(Value.self, forKey: key))
    }
}

/// An image returned alongside a tool's structured result.
public struct ToolImage: Sendable, Equatable {
    public var data: Data
    public var mimeType: String

    public init(data: Data, mimeType: String) {
        self.data = data
        self.mimeType = mimeType
    }
}

/// What a tool returns: structured JSON, an optional one-line summary, and images.
public struct ToolResult: Sendable {
    public var structured: JSONValue
    public var summary: String?
    public var images: [ToolImage]

    public init(structured: JSONValue, summary: String? = nil, images: [ToolImage] = []) {
        self.structured = structured
        self.summary = summary
        self.images = images
    }

    /// Encodes `output` as the structured result.
    public init(_ output: some Encodable, summary: String? = nil, images: [ToolImage] = []) throws {
        try self.init(structured: JSONValue(encoding: output), summary: summary, images: images)
    }
}

/// MCP tool annotations. Read-only and destructive hints derive from ``Access``.
public struct ToolHints: Sendable, Equatable {
    public var idempotent: Bool
    public var openWorld: Bool
    public var destructive: Bool

    public init(idempotent: Bool = false, openWorld: Bool = false, destructive: Bool = false) {
        self.idempotent = idempotent
        self.openWorld = openWorld
        self.destructive = destructive
    }
}

/// One MCP tool: its metadata and a type-erased handler.
public struct ToolDefinition: Sendable, Identifiable {
    public let name: String
    public let title: String
    public let description: String
    /// `nil` for tools that are always available, such as `macbridge_status`.
    public let integration: Integration?
    public let access: Access
    public let hints: ToolHints
    public let schema: Schema
    /// The input type's coding keys, for the schema/decoder consistency check.
    public let codingKeys: [String]
    let run: @Sendable ([String: JSONValue], ToolContext) async throws -> ToolResult

    public var id: String { name }

    public init<Input: ToolInput>(
        _ name: String,
        title: String,
        description: String,
        integration: Integration?,
        access: Access,
        hints: ToolHints = ToolHints(),
        input: Input.Type,
        handler: @escaping @Sendable (Input, ToolContext) async throws -> ToolResult
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.integration = integration
        self.access = access
        self.hints = hints
        self.schema = Input.schema
        self.codingKeys = Input.CodingKeys.allCases.map(\.stringValue)
        self.run = { arguments, context in
            try Input.schema.validateArguments(arguments)
            let input: Input
            do {
                // Explicit nulls mean "absent" for validation, but Patch fields need them, so keep them.
                input = try JSONValue.object(arguments).decode(as: Input.self)
            } catch let error as ToolError {
                throw error
            } catch let error as DecodingError {
                throw ToolError.invalidArgument(ArgumentDecodingMessage.describe(error))
            }
            return try await handler(input, context)
        }
    }

    /// The MCP `Tool` object advertised in `tools/list`.
    public var mcpJSON: JSONValue {
        [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": schema.json,
            "annotations": [
                "title": .string(title),
                "readOnlyHint": .bool(access == .read),
                "destructiveHint": .bool(access == .delete || hints.destructive),
                "idempotentHint": .bool(access == .read || hints.idempotent),
                "openWorldHint": .bool(hints.openWorld),
            ],
        ]
    }
}

enum ArgumentDecodingMessage {
    static func describe(_ error: DecodingError) -> String {
        switch error {
        case .keyNotFound(let key, let context):
            return "“\(path(context.codingPath + [key]))” is required."
        case .valueNotFound(_, let context):
            return "“\(path(context.codingPath))” is required."
        case .typeMismatch(let type, let context):
            return "“\(path(context.codingPath))” has the wrong type (expected \(type))."
        case .dataCorrupted(let context):
            let location = context.codingPath.isEmpty ? "" : "“\(path(context.codingPath))”: "
            return location + context.debugDescription
        @unknown default:
            return "The arguments could not be read."
        }
    }

    private static func path(_ keys: [any CodingKey]) -> String {
        keys.map { key in key.intValue.map { "[\($0)]" } ?? key.stringValue }
            .joined(separator: ".")
            .replacingOccurrences(of: ".[", with: "[")
    }
}
