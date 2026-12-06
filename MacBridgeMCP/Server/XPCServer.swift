import Foundation
import os

/// Vends the MacBridge service over the launchd Mach service. Each accepted
/// connection is one client session (one Claude Desktop or Gemini CLI process).
final class XPCServer: NSObject, NSXPCListenerDelegate, Sendable {
    static let shared = XPCServer()

    struct SessionInfo: Identifiable, Sendable, Equatable {
        let id: UUID
        let clientName: String
        let connectedAt: Date
    }

    private struct State: Sendable {
        var listener: SendableBox<NSXPCListener>?
        var sessions: [UUID: ClientSession] = [:]
        var onSessionsChanged: (@Sendable ([SessionInfo]) -> Void)?
        var grantObserverID: UUID?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setOnSessionsChanged(_ handler: (@Sendable ([SessionInfo]) -> Void)?) {
        state.withLock { $0.onSessionsChanged = handler }
    }

    func start() {
        let listener = NSXPCListener(machServiceName: MacBridgeIPC.machServiceName)
        listener.delegate = self
        listener.resume()
        let listenerBox = SendableBox(listener)
        let observerID = GrantStore.shared.observe { [weak self] _ in
            self?.broadcastToolsChanged()
        }
        state.withLock { state in
            state.listener = listenerBox
            if let oldObserver = state.grantObserverID {
                GrantStore.shared.removeObserver(oldObserver)
            }
            state.grantObserverID = observerID
        }
        Log.info("XPC service listening")
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Only our own signed helper (and a second copy of this app) may connect.
        guard let requirement = CodeSigningIdentity.requirement(
            forIdentifiers: [MacBridgeIPC.helperIdentifier, MacBridgeIPC.appBundleIdentifier]
        ) else {
            Log.error("Rejecting connection: MacBridgeMCP is not signed with a Team ID")
            return false
        }
        connection.setCodeSigningRequirement(requirement)
        let session = ClientSession(connection: connection, server: self)
        connection.exportedInterface = MacBridgeIPC.serviceInterface()
        connection.exportedObject = session
        connection.remoteObjectInterface = MacBridgeIPC.clientInterface()

        let sessionID = session.id
        let weakConn = WeakBox(connection)
        connection.invalidationHandler = { [weak self, weak session] in
            session?.cancelAll()
            self?.remove(sessionID)
            weakConn.value?.exportedObject = nil
        }
        connection.interruptionHandler = { [weak self, weak session] in
            session?.cancelAll()
            self?.remove(sessionID)
        }
        connection.resume()
        return true
    }

    fileprivate func add(_ session: ClientSession) {
        state.withLock { $0.sessions[session.id] = session }
        notify()
    }

    private func remove(_ id: UUID) {
        let removed = state.withLock { $0.sessions.removeValue(forKey: id) != nil }
        if removed { notify() }
    }

    var activeSessions: [SessionInfo] {
        let sessions = state.withLock { Array($0.sessions.values) }
        return sessions
            .filter(\.registered)
            .map { SessionInfo(id: $0.id, clientName: $0.clientName, connectedAt: $0.connectedAt) }
            .sorted { $0.connectedAt < $1.connectedAt }
    }

    private func notify() {
        let handler = state.withLock(\.onSessionsChanged)
        handler?(activeSessions)
    }

    func broadcastToolsChanged() {
        let all = state.withLock { Array($0.sessions.values) }
        for session in all where session.registered {
            session.pushToolsChanged()
        }
    }
}

final class ClientSession: NSObject, MacBridgeServiceProtocol, @unchecked Sendable {
    let id = UUID()
    let connectedAt = Date()

    private struct State {
        var clientName = "Unknown client"
        var registered = false
        var calls: [String: Task<Void, Never>] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private weak var connection: NSXPCConnection?
    private weak var server: XPCServer?

    var clientName: String { state.withLock(\.clientName) }
    var registered: Bool { state.withLock(\.registered) }

    init(connection: NSXPCConnection, server: XPCServer) {
        self.connection = connection
        self.server = server
    }

    func openSession(_ clientInfo: Data, reply: @escaping (Data?, String?) -> Void) {
        let info = (try? JSONValue.decode(clientInfo)) ?? .null
        guard info["wireVersion"]?.intValue == MacBridgeIPC.wireVersion else {
            reply(nil, "macbridge-mcp and MacBridgeMCP.app are different versions. Reinstall the app and restart the client.")
            return
        }
        let name = info["name"]?.stringValue ?? "MCP client"
        state.withLock { state in
            state.clientName = String(name.prefix(80))
            state.registered = true
        }
        server?.add(self)
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        reply(JSONValue.object(["sessionId": .string(id.uuidString), "serverVersion": .string(version)]).encoded(), nil)
    }

    func listTools(reply: @escaping (Data?, String?) -> Void) {
        guard registered else {
            reply(nil, "Session not open.")
            return
        }
        reply(ToolRegistry.shared.listToolsJSON(), nil)
    }

    func callTool(_ name: String, arguments: Data, callID: String, reply: @escaping (Data?, String?) -> Void) {
        guard registered else {
            reply(nil, "Session not open.")
            return
        }
        var ctx = ToolContext(sessionID: id, clientName: clientName)
        ctx.progress = { [weak self] done, total, message in
            self?.pushProgress(callID, done, total, message)
        }
        let replyBox = SendableBox(reply)
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            let result = await ToolRegistry.shared.call(name: name, arguments: arguments, context: ctx)
            self?.finish(callID)
            replyBox.value(result, nil)
        }
        state.withLock { $0.calls[callID] = task }
    }

    func cancelCall(_ callID: String) {
        let task = state.withLock { $0.calls[callID] }
        task?.cancel()
    }

    func cancelAll() {
        let all = state.withLock { state -> [Task<Void, Never>] in
            let values = Array(state.calls.values)
            state.calls.removeAll()
            return values
        }
        for task in all { task.cancel() }
    }

    private func finish(_ callID: String) {
        state.withLock { $0.calls.removeValue(forKey: callID) }
    }

    func activateUserInterface(showSettings: Bool, reply: @escaping () -> Void) {
        let replyBox = SendableBox(reply)
        DispatchQueue.main.async {
            if showSettings { AppUI.requestSettings() }
            replyBox.value()
        }
    }

    func pushProgress(_ callID: String, _ done: Int, _ total: Int, _ message: String?) {
        (connection?.remoteObjectProxyWithErrorHandler { _ in } as? MacBridgeClientProtocol)?
            .toolProgress(callID, completed: done, total: total, message: message)
    }

    func pushToolsChanged() {
        (connection?.remoteObjectProxyWithErrorHandler { _ in } as? MacBridgeClientProtocol)?
            .toolsDidChange()
    }
}
