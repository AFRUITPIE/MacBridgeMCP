import Foundation
import os

/// The result a handler produces: structured content plus an optional one-line summary.
struct ToolOutput: Sendable {
    var structured: JSONValue
    var summary: String?
    /// Extra MCP content blocks (for example, photo images).
    var extraContent: [JSONValue] = []

    init(_ structured: JSONValue, summary: String? = nil, extraContent: [JSONValue] = []) {
        self.structured = structured
        self.summary = summary
        self.extraContent = extraContent
    }
}

struct ToolContext: Sendable {
    let sessionID: UUID
    let clientName: String
    let grantStore: GrantStore
    let idempotencyStore: IdempotencyStore
    let now: @Sendable () -> Date
    /// Reports progress for long operations (forwarded as MCP progress notifications).
    var progress: @Sendable (Int, Int, String?) -> Void

    init(
        sessionID: UUID = UUID(),
        clientName: String = "MCP client",
        grantStore: GrantStore = .shared,
        idempotencyStore: IdempotencyStore = .shared,
        now: @escaping @Sendable () -> Date = Date.init,
        progress: @escaping @Sendable (Int, Int, String?) -> Void = { _, _, _ in }
    ) {
        self.sessionID = sessionID
        self.clientName = clientName
        self.grantStore = grantStore
        self.idempotencyStore = idempotencyStore
        self.now = now
        self.progress = progress
    }

    /// Re-checks the live grant. Called by every handler before touching data.
    func require(_ integration: Integration, _ access: Access) throws -> IntegrationGrant {
        let grant = grantStore.grant(integration)
        guard grant.enabled else {
            throw ToolError(
                .integrationDisabled,
                "\(integration.displayName) is turned off in MacBridgeMCP.",
                remedy: "Ask the user to enable \(integration.displayName) in MacBridgeMCP Settings."
            )
        }
        if access != .read, !grant.writesEnabled {
            throw ToolError.readOnly(integration.displayName, integration: integration)
        }
        if access == .delete, !grant.canDelete {
            throw ToolError(
                .readOnly,
                "Deleting is not allowed for \(integration.displayName).",
                remedy: "Ask the user to turn on the deletion switch in MacBridgeMCP Settings › \(integration.displayName)."
            )
        }
        return grant
    }
}

typealias ToolHandler = @Sendable (Args, ToolContext) async throws -> ToolOutput

struct ToolSpec: Sendable {
    let name: String
    let integration: Integration?
    let access: Access
    let title: String
    let description: String
    let input: JSONValue
    let output: JSONValue?
    var destructive = false
    var idempotent = false
    var openWorld = false
    let handler: ToolHandler

    var mcpJSON: JSONValue {
        var object: [String: JSONValue] = [
            "name": .string(name),
            "title": .string(title),
            "description": .string(description),
            "inputSchema": input,
            "annotations": .object([
                "title": .string(title),
                "readOnlyHint": .bool(access == .read),
                "destructiveHint": .bool(destructive || access == .delete),
                "idempotentHint": .bool(idempotent || access == .read),
                "openWorldHint": .bool(openWorld),
            ]),
        ]
        if let output {
            object["outputSchema"] = output
        }
        return .object(object)
    }
}

/// Holds every tool and decides which are advertised under the current grants.
final class ToolRegistry: Sendable {
    static let shared = ToolRegistry()

    private struct State {
        var specs: [String: ToolSpec] = [:]
        var order: [String] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let grantStore: GrantStore

    init(grantStore: GrantStore = .shared) {
        self.grantStore = grantStore
    }

    func register(_ list: [ToolSpec]) {
        state.withLock { state in
            for spec in list where state.specs[spec.name] == nil {
                state.specs[spec.name] = spec
                state.order.append(spec.name)
            }
        }
    }

    func isAvailable(_ spec: ToolSpec, grants: Grants) -> Bool {
        guard let integration = spec.integration else { return true }
        let grant = grants[integration]
        switch spec.access {
        case .read: return grant.canRead
        case .write: return grant.canWrite
        case .delete: return grant.canDelete
        }
    }

    func availableTools(grants: Grants? = nil) -> [ToolSpec] {
        let activeGrants = grants ?? grantStore.snapshot()
        return state.withLock { state in
            state.order.compactMap { state.specs[$0] }.filter { isAvailable($0, grants: activeGrants) }
        }
    }

    func allToolsJSON() -> Data {
        let all = state.withLock { state in
            state.order.compactMap { state.specs[$0]?.mcpJSON }
        }
        return JSONValue.array(all).encoded()
    }

    func listToolsJSON(grants: Grants? = nil) -> Data {
        JSONValue.array(availableTools(grants: grants).map(\.mcpJSON)).encoded()
    }

    /// Runs a tool and always returns an MCP CallToolResult.
    func call(name: String, arguments: Data, context: ToolContext) async -> Data {
        do {
            let spec = state.withLock { $0.specs[name] }
            guard let spec else {
                throw ToolError(
                    .unknownTool,
                    "Unknown tool “\(name)”.",
                    remedy: "Call tools/list for the tools currently available."
                )
            }
            if let integration = spec.integration {
                _ = try context.require(integration, spec.access)
            }
            let argValue: JSONValue
            if arguments.isEmpty {
                argValue = .object([:])
            } else {
                argValue = (try? JSONValue.decode(arguments)) ?? .null
            }
            guard let argObject = argValue.objectValue else {
                throw ToolError.invalid("Arguments must be a JSON object.")
            }
            if let required = spec.input["required"]?.arrayValue?.compactMap(\.stringValue) {
                for key in required {
                    guard let value = argObject[key], !value.isNull else {
                        throw ToolError.invalid("“\(key)” is required.")
                    }
                }
            }
            let output = try await spec.handler(Args(argObject), context)
            return Self.success(output)
        } catch let error as ToolError {
            return Self.failure(error)
        } catch is CancellationError {
            return Self.failure(ToolError(.cancelled, "The call was cancelled."))
        } catch {
            Log.error("Tool \(name) failed: \(type(of: error))")
            return Self.failure(ToolError(.internal, "The operation failed: \(error.localizedDescription)"))
        }
    }

    static func success(_ out: ToolOutput) -> Data {
        var text = out.structured.compactString
        if let summary = out.summary {
            text = summary + "\n" + text
        }
        let content: [JSONValue] = [["type": "text", "text": .string(text)]] + out.extraContent
        return JSONValue.object([
            "content": .array(content),
            "structuredContent": out.structured,
            "isError": false,
        ]).encoded()
    }

    static func failure(_ error: ToolError) -> Data {
        // No structuredContent on errors: it would not match the tool's outputSchema.
        let remedy = error.remedy.map { "\nNext step: \($0)" } ?? ""
        let text = "Error (\(error.code.rawValue)): \(error.message)\(remedy)\n"
            + JSONValue.object(["error": error.json]).compactString
        return JSONValue.object([
            "content": [["type": "text", "text": .string(text)]],
            "isError": true,
        ]).encoded()
    }
}

/// Unified diagnostics without personal data. Messages must not include user content.
enum Log {
    private static let logger = Logger(subsystem: MacBridgeIPC.appBundleIdentifier, category: "MacBridge")

    static func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }
}
