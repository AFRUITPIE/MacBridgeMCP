import Foundation
import MacBridgeCore
import MCPStdio
import Synchronization
import Testing

final class FakeProvider: MCPToolProvider {
    let clients = Mutex<[String]>([])
    let cancelled = Mutex(false)

    func clientDidInitialize(name: String, version: String) async {
        clients.withLock { $0.append("\(name) \(version)") }
    }

    func listTools() async throws(MCPError) -> [JSONValue] {
        [["name": "echo"]]
    }

    func callTool(name: String, arguments: JSONValue?, progress: ToolProgressHandler?) async -> JSONValue {
        switch name {
        case "progress":
            progress?(1, 3, "one")
            progress?(1, 3, "duplicate is dropped")
            progress?(3, 3, nil)
            return ["content": [], "isError": false]
        case "slow":
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancelled.withLock { $0 = true }
            }
            return ["content": [], "isError": true]
        default:
            return ["content": [["type": "text", "text": .string(name)]], "isError": false, "echo": arguments ?? .null]
        }
    }
}

/// Drives a server over an in-memory transport.
struct Harness {
    let transport = InMemoryTransport()
    let provider = FakeProvider()
    let server: MCPServer
    var output: AsyncStream<Data>.Iterator
    let runTask: Task<Void, Never>

    init() {
        server = MCPServer(
            info: MCPServerInfo(name: "macbridge", title: "MacBridge", version: "2.0", instructions: "Be nice."),
            provider: provider,
            transport: transport
        )
        output = transport.outbound.makeAsyncIterator()
        let server = self.server
        runTask = Task { await server.run() }
    }

    func send(_ json: String) {
        transport.deliver(Data(json.utf8))
    }

    mutating func next() async throws -> JSONValue {
        let data = try #require(await output.next())
        return try JSONValue(data: data)
    }
}

@Suite("MCP stdio server")
struct MCPServerTests {
    @Test func initializeNegotiatesVersionAndReportsCapabilities() async throws {
        var harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{"experimental":{"x":{"nested":true}}},"clientInfo":{"name":"claude-ai","version":"0.1"}}}"#)
        let response = try await harness.next()
        #expect(response["id"] == 1)
        #expect(response["result"]?["protocolVersion"] == "2025-06-18")
        #expect(response["result"]?["capabilities"]?["tools"]?["listChanged"] == true)
        #expect(response["result"]?["serverInfo"]?["name"] == "macbridge")
        #expect(response["result"]?["instructions"] == "Be nice.")
        #expect(harness.provider.clients.withLock { $0 } == ["claude-ai 0.1"])
    }

    @Test func unknownProtocolVersionGetsTheNewestSupported() async throws {
        var harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":"a","method":"initialize","params":{"protocolVersion":"1999-01-01"}}"#)
        let response = try await harness.next()
        #expect(response["id"] == "a")
        #expect(response["result"]?["protocolVersion"] == .string(MCPServer.supportedProtocolVersions[0]))
    }

    @Test func listAndCallTools() async throws {
        var harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        #expect(try await harness.next()["result"] == ["tools": [["name": "echo"]]])
        harness.send(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hello","arguments":{"a":1}}}"#)
        let call = try await harness.next()
        #expect(call["id"] == 2)
        #expect(call["result"]?["echo"] == ["a": 1])
    }

    @Test func progressIsMonotonicAndPrecedesTheResult() async throws {
        var harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"progress","_meta":{"progressToken":"tok"}}}"#)
        var messages: [JSONValue] = []
        while true {
            let message = try await harness.next()
            messages.append(message)
            if message["id"] == 7 { break }
        }
        let progress = messages.filter { $0["method"] == "notifications/progress" }.compactMap { $0["params"]?["progress"]?.intValue }
        #expect(progress.count >= 1)
        #expect(progress == progress.sorted() && Set(progress).count == progress.count)
        #expect(progress.last == 3)
        #expect(messages.last?["id"] == 7)
        #expect(messages.first(where: { $0["method"] == "notifications/progress" })?["params"]?["progressToken"] == "tok")
    }

    @Test func cancelledRequestsGetNoResponse() async throws {
        var harness = Harness()
        harness.send(#"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"slow"}}"#)
        try await Task.sleep(for: .milliseconds(50))
        harness.send(#"{"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":9}}"#)
        try await Task.sleep(for: .milliseconds(100))
        #expect(harness.provider.cancelled.withLock { $0 })
        harness.send(#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#)
        let next = try await harness.next()
        #expect(next["id"] == 10, "The cancelled request must not be answered")
    }

    @Test func protocolErrors() async throws {
        var harness = Harness()
        harness.send("{not json")
        #expect(try await harness.next()["error"]?["code"] == -32700)
        harness.send(#"[{"jsonrpc":"2.0","id":1,"method":"ping"}]"#)
        #expect(try await harness.next()["error"]?["code"] == -32600)
        harness.send(#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#)
        let unknown = try await harness.next()
        #expect(unknown["id"] == 3)
        #expect(unknown["error"]?["code"] == -32601)
        harness.send(#"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{}}"#)
        #expect(try await harness.next()["error"]?["code"] == -32602)
    }

    @Test func toolsChangedOnlyAfterInitialize() async throws {
        var harness = Harness()
        await harness.server.notifyToolsChanged()
        harness.send(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        _ = try await harness.next()
        await harness.server.notifyToolsChanged()
        #expect(try await harness.next()["method"] == "notifications/tools/list_changed")
    }

    @Test func runReturnsWhenInputCloses() async {
        let harness = Harness()
        harness.transport.closeInput()
        await harness.runTask.value
    }
}
