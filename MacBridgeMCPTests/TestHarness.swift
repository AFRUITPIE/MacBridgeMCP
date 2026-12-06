import Foundation
import Testing
@testable import MacBridgeMCP

struct ToolCallOutcome: Sendable {
    let isError: Bool
    let structured: JSONValue?
    let text: String
    let content: [JSONValue]
    let errorCode: String?
    let errorMessage: String?
}

enum TestHarness {
    static func makeContext(
        grants: Grants = Grants(),
        now: @escaping @Sendable () -> Date = { Date(timeIntervalSince1970: 1_796_000_000) }
    ) -> ToolContext {
        ToolContext(
            sessionID: UUID(),
            clientName: "TestClient",
            grantStore: GrantStore(initial: grants, defaults: nil),
            idempotencyStore: IdempotencyStore(fileURL: nil, now: now),
            now: now
        )
    }

    static func call(
        provider: any IntegrationProvider,
        tool name: String,
        args: [String: JSONValue] = [:],
        context: ToolContext
    ) async throws -> ToolCallOutcome {
        let registry = ToolRegistry(grantStore: context.grantStore)
        registry.register(provider.tools)
        return try await call(registry: registry, tool: name, args: args, context: context)
    }

    static func call(
        registry: ToolRegistry,
        tool name: String,
        args: [String: JSONValue] = [:],
        context: ToolContext
    ) async throws -> ToolCallOutcome {
        let argData = JSONValue.object(args).encoded()
        let raw = await registry.call(name: name, arguments: argData, context: context)
        let envelope = try JSONValue.decode(raw)
        let isError = envelope["isError"]?.boolValue ?? false
        let content = envelope["content"]?.arrayValue ?? []
        let text = content.first?["text"]?.stringValue ?? ""
        let structured = envelope["structuredContent"]

        var errorCode: String?
        var errorMessage: String?
        if isError, let lastLine = text.split(separator: "\n").last,
           let errObj = try? JSONValue.decode(Data(lastLine.utf8))["error"] {
            errorCode = errObj["code"]?.stringValue
            errorMessage = errObj["message"]?.stringValue
        }

        return ToolCallOutcome(
            isError: isError,
            structured: structured,
            text: text,
            content: content,
            errorCode: errorCode,
            errorMessage: errorMessage
        )
    }
}
