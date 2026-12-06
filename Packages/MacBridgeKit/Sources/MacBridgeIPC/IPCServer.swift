public import Foundation
public import MacBridgeCore
import Synchronization
public import XPC
import os

/// Who is on the other end of a connection.
public enum IPCPeerRole: Sendable, Equatable {
    /// The bundled `macbridge-mcp` executable, one per assistant session.
    case helper
    /// A second copy of the app (for example, opened from Finder).
    case app
}

/// Decides which peers may connect and what each may ask for.
public struct IPCPeerPolicy: Sendable {
    let listenerRequirement: XPCPeerRequirement?
    let role: @Sendable (XPCReceivedMessage) -> IPCPeerRole?

    /// Production policy: the peer must be signed by this process's team, and its
    /// signing identifier decides its role. Anything else is dropped.
    public static func sameTeam(_ names: IPCServiceNames) -> IPCPeerPolicy {
        let helper = XPCPeerRequirement.isFromSameTeam(andMatchesSigningIdentifier: names.helperIdentifier)
        let app = XPCPeerRequirement.isFromSameTeam(andMatchesSigningIdentifier: names.appIdentifier)
        return IPCPeerPolicy(listenerRequirement: .isFromSameTeam()) { message in
            if message.senderSatisfies(helper) { return .helper }
            if message.senderSatisfies(app) { return .app }
            return nil
        }
    }

    /// Accepts any peer as a helper. Only for anonymous in-process listeners in tests.
    public static let unrestrictedForTesting = IPCPeerPolicy(listenerRequirement: nil) { _ in .helper }
}

/// Identifies one connected client.
public struct IPCSessionInfo: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let client: ClientInfo
    public let connectedAt: Date
}

/// What the service does with requests. The app implements this.
public protocol IPCServiceHandler: Sendable {
    var serverVersion: String { get }
    func listTools(session: IPCSessionInfo) async -> Data
    func callTool(name: String, arguments: Data, session: IPCSessionInfo, progress: @escaping ToolProgressHandler) async -> Data
    func showSettings() async
}

/// The service side of the XPC connection.
public final class IPCServer: Sendable {
    public enum Endpoint: Sendable {
        /// A launchd Mach service, for the real app.
        case machService(String)
        /// An in-process anonymous listener, for tests.
        case anonymous
    }

    private struct State {
        var listener: UncheckedBox<XPCListener>?
        var peers: [UUID: Peer] = [:]
        var observers: [UUID: AsyncStream<[IPCSessionInfo]>.Continuation] = [:]
    }

    private let state = Mutex(State())
    private let handler: any IPCServiceHandler
    private let policy: IPCPeerPolicy
    private let queue = DispatchQueue(label: "\(Log.subsystem).ipc")

    public init(handler: any IPCServiceHandler, policy: IPCPeerPolicy) {
        self.handler = handler
        self.policy = policy
    }

    deinit {
        stop()
    }

    /// Starts listening. Throws if the Mach service isn't registered with launchd.
    public func start(_ endpoint: Endpoint) throws {
        let incoming: @Sendable (XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision = {
            [weak self] request in
            guard let self else { return request.reject(reason: "Service is shutting down.") }
            return self.accept(request)
        }
        let listener: XPCListener
        switch endpoint {
        case .machService(let name):
            if let requirement = policy.listenerRequirement {
                listener = try XPCListener(service: name, targetQueue: queue, requirement: requirement, incomingSessionHandler: incoming)
            } else {
                listener = try XPCListener(service: name, targetQueue: queue, incomingSessionHandler: incoming)
            }
        case .anonymous:
            listener = XPCListener(targetQueue: queue, incomingSessionHandler: incoming)
        }
        state.withLock { $0.listener = UncheckedBox(listener) }
        Log.ipc.info("IPC listener started")
    }

    /// The anonymous listener's endpoint, for connecting in tests.
    public var endpoint: XPCEndpoint? {
        state.withLock { $0.listener?.value.endpoint }
    }

    public func stop() {
        let (listener, peers) = state.withLock { state in
            defer { state.peers.removeAll() }
            return (state.listener, Array(state.peers.values))
        }
        listener?.value.cancel()
        for peer in peers { peer.close() }
        publishSessions()
    }

    /// Sessions that completed `openSession`, oldest first.
    public var sessions: [IPCSessionInfo] {
        state.withLock { state in
            state.peers.values.compactMap(\.info).sorted { $0.connectedAt < $1.connectedAt }
        }
    }

    /// Emits the session list now and whenever it changes.
    public func sessionChanges() -> AsyncStream<[IPCSessionInfo]> {
        let (stream, continuation) = AsyncStream.makeStream(of: [IPCSessionInfo].self, bufferingPolicy: .bufferingNewest(1))
        let id = UUID()
        state.withLock { $0.observers[id] = continuation }
        continuation.yield(sessions)
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.observers.removeValue(forKey: id) }
        }
        return stream
    }

    /// Tells every open session that the tool list changed.
    public func broadcastToolsChanged() {
        let peers = state.withLock { Array($0.peers.values) }
        for peer in peers where peer.info != nil {
            peer.send(.toolsChanged)
        }
    }

    // MARK: Connections

    private func accept(_ request: XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision {
        let peer = Peer(server: self)
        let (decision, session) = request.accept(
            incomingMessageHandler: { [weak peer] (message: XPCReceivedMessage) -> (any Encodable)? in
                peer?.receive(message)
                return nil
            },
            cancellationHandler: { [weak self, weak peer] _ in
                guard let self, let peer else { return }
                peer.close()
                self.remove(peer)
            }
        )
        peer.attach(session)
        state.withLock { $0.peers[peer.id] = peer }
        return decision
    }

    private func remove(_ peer: Peer) {
        let removed = state.withLock { $0.peers.removeValue(forKey: peer.id) != nil }
        if removed { publishSessions() }
    }

    fileprivate func publishSessions() {
        let (current, observers) = state.withLock { state in
            (state.peers.values.compactMap(\.info).sorted { $0.connectedAt < $1.connectedAt }, Array(state.observers.values))
        }
        for observer in observers { observer.yield(current) }
    }

    // MARK: Requests

    fileprivate func handle(_ request: IPCRequest, role: IPCPeerRole, peer: Peer) async -> IPCResponse {
        switch (request, role) {
        case (.showSettings, _):
            await handler.showSettings()
            return .acknowledged
        case (_, .app):
            return .failure(IPCFailure(.notPermitted, "This client may only ask MacBridgeMCP to show Settings."))
        case (.openSession(let client), .helper):
            guard client.wireVersion == ipcWireVersion else {
                return .failure(IPCFailure(
                    .versionMismatch,
                    "macbridge-mcp and MacBridgeMCP.app are different versions. Reinstall MacBridgeMCP and restart the assistant."
                ))
            }
            peer.open(client)
            publishSessions()
            return .sessionOpened(serverVersion: handler.serverVersion)
        case (.listTools, .helper):
            guard let info = peer.info else { return Self.notOpen }
            return .tools(await handler.listTools(session: info))
        case (.callTool(let callID, let name, let arguments), .helper):
            guard let info = peer.info else { return Self.notOpen }
            let data = await handler.callTool(name: name, arguments: arguments, session: info) { [weak peer] done, total, message in
                peer?.send(.progress(callID: callID, completed: done, total: total, message: message))
            }
            return .toolResult(data)
        case (.cancelCall(let callID), .helper):
            peer.cancel(callID)
            return .acknowledged
        }
    }

    private static let notOpen = IPCResponse.failure(IPCFailure(.sessionNotOpen, "Open a session first."))

    fileprivate func role(of message: XPCReceivedMessage) -> IPCPeerRole? {
        policy.role(message)
    }
}

/// One connection. XPC delivers its messages serially; each request runs in its own task.
private final class Peer: Sendable {
    let id = UUID()
    private struct State {
        var session: UncheckedBox<XPCSession>?
        var info: IPCSessionInfo?
        var calls: [UUID: Task<Void, Never>] = [:]
        var closed = false
    }

    private let state = Mutex(State())
    private weak let server: IPCServer?

    init(server: IPCServer) {
        self.server = server
    }

    var info: IPCSessionInfo? { state.withLock(\.info) }

    func attach(_ session: XPCSession) {
        state.withLock { $0.session = UncheckedBox(session) }
    }

    func open(_ client: ClientInfo) {
        state.withLock { state in
            if state.info == nil {
                state.info = IPCSessionInfo(id: id, client: ClientInfo(
                    name: String(client.name.prefix(80)),
                    version: String(client.version.prefix(40)),
                    wireVersion: client.wireVersion
                ), connectedAt: Date())
            }
        }
    }

    func receive(_ message: XPCReceivedMessage) {
        guard let server else { return }
        let reply = UncheckedBox(message)
        guard let role = server.role(of: message) else {
            Log.ipc.error("Dropped a message from a peer that doesn't meet the signing requirement")
            reply.value.reply(IPCResponse.failure(IPCFailure(.notPermitted, "Not permitted.")))
            return
        }
        let request: IPCRequest
        do {
            request = try message.decode(as: IPCRequest.self)
        } catch {
            reply.value.reply(IPCResponse.failure(IPCFailure(.badRequest, "Malformed request.")))
            return
        }
        let callID: UUID? = if case .callTool(let id, _, _) = request { id } else { nil }
        let task = Task { [weak self] in
            guard let self else { return }
            let response = await server.handle(request, role: role, peer: self)
            if let callID { self.state.withLock { _ = $0.calls.removeValue(forKey: callID) } }
            reply.value.reply(response)
        }
        if let callID {
            state.withLock { $0.calls[callID] = task }
        }
    }

    func cancel(_ callID: UUID) {
        state.withLock { $0.calls[callID] }?.cancel()
    }

    func send(_ event: IPCEvent) {
        guard let session = state.withLock({ $0.closed ? nil : $0.session }) else { return }
        do {
            try session.value.send(event)
        } catch {
            Log.ipc.debug("Could not deliver an event to a client")
        }
    }

    func close() {
        let (session, calls) = state.withLock { state in
            state.closed = true
            defer { state.calls.removeAll() }
            return (state.session, Array(state.calls.values))
        }
        for call in calls { call.cancel() }
        session?.value.cancel(reason: "Closed")
    }

    // XPC traps if a session is released without being cancelled.
    deinit {
        state.withLock { $0.session }?.value.cancel(reason: "Released")
    }
}

/// Holds an XPC object that is documented as thread-safe but not annotated `Sendable`.
struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
