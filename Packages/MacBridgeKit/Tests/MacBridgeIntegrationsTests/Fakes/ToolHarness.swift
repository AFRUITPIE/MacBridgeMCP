import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

/// Runs tools through the real `ToolRunner` with in-memory grants, a fixed clock and time zone.
struct ToolHarness {
    let grants: GrantStore
    let runner: ToolRunner

    /// 2026-12-02 (a Wednesday) 10:00 in Los Angeles.
    static let defaultNow = Date(timeIntervalSince1970: 1_796_234_400)
    static let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

    init(tools: [ToolDefinition], grants: Grants, now: Date = defaultNow, timeZone: TimeZone = losAngeles) {
        self.grants = GrantStore(grants: grants)
        runner = ToolRunner(
            registry: ToolRegistry(tools),
            grantStore: self.grants,
            idempotency: IdempotencyStore(),
            environment: ToolEnvironment(now: { now }, timeZone: timeZone)
        )
    }

    func call(_ name: String, _ arguments: JSONValue = [:]) async -> JSONValue {
        await runner.call(name, arguments: arguments)
    }

    /// The structured result; records a test issue if the call failed.
    @discardableResult
    func ok(_ name: String, _ arguments: JSONValue = [:], sourceLocation: SourceLocation = #_sourceLocation) async -> JSONValue {
        let result = await call(name, arguments)
        if result["isError"] == true {
            Issue.record("\(name) failed: \(result["content"]?[0]?["text"]?.stringValue ?? "?")", sourceLocation: sourceLocation)
        }
        return result["structuredContent"] ?? .null
    }

    /// The error JSON (`code`, `message`, …); records a test issue if the call succeeded.
    func failure(_ name: String, _ arguments: JSONValue = [:], sourceLocation: SourceLocation = #_sourceLocation) async -> JSONValue {
        let result = await call(name, arguments)
        guard result["isError"] == true, let text = result["content"]?[0]?["text"]?.stringValue,
            let json = text.split(separator: "\n").last.flatMap({ try? JSONValue(data: Data($0.utf8)) })
        else {
            Issue.record("\(name) unexpectedly succeeded", sourceLocation: sourceLocation)
            return .null
        }
        return json["error"] ?? .null
    }

    /// Just the error code.
    func errorCode(_ name: String, _ arguments: JSONValue = [:], sourceLocation: SourceLocation = #_sourceLocation) async -> String? {
        await failure(name, arguments, sourceLocation: sourceLocation)["code"]?.stringValue
    }
}

extension Date {
    /// Parses an RFC 3339 instant for test fixtures.
    init(_ rfc3339: String) {
        self = try! Date(rfc3339, strategy: .iso8601)
    }
}

final class Counter: Sendable {
    private let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}
