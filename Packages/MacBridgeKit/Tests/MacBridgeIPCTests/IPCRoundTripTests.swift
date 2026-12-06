import Foundation
import MacBridgeCore
import MacBridgeIPC
import Synchronization
import Testing

/// A scripted service. Calls to "slow" wait until cancelled.
final class FakeHandler: IPCServiceHandler {
    let serverVersion = "9.9"
    let settingsShown = Mutex(0)
    let cancelledCalls = Mutex(0)

    func listTools(session: IPCSessionInfo) async -> Data {
        Data(#"[{"name":"echo"}]"#.utf8)
    }

    func callTool(name: String, arguments: Data, session: IPCSessionInfo, progress: @escaping ToolProgressHandler) async -> Data {
        if name == "slow" {
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                cancelledCalls.withLock { $0 += 1 }
                return Data(#"{"cancelled":true}"#.utf8)
            }
        }
        progress(1, 2, "half")
        progress(2, 2, nil)
        return Data(#"{"name":"\#(name)","client":"\#(session.client.name)","args":\#(String(decoding: arguments, as: UTF8.self))}"#.utf8)
    }

    func showSettings() async {
        settingsShown.withLock { $0 += 1 }
    }
}

final class EventLog: Sendable {
    let events = Mutex<[IPCEvent]>([])
    func append(_ event: IPCEvent) { events.withLock { $0.append(event) } }
}

final class Flag: Sendable {
    let value = Mutex(false)
    func set() { value.withLock { $0 = true } }
    var isSet: Bool { value.withLock { $0 } }
}

private func waitUntil(_ condition: @Sendable () -> Bool) async throws {
    for _ in 0..<200 where !condition() {
        try await Task.sleep(for: .milliseconds(10))
    }
}

@Suite("IPC over an anonymous XPC listener")
struct IPCRoundTripTests {
    let handler = FakeHandler()
    let server: IPCServer

    init() throws {
        server = IPCServer(handler: handler, policy: .unrestrictedForTesting)
        try server.start(.anonymous)
    }

    private func connect(_ log: EventLog = EventLog(), disconnected: Flag? = nil) throws -> IPCClient {
        let endpoint = try #require(server.endpoint)
        return try IPCClient(endpoint: endpoint, onEvent: log.append) {
            disconnected?.set()
        }
    }

    @Test func requiresOpenSessionFirst() async throws {
        let client = try connect()
        let response = try await client.send(.listTools)
        #expect(response == .failure(IPCFailure(.sessionNotOpen, "Open a session first.")))
    }

    @Test func rejectsMismatchedWireVersion() async throws {
        let client = try connect()
        let response = try await client.send(.openSession(ClientInfo(name: "x", version: "1", wireVersion: 1)))
        guard case .failure(let failure) = response else { Issue.record("expected failure"); return }
        #expect(failure.code == .versionMismatch)
    }

    @Test func fullRoundTripWithProgress() async throws {
        let log = EventLog()
        let client = try connect(log)
        #expect(try await client.send(.openSession(ClientInfo(name: "Claude", version: "1"))) == .sessionOpened(serverVersion: "9.9"))
        #expect(try await client.send(.listTools) == .tools(Data(#"[{"name":"echo"}]"#.utf8)))

        let callID = UUID()
        let response = try await client.send(.callTool(callID: callID, name: "echo", arguments: Data(#"{"a":1}"#.utf8)))
        guard case .toolResult(let data) = response else { Issue.record("expected result"); return }
        #expect(String(decoding: data, as: UTF8.self) == #"{"name":"echo","client":"Claude","args":{"a":1}}"#)

        try await waitUntil { log.events.withLock { $0.count } >= 2 }
        #expect(log.events.withLock { $0 } == [
            .progress(callID: callID, completed: 1, total: 2, message: "half"),
            .progress(callID: callID, completed: 2, total: 2, message: nil),
        ])
        #expect(server.sessions.map(\.client.name) == ["Claude"])
    }

    @Test func cancelStopsARunningCall() async throws {
        let client = try connect()
        _ = try await client.send(.openSession(ClientInfo(name: "c", version: "1")))
        let callID = UUID()
        async let result = client.send(.callTool(callID: callID, name: "slow", arguments: Data("{}".utf8)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(try await client.send(.cancelCall(callID: callID)) == .acknowledged)
        #expect(try await result == .toolResult(Data(#"{"cancelled":true}"#.utf8)))
        #expect(handler.cancelledCalls.withLock { $0 } == 1)
    }

    @Test func broadcastsToolChangesToOpenSessionsOnly() async throws {
        let openLog = EventLog()
        let idleLog = EventLog()
        let open = try connect(openLog)
        let idle = try connect(idleLog)
        _ = try await open.send(.openSession(ClientInfo(name: "open", version: "1")))
        _ = try await idle.send(.listTools)  // ensures the idle connection is established

        server.broadcastToolsChanged()
        try await waitUntil { !openLog.events.withLock { $0.isEmpty } }
        #expect(openLog.events.withLock { $0 } == [.toolsChanged])
        try await Task.sleep(for: .milliseconds(50))
        #expect(idleLog.events.withLock { $0 }.isEmpty)
    }

    @Test func closingTheServerDisconnectsClients() async throws {
        let disconnected = Flag()
        let client = try connect(disconnected: disconnected)
        _ = try await client.send(.openSession(ClientInfo(name: "c", version: "1")))
        server.stop()
        try await waitUntil { disconnected.isSet }
        #expect(disconnected.isSet)
        await #expect(throws: (any Error).self) { try await client.send(.listTools) }
    }

    @Test func clientDisconnectRemovesSession() async throws {
        let client = try connect()
        _ = try await client.send(.openSession(ClientInfo(name: "c", version: "1")))
        #expect(server.sessions.count == 1)
        client.close()
        try await waitUntil { server.sessions.isEmpty }
        #expect(server.sessions.isEmpty)
    }

    @Test func showSettingsIsForwarded() async throws {
        let client = try connect()
        #expect(try await client.send(.showSettings) == .acknowledged)
        #expect(handler.settingsShown.withLock { $0 } == 1)
    }

    @Test func serviceNamesDeriveFromAnyBundleIdentifier() {
        let names = IPCServiceNames.fromBundleIdentifier("com.example.Bridge.cli")
        #expect(names.appIdentifier == "com.example.Bridge")
        #expect(names.machService == "com.example.Bridge.xpc")
        #expect(names.helperIdentifier == "com.example.Bridge.cli")
        #expect(IPCServiceNames.fromBundleIdentifier("com.example.Bridge.tests").appIdentifier == "com.example.Bridge")
    }
}
