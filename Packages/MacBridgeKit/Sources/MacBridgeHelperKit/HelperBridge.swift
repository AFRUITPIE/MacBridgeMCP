public import Foundation
public import MacBridgeCore
public import MacBridgeIPC
public import MCPStdio
import Synchronization
import os

/// The `macbridge-mcp` executable's core: answers MCP requests by forwarding them
/// to MacBridgeMCP.app over XPC. It holds no data and makes no Apple API calls.
public actor HelperBridge: MCPToolProvider {
    public struct Configuration: Sendable {
        /// Opens a connection. Production connects to the app's Mach service.
        public var connect: @Sendable (_ onEvent: @escaping @Sendable (IPCEvent) -> Void, _ onDisconnect: @escaping @Sendable () -> Void) throws -> IPCClient
        /// Starts the app if it isn't running (first use, or never registered).
        public var launchApp: @Sendable () -> Void
        /// How long to keep trying to reach the app before giving up.
        public var connectTimeout: Duration
        public var retryInterval: Duration

        public init(
            connect: @escaping @Sendable (_ onEvent: @escaping @Sendable (IPCEvent) -> Void, _ onDisconnect: @escaping @Sendable () -> Void) throws -> IPCClient,
            launchApp: @escaping @Sendable () -> Void,
            connectTimeout: Duration = .seconds(25),
            retryInterval: Duration = .milliseconds(700)
        ) {
            self.connect = connect
            self.launchApp = launchApp
            self.connectTimeout = connectTimeout
            self.retryInterval = retryInterval
        }
    }

    private let configuration: Configuration
    private let router = EventRouter()
    private var clientInfo = ClientInfo(name: "MCP client", version: "")
    private var connection: IPCClient?
    private var connecting: Task<IPCClient, any Error>?

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    /// Called when the app reports a tool list change.
    public func setToolsChangedHandler(_ handler: @escaping @Sendable () -> Void) {
        router.setToolsChanged(handler)
    }

    // MARK: MCPToolProvider

    public func clientDidInitialize(name: String, version: String) async {
        clientInfo = ClientInfo(name: String(name.prefix(80)), version: String(version.prefix(40)))
        // Connect early so the first tool call doesn't wait for the app to start.
        Task { _ = try? await self.ready() }
    }

    public func listTools() async throws(MCPError) -> [JSONValue] {
        do {
            let response = try await sendRetryingOnce(.listTools)
            guard case .tools(let data) = response, let tools = try JSONValue(data: data).arrayValue else {
                throw HelperError.unexpectedResponse
            }
            return tools
        } catch {
            throw MCPError.internalError(Self.describe(error))
        }
    }

    public func callTool(name: String, arguments: JSONValue?, progress: ToolProgressHandler?) async -> JSONValue {
        let callID = UUID()
        if let progress { router.addProgress(callID, progress) }
        defer { router.removeProgress(callID) }
        do {
            let argumentData = (arguments ?? .object([:])).data()
            let request = IPCRequest.callTool(callID: callID, name: name, arguments: argumentData)
            let response = try await withTaskCancellationHandler {
                try await sendRetryingOnce(request)
            } onCancel: {
                Task { await self.cancelRemote(callID) }
            }
            try Task.checkCancellation()
            guard case .toolResult(let data) = response else { throw HelperError.unexpectedResponse }
            return try JSONValue(data: data)
        } catch is CancellationError {
            return Self.errorResult(.cancelled)
        } catch {
            return Self.errorResult(ToolError(.appNotAvailable, Self.describe(error), remedy: Self.remedy(for: error)))
        }
    }

    // MARK: Connection

    private func cancelRemote(_ callID: UUID) async {
        _ = try? await connection?.send(.cancelCall(callID: callID))
    }

    /// Sends a request, reconnecting once if the connection dropped (for example,
    /// the user quit and relaunched the app between calls).
    private func sendRetryingOnce(_ request: IPCRequest) async throws -> IPCResponse {
        for attempt in 0..<2 {
            let client = try await ready()
            do {
                let response = try await client.send(request)
                if case .failure(let failure) = response {
                    if failure.code == .sessionNotOpen, attempt == 0 {
                        drop(client)
                        continue
                    }
                    throw failure
                }
                return response
            } catch let failure as IPCFailure {
                throw failure
            } catch {
                drop(client)
                if attempt == 0, !Task.isCancelled { continue }
                throw error
            }
        }
        throw HelperError.unreachable
    }

    private func drop(_ client: IPCClient) {
        if connection === client {
            connection = nil
            client.close()
        }
    }

    /// Returns a connection with an open session. Concurrent callers share one attempt,
    /// so each assistant process is exactly one session in the app.
    private func ready() async throws -> IPCClient {
        if let connection, !connection.isDisconnected { return connection }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connectFresh() }
        connecting = task
        defer { connecting = nil }
        let client = try await task.value
        connection = client
        return client
    }

    private func connectFresh() async throws -> IPCClient {
        let clock = ContinuousClock()
        let deadline = clock.now + configuration.connectTimeout
        var launched = false
        var lastError: (any Error)?
        while clock.now < deadline {
            try Task.checkCancellation()
            do {
                let router = self.router
                let client = try configuration.connect({ router.deliver($0) }, { [weak self] in
                    Task { await self?.connectionDropped() }
                })
                let response = try await client.send(.openSession(clientInfo))
                switch response {
                case .sessionOpened:
                    return client
                case .failure(let failure) where failure.code == .versionMismatch:
                    client.close()
                    throw failure
                default:
                    client.close()
                    throw HelperError.unexpectedResponse
                }
            } catch let failure as IPCFailure where failure.code == .versionMismatch {
                throw failure
            } catch {
                lastError = error
                if !launched {
                    launched = true
                    configuration.launchApp()
                }
                try await Task.sleep(for: configuration.retryInterval)
            }
        }
        Log.ipc.error("Could not reach MacBridgeMCP: \(String(describing: lastError), privacy: .public)")
        throw HelperError.unreachable
    }

    private func connectionDropped() {
        if connection?.isDisconnected == true {
            connection = nil
        }
    }

    // MARK: Errors

    private static func describe(_ error: any Error) -> String {
        switch error {
        case let failure as IPCFailure: failure.message
        case let helper as HelperError: helper.message
        default: "MacBridgeMCP didn't respond (\(error.localizedDescription))."
        }
    }

    private static func remedy(for error: any Error) -> String? {
        if let failure = error as? IPCFailure, failure.code == .versionMismatch { return nil }
        return "Ask the user to open MacBridgeMCP from Applications and, if asked, allow it in System Settings › General › Login Items."
    }

    static func errorResult(_ error: ToolError) -> JSONValue {
        let remedy = error.remedy.map { "\nNext step: \($0)" } ?? ""
        let text = "Error (\(error.code.rawValue)): \(error.message)\(remedy)\n" + JSONValue.object(["error": error.json]).jsonString
        return ["content": [["type": "text", "text": .string(text)]], "isError": true]
    }
}

enum HelperError: Error {
    case unreachable
    case unexpectedResponse

    var message: String {
        switch self {
        case .unreachable: "MacBridgeMCP isn't running and couldn't be started."
        case .unexpectedResponse: "MacBridgeMCP sent an unexpected response. Reinstall MacBridgeMCP and restart the assistant."
        }
    }
}

/// Routes events from XPC (any thread) to the right place.
final class EventRouter: Sendable {
    private struct State {
        var toolsChanged: (@Sendable () -> Void)?
        var progress: [UUID: ToolProgressHandler] = [:]
    }

    private let state = Mutex(State())

    func setToolsChanged(_ handler: @escaping @Sendable () -> Void) {
        state.withLock { $0.toolsChanged = handler }
    }

    func addProgress(_ id: UUID, _ handler: @escaping ToolProgressHandler) {
        state.withLock { $0.progress[id] = handler }
    }

    func removeProgress(_ id: UUID) {
        _ = state.withLock { $0.progress.removeValue(forKey: id) }
    }

    func deliver(_ event: IPCEvent) {
        switch event {
        case .toolsChanged:
            state.withLock(\.toolsChanged)?()
        case .progress(let id, let completed, let total, let message):
            state.withLock { $0.progress[id] }?(completed, total, message)
        }
    }
}
