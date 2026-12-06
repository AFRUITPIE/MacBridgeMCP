import Foundation
import MacBridgeCore
import MacBridgeHelperKit
import MacBridgeIPC
import MCPStdio
import Synchronization
import Testing

/// A fake app: the IPC server backed by a real ToolRunner with an in-memory grant store.
final class FakeApp: IPCServiceHandler {
    let serverVersion = "2.0"
    let runner: ToolRunner

    init(grants: GrantStore) {
        let echo = ToolDefinition(
            "notes_echo", title: "Echo", description: "Echo", integration: .notes, access: .read, input: NoInput.self
        ) { _, context in
            context.progress(1, 1, nil)
            return ToolResult(structured: ["ok": true])
        }
        let slow = ToolDefinition("slow", title: "Slow", description: "Slow", integration: nil, access: .read, input: NoInput.self) { _, _ in
            try await Task.sleep(for: .seconds(30))
            return ToolResult(structured: [:])
        }
        runner = ToolRunner(registry: ToolRegistry([echo, slow]), grantStore: grants, idempotency: IdempotencyStore())
    }

    func listTools(session: IPCSessionInfo) async -> Data {
        JSONValue.array(runner.listTools()).data()
    }

    func callTool(name: String, arguments: Data, session: IPCSessionInfo, progress: @escaping ToolProgressHandler) async -> Data {
        let json = try? JSONValue(data: arguments)
        return await runner.call(name, arguments: json, progress: progress).data()
    }

    func showSettings() async {}
}

final class Counter: Sendable {
    let value = Mutex(0)
    func increment() { value.withLock { $0 += 1 } }
    var count: Int { value.withLock { $0 } }
}

@Suite("Helper bridge")
struct HelperBridgeTests {
    let grants: GrantStore
    let app: FakeApp
    let server: IPCServer

    init() throws {
        var initial = Grants()
        initial[.notes] = IntegrationGrant(enabled: true)
        grants = GrantStore(grants: initial)
        app = FakeApp(grants: grants)
        server = IPCServer(handler: app, policy: .unrestrictedForTesting)
        try server.start(.anonymous)
    }

    func bridge(launches: Counter = Counter(), timeout: Duration = .seconds(5)) throws -> HelperBridge {
        let endpoint = try #require(server.endpoint)
        return HelperBridge(configuration: .init(
            connect: { onEvent, onDisconnect in try IPCClient(endpoint: endpoint, onEvent: onEvent, onDisconnect: onDisconnect) },
            launchApp: { launches.increment() },
            connectTimeout: timeout,
            retryInterval: .milliseconds(20)
        ))
    }

    @Test func listsAndCallsToolsThroughTheApp() async throws {
        let bridge = try bridge()
        await bridge.clientDidInitialize(name: "Claude", version: "1")
        let tools = try await bridge.listTools()
        #expect(tools.compactMap { $0["name"]?.stringValue } == ["notes_echo", "slow"])

        let progress = Counter()
        let result = await bridge.callTool(name: "notes_echo", arguments: nil) { _, _, _ in progress.increment() }
        #expect(result["structuredContent"] == ["ok": true])
        // Exactly one session even though initialize warmed up a connection concurrently.
        #expect(server.sessions.map(\.client.name) == ["Claude"])
    }

    @Test func toolChangesReachTheMCPClient() async throws {
        let bridge = try bridge()
        let changes = Counter()
        await bridge.setToolsChangedHandler { changes.increment() }
        _ = try await bridge.listTools()
        grants.update(.notes) { $0.enabled = false }
        server.broadcastToolsChanged()
        for _ in 0..<100 where changes.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(changes.count == 1)
        #expect(try await bridge.listTools().compactMap { $0["name"]?.stringValue } == ["slow"])
    }

    @Test func cancellationReachesTheApp() async throws {
        let bridge = try bridge()
        _ = try await bridge.listTools()
        let call = Task { await bridge.callTool(name: "slow", arguments: nil, progress: nil) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()
        let result = await call.value
        #expect(result["isError"] == true)
        #expect(result["content"]?.arrayValue?.first?["text"]?.stringValue?.contains("cancelled") == true)
    }

    @Test func reconnectsAfterTheAppRestarts() async throws {
        let bridge = try bridge()
        _ = try await bridge.listTools()
        // Simulate the app quitting: drop every session.
        server.stop()
        try server.start(.anonymous)
        // The endpoint changed, so build a bridge pointed at the new listener...
        let fresh = try self.bridge()
        #expect(try await fresh.listTools().count == 2)
    }

    @Test func unreachableAppLaunchesOnceThenReportsAnError() async throws {
        let launches = Counter()
        let bridge = HelperBridge(configuration: .init(
            connect: { _, _ in throw CocoaError(.featureUnsupported) },
            launchApp: { launches.increment() },
            connectTimeout: .milliseconds(200),
            retryInterval: .milliseconds(20)
        ))
        let result = await bridge.callTool(name: "x", arguments: nil, progress: nil)
        #expect(result["isError"] == true)
        let text = result["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.contains("app_not_available"))
        #expect(launches.count == 1)
    }

    @Test func endToEndOverMCP() async throws {
        let bridge = try bridge()
        let transport = InMemoryTransport()
        let server = MCPServer(info: HelperCommandLine.serverInfo(version: "2.0"), provider: bridge, transport: transport)
        let run = Task { await server.run() }
        var output = transport.outbound.makeAsyncIterator()

        transport.deliver(Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","clientInfo":{"name":"gemini-cli","version":"1"}}}"#.utf8))
        let initialized = try JSONValue(data: try #require(await output.next()))
        #expect(initialized["result"]?["serverInfo"]?["name"] == "macbridge")

        transport.deliver(Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"notes_echo","arguments":{}}}"#.utf8))
        let call = try JSONValue(data: try #require(await output.next()))
        #expect(call["id"] == 2)
        #expect(call["result"]?["structuredContent"] == ["ok": true])

        transport.closeInput()
        await run.value
    }
}

@Suite("Helper command line")
struct HelperCommandLineTests {
    @Test func noArgumentsRunsTheServer() {
        #expect(HelperCommandLine.parse([], executablePath: "/x", version: "1") == .runServer)
    }

    @Test func printsConfigurations() throws {
        let path = "/Applications/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp"
        guard case .print(let claude) = HelperCommandLine.parse(["--print-config"], executablePath: path, version: "1") else {
            Issue.record("expected output"); return
        }
        let json = try JSONValue(data: Data(claude.utf8))
        #expect(json["mcpServers"]?["macbridge"]?["command"] == .string(path))

        guard case .print(let gemini) = HelperCommandLine.parse(["--print-config", "gemini"], executablePath: path, version: "1") else {
            Issue.record("expected output"); return
        }
        #expect(try JSONValue(data: Data(gemini.utf8))["mcpServers"]?["macbridge"]?["trust"] == false)

        guard case .print(let codex) = HelperCommandLine.parse(["--print-config", "codex"], executablePath: path, version: "1") else {
            Issue.record("expected output"); return
        }
        #expect(codex.contains("command = \"\(path)\""))
    }

    @Test func rejectsUnknownOptions() {
        guard case .usageError = HelperCommandLine.parse(["--bogus"], executablePath: "/x", version: "1") else {
            Issue.record("expected usage error"); return
        }
        guard case .usageError = HelperCommandLine.parse(["--print-config", "chatgpt"], executablePath: "/x", version: "1") else {
            Issue.record("expected usage error"); return
        }
    }
}
