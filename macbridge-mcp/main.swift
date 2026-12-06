//
//  main.swift
//  macbridge-mcp
//
//  MCP server over stdio. stdout carries only MCP protocol messages; all
//  diagnostics go to stderr. Every tool is executed by MacBridgeMCP.app over
//  XPC, so macOS permission prompts and grants belong to the signed app.
//

import AppKit
import Foundation
import Logging
import MCP
import os

func log(_ message: String) {
    FileHandle.standardError.write(Data("macbridge-mcp: \(message)\n".utf8))
}

let appVersion: String = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
let executablePath = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
    .resolvingSymlinksInPath()
    .path

// MARK: - Command-line helpers (never used by MCP clients)

if CommandLine.arguments.contains("--version") {
    print("macbridge-mcp \(appVersion)")
    exit(0)
}

if let index = CommandLine.arguments.firstIndex(of: "--print-config") {
    let client = CommandLine.arguments.dropFirst(index + 1).first ?? "claude"
    var serverConfig: [String: Any] = [
        "command": executablePath,
        "args": [String](),
    ]
    if client == "gemini" {
        serverConfig["trust"] = false
    }
    let payload: [String: Any] = ["mcpServers": ["macbridge": serverConfig]]
    if let data = try? JSONSerialization.data(
        withJSONObject: payload,
        options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    ),
       let json = String(data: data, encoding: .utf8) {
        print(json)
        exit(0)
    } else {
        log("failed to encode configuration JSON")
        exit(1)
    }
}

// MARK: - XPC bridge to the app

final class Bridge: NSObject, MacBridgeClientProtocol, @unchecked Sendable {
    private struct State: Sendable {
        var connection: SendableBox<NSXPCConnection>?
        var sessionOpen = false
        var pending: Task<SendableBox<NSXPCConnection>, Error>?
        var clientName = "MCP client"
        var clientVersion = ""
        var onToolsChanged: (@Sendable () -> Void)?
        var progressHandlers: [String: @Sendable (Int, Int, String?) -> Void] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setClientInfo(name: String, version: String) {
        state.withLock { state in
            state.clientName = String(name.prefix(80))
            state.clientVersion = version
        }
    }

    func setOnToolsChanged(_ handler: (@Sendable () -> Void)?) {
        state.withLock { $0.onToolsChanged = handler }
    }

    func toolsDidChange() {
        let handler = state.withLock(\.onToolsChanged)
        handler?()
    }

    func toolProgress(_ callID: String, completed: Int, total: Int, message: String?) {
        let handler = state.withLock { $0.progressHandlers[callID] }
        handler?(completed, total, message)
    }

    struct BridgeError: LocalizedError {
        let code: String
        let message: String
        init(code: String = "app_not_available", message: String) {
            self.code = code
            self.message = message
        }
        var errorDescription: String? { message }
    }

    private var appURL: URL? {
        // …/MacBridgeMCP.app/Contents/MacOS/macbridge-mcp
        let app = URL(fileURLWithPath: executablePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if app.pathExtension == "app" { return app }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: MacBridgeIPC.appBundleIdentifier)
    }

    private func newConnection() throws -> NSXPCConnection {
        guard let requirement = CodeSigningIdentity.requirement(forIdentifiers: [MacBridgeIPC.appBundleIdentifier]) else {
            throw BridgeError(
                message: "macbridge-mcp is not code-signed with a Team ID, so it cannot verify MacBridgeMCP.app. Rebuild with signing enabled."
            )
        }
        let conn = NSXPCConnection(machServiceName: MacBridgeIPC.machServiceName, options: [])
        conn.setCodeSigningRequirement(requirement)
        conn.remoteObjectInterface = MacBridgeIPC.serviceInterface()
        conn.exportedInterface = MacBridgeIPC.clientInterface()
        conn.exportedObject = self
        let weakConn = WeakBox(conn)
        conn.interruptionHandler = { [weak self] in
            if let conn = weakConn.value { self?.reset(conn) }
        }
        conn.invalidationHandler = { [weak self] in
            if let conn = weakConn.value { self?.reset(conn) }
        }
        conn.resume()
        return conn
    }

    private func reset(_ conn: NSXPCConnection) {
        let box = SendableBox(conn)
        state.withLock { state in
            if state.connection?.value === box.value {
                state.connection = nil
                state.sessionOpen = false
            }
        }
    }

    private static func isTransientXPCError(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain && (nsError.code == 4097 || nsError.code == 4099)
    }

    /// One XPC round trip; resumes exactly once even if the connection fails.
    private func send<T: Sendable>(
        _ conn: NSXPCConnection,
        timeout: TimeInterval?,
        _ body: @escaping (MacBridgeServiceProtocol, @escaping @Sendable (Result<T, Error>) -> Void) -> Void
    ) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = OnceFlag()
            let finish: @Sendable (Result<T, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ finish(.failure($0)) }) as? MacBridgeServiceProtocol else {
                finish(.failure(BridgeError(message: "Could not create the XPC proxy.")))
                return
            }
            if let timeout {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    finish(.failure(BridgeError(message: "MacBridgeMCP did not respond within \(Int(timeout)) seconds.")))
                }
            }
            body(proxy, finish)
        }
    }

    private func openSession(_ conn: NSXPCConnection) async throws {
        let (name, version) = state.withLock { ($0.clientName, $0.clientVersion) }
        let info = try JSONSerialization.data(
            withJSONObject: ["name": name, "version": version, "wireVersion": MacBridgeIPC.wireVersion]
        )
        let _: Data = try await send(conn, timeout: 10) { proxy, done in
            proxy.openSession(info) { data, err in
                if let err {
                    done(.failure(BridgeError(message: err)))
                } else {
                    done(.success(data ?? Data()))
                }
            }
        }
    }

    /// Returns a connection with an open session. Concurrent callers share one
    /// connection attempt so each client process is exactly one session.
    private func ready() async throws -> SendableBox<NSXPCConnection> {
        enum Action: Sendable {
            case existing(SendableBox<NSXPCConnection>)
            case join(Task<SendableBox<NSXPCConnection>, Error>)
            case start(Task<SendableBox<NSXPCConnection>, Error>)
        }
        let action: Action = state.withLock { state in
            if let conn = state.connection, state.sessionOpen {
                return .existing(conn)
            }
            if let pending = state.pending {
                return .join(pending)
            }
            let task = Task { try await self.connectFresh() }
            state.pending = task
            return .start(task)
        }
        switch action {
        case .existing(let conn):
            return conn
        case .join(let task):
            return try await task.value
        case .start(let task):
            defer {
                state.withLock { state in
                    if state.pending == task { state.pending = nil }
                }
            }
            return try await task.value
        }
    }

    private func connectFresh() async throws -> SendableBox<NSXPCConnection> {
        var launched = false
        var lastError: Error?
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            try Task.checkCancellation()
            let conn = try newConnection()
            do {
                try await openSession(conn)
                let box = SendableBox(conn)
                state.withLock { state in
                    state.connection = box
                    state.sessionOpen = true
                }
                return box
            } catch let error as BridgeError where error.message.contains("different versions") {
                conn.invalidate()
                throw error
            } catch {
                conn.invalidate()
                lastError = error
                if !launched {
                    launched = true
                    launchApp()
                }
                try await Task.sleep(for: .milliseconds(700))
            }
        }
        log(
            "could not reach MacBridgeMCP.app: \(lastError.map { "\($0.localizedDescription) (\(($0 as NSError).domain) \(($0 as NSError).code))" } ?? "no response")"
        )
        throw BridgeError(
            message: "MacBridgeMCP is not running and could not be started. Open MacBridgeMCP from Applications, and if asked, allow it in System Settings › General › Login Items."
        )
    }

    private func launchApp() {
        guard let url = appURL else {
            log("MacBridgeMCP.app not found")
            return
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.arguments = ["--background"]
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, error in
            if error != nil { log("failed to open MacBridgeMCP.app") }
        }
    }

    func listTools() async throws -> [Tool] {
        var lastError: Error?
        for attempt in 0..<2 {
            let connBox = try await ready()
            let conn = connBox.value
            do {
                let data: Data = try await send(conn, timeout: 15) { proxy, done in
                    proxy.listTools { data, err in
                        if let err {
                            done(.failure(BridgeError(message: err)))
                        } else {
                            done(.success(data ?? Data("[]".utf8)))
                        }
                    }
                }
                return try JSONDecoder().decode([Tool].self, from: data)
            } catch {
                lastError = error
                if attempt == 0 && Self.isTransientXPCError(error) {
                    reset(conn)
                    conn.invalidate()
                    continue
                }
                throw error
            }
        }
        throw lastError ?? BridgeError(message: "Could not list tools.")
    }

    /// No timeout: long analyses run as long as they need. The client applies its own
    /// limit, and progress updates (when it asked for them) show the call is alive.
    func callTool(
        _ name: String,
        _ arguments: [String: Value]?,
        onProgress: (@Sendable (Int, Int, String?) -> Void)? = nil
    ) async -> CallTool.Result {
        let callID = UUID().uuidString
        if let onProgress {
            state.withLock { $0.progressHandlers[callID] = onProgress }
        }
        defer {
            state.withLock { $0.progressHandlers.removeValue(forKey: callID) }
        }
        do {
            let args = try JSONEncoder().encode(arguments ?? [:])
            for attempt in 0..<2 {
                let connBox = try await ready()
                let conn = connBox.value
                do {
                    let data: Data = try await withTaskCancellationHandler {
                        try await send(connBox.value, timeout: nil) { proxy, done in
                            proxy.callTool(name, arguments: args, callID: callID) { data, err in
                                if let err {
                                    done(.failure(BridgeError(message: err)))
                                } else {
                                    done(.success(data ?? Data()))
                                }
                            }
                        }
                    } onCancel: {
                        (connBox.value.remoteObjectProxyWithErrorHandler { _ in } as? MacBridgeServiceProtocol)?.cancelCall(callID)
                    }
                    return try JSONDecoder().decode(CallTool.Result.self, from: data)
                } catch {
                    if attempt == 0 && Self.isTransientXPCError(error) {
                        reset(conn)
                        conn.invalidate()
                        continue
                    }
                    throw error
                }
            }
            throw BridgeError(message: "Could not execute tool.")
        } catch is CancellationError {
            return CallTool.Result(content: [.text("Error (cancelled): The call was cancelled.")], isError: true)
        } catch let error as BridgeError {
            return CallTool.Result(content: [.text("Error (\(error.code)): \(error.localizedDescription)")], isError: true)
        } catch {
            return CallTool.Result(content: [.text("Error (internal_error): \(error.localizedDescription)")], isError: true)
        }
    }

    func warmUp() {
        Task { _ = try? await ready() }
    }
}

// MARK: - Transport shim

actor InitializeSanitizingTransport: Transport {
    private let inner: any Transport
    nonisolated let logger = Logger(label: "macbridge.transport.sanitize")

    init(_ inner: any Transport) { self.inner = inner }

    func connect() async throws { try await inner.connect() }
    func disconnect() async { await inner.disconnect() }
    func send(_ data: Data) async throws { try await inner.send(data) }

    func receive() -> AsyncThrowingStream<Data, Swift.Error> {
        let inner = self.inner
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await data in await inner.receive() {
                        continuation.yield(InitializeSanitizer.sanitize(data))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

// MARK: - MCP server

let bridge = Bridge()
let server = Server(
    name: "macbridge",
    version: appVersion,
    title: "MacBridge",
    instructions: """
    Tools for the Mac user's Calendar, Reminders, Contacts, Apple Music, Notes, Mail, Photos, and Messages, limited to what they chose to share in MacBridgeMCP. \
    Search tools return small results; fetch full details only for the item you need. \
    If a tool is missing or fails with a permission error, call macbridge_status and relay its remedy to the user. \
    Pass an idempotency_key on create/append/add calls so retries never duplicate content.
    """,
    capabilities: .init(tools: .init(listChanged: true))
)

bridge.setOnToolsChanged {
    Task { try? await server.notify(ToolListChangedNotification.message()) }
}

await server.withMethodHandler(ListTools.self) { _ in
    do {
        return ListTools.Result(tools: try await bridge.listTools())
    } catch {
        throw MCPError.internalError(error.localizedDescription)
    }
}

await server.withMethodHandler(CallTool.self) { params in
    guard let token = params._meta?.progressToken else {
        return await bridge.callTool(params.name, params.arguments)
    }
    // One sender per call keeps progress in order and always increasing (MCP requires
    // both), and the result waits until every update has been sent.
    let (updates, feed) = AsyncStream.makeStream(of: (Int, Int, String?).self, bufferingPolicy: .bufferingNewest(1))
    let sender = Task {
        var last = -1
        for await (done, total, message) in updates where done > last {
            last = done
            try? await server.notify(ProgressNotification.message(.init(
                progressToken: token,
                progress: Double(done),
                total: Double(total),
                message: message
            )))
        }
    }
    let result = await bridge.callTool(params.name, params.arguments) { done, total, message in
        feed.yield((done, total, message))
    }
    feed.finish()
    await sender.value
    return result
}

do {
    try await server.start(transport: InitializeSanitizingTransport(StdioTransport())) { clientInfo, _ in
        bridge.setClientInfo(name: clientInfo.name, version: clientInfo.version)
        bridge.warmUp()
    }
    await server.waitUntilCompleted()
} catch {
    log("server stopped: \(error.localizedDescription)")
    exit(1)
}
