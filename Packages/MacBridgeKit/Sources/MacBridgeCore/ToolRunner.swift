import Foundation
import os

/// The full, fixed set of tools. Which ones are advertised depends on the grants.
public struct ToolRegistry: Sendable {
    public let tools: [ToolDefinition]
    private let byName: [String: ToolDefinition]

    public init(_ tools: [ToolDefinition]) {
        var byName: [String: ToolDefinition] = [:]
        for tool in tools {
            precondition(byName[tool.name] == nil, "Duplicate tool name \(tool.name)")
            byName[tool.name] = tool
        }
        self.tools = tools
        self.byName = byName
    }

    public func tool(named name: String) -> ToolDefinition? {
        byName[name]
    }

    /// Tools the current grants allow, in registration order.
    public func available(under grants: Grants) -> [ToolDefinition] {
        tools.filter { tool in
            guard let integration = tool.integration else { return true }
            return grants[integration].allows(tool.access)
        }
    }
}

/// Runs tool calls: checks grants, validates arguments, and formats MCP results.
public final class ToolRunner: Sendable {
    public let registry: ToolRegistry
    public let grantStore: GrantStore
    public let idempotency: IdempotencyStore
    public let environment: ToolEnvironment

    public init(
        registry: ToolRegistry,
        grantStore: GrantStore,
        idempotency: IdempotencyStore,
        environment: ToolEnvironment = ToolEnvironment()
    ) {
        self.registry = registry
        self.grantStore = grantStore
        self.idempotency = idempotency
        self.environment = environment
    }

    /// MCP `Tool` objects for `tools/list`.
    public func listTools() -> [JSONValue] {
        registry.available(under: grantStore.grants).map(\.mcpJSON)
    }

    /// Runs a tool and returns an MCP `CallToolResult`. Never throws: every failure
    /// becomes a result with `isError: true` that tells the assistant what to do.
    public func call(_ name: String, arguments: JSONValue?, progress: @escaping ToolProgressHandler = { _, _, _ in }) async -> JSONValue {
        do {
            guard let tool = registry.tool(named: name) else {
                throw ToolError(.unknownTool, "Unknown tool “\(name)”.", remedy: "Call tools/list for the tools available now.")
            }
            let grants = grantStore.grants
            if let integration = tool.integration {
                // Re-checked on every call, so a tool that was listed earlier can't
                // be used after the user turns access off.
                let context = ToolContext(toolName: name, grants: grants)
                try context.require(integration, tool.access)
            }
            let argumentObject: [String: JSONValue]
            switch arguments {
            case nil, .null?: argumentObject = [:]
            case .object(let object)?: argumentObject = object
            default: throw ToolError.invalidArgument("Arguments must be a JSON object.")
            }
            let context = ToolContext(
                toolName: name,
                arguments: argumentObject,
                grants: grants,
                environment: environment,
                idempotency: idempotency,
                progress: progress,
                grantStore: grantStore
            )
            let result = try await tool.run(argumentObject, context)
            try Task.checkCancellation()
            return Self.success(result)
        } catch let error as ToolError {
            return Self.failure(error)
        } catch is CancellationError {
            return Self.failure(.cancelled)
        } catch {
            Log.tools.error("Tool \(name, privacy: .public) failed with \(String(describing: type(of: error)), privacy: .public)")
            return Self.failure(ToolError(.internalError, "The operation failed: \(error.localizedDescription)"))
        }
    }

    // MARK: Result formatting

    /// Text content repeats the structured result so clients that ignore
    /// `structuredContent` still see everything.
    static func success(_ result: ToolResult) -> JSONValue {
        let json = result.structured.jsonString
        let text = result.summary.map { "\($0)\n\(json)" } ?? json
        var content: [JSONValue] = [["type": "text", "text": .string(text)]]
        for image in result.images {
            content.append([
                "type": "image",
                "data": .string(image.data.base64EncodedString()),
                "mimeType": .string(image.mimeType),
            ])
        }
        return [
            "content": .array(content),
            "structuredContent": result.structured,
            "isError": false,
        ]
    }

    static func failure(_ error: ToolError) -> JSONValue {
        // No structuredContent on errors, because it wouldn't match the tool's result shape.
        let remedy = error.remedy.map { "\nNext step: \($0)" } ?? ""
        let text = "Error (\(error.code.rawValue)): \(error.message)\(remedy)\n" + JSONValue.object(["error": error.json]).jsonString
        return [
            "content": [["type": "text", "text": .string(text)]],
            "isError": true,
        ]
    }
}
