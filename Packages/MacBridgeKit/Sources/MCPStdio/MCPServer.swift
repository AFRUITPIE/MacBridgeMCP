import Foundation
public import MacBridgeCore
import os

/// Supplies tools to an ``MCPServer``.
public protocol MCPToolProvider: Sendable {
    /// Called once the client has sent `initialize`.
    func clientDidInitialize(name: String, version: String) async
    /// MCP `Tool` objects.
    func listTools() async throws(MCPError) -> [JSONValue]
    /// An MCP `CallToolResult`. Tool failures belong inside the result (`isError`),
    /// not in a thrown error; cancellation is signalled through task cancellation.
    func callTool(name: String, arguments: JSONValue?, progress: ToolProgressHandler?) async -> JSONValue
}

/// A JSON-RPC error returned to the client.
public struct MCPError: Error, Sendable, Equatable {
    public var code: Int
    public var message: String

    public init(code: Int, message: String) {
        self.code = code
        self.message = message
    }

    public static func parseError(_ message: String = "Parse error") -> MCPError { MCPError(code: -32700, message: message) }
    public static func invalidRequest(_ message: String = "Invalid request") -> MCPError { MCPError(code: -32600, message: message) }
    public static func methodNotFound(_ method: String) -> MCPError { MCPError(code: -32601, message: "Method not found: \(method)") }
    public static func invalidParams(_ message: String) -> MCPError { MCPError(code: -32602, message: message) }
    public static func internalError(_ message: String) -> MCPError { MCPError(code: -32603, message: message) }
}

/// Server identity sent in the `initialize` result.
public struct MCPServerInfo: Sendable {
    public var name: String
    public var title: String
    public var version: String
    public var instructions: String?

    public init(name: String, title: String, version: String, instructions: String? = nil) {
        self.name = name
        self.title = title
        self.version = version
        self.instructions = instructions
    }
}

/// A minimal MCP server: tools only, JSON-RPC 2.0 over newline-delimited messages.
///
/// Requests run concurrently; responses and notifications are written one at a
/// time through the actor, so frames never interleave.
public actor MCPServer {
    /// Newest first. The server answers with the client's version when it knows it,
    /// otherwise with the newest one it supports (the client then decides).
    public static let supportedProtocolVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    private let info: MCPServerInfo
    private let provider: any MCPToolProvider
    private let transport: any MCPTransport
    private var running: [RequestID: Task<Void, Never>] = [:]
    private var initialized = false

    public init(info: MCPServerInfo, provider: any MCPToolProvider, transport: any MCPTransport) {
        self.info = info
        self.provider = provider
        self.transport = transport
    }

    /// Reads messages until the input closes, then waits for in-flight requests.
    public func run() async {
        do {
            for try await line in transport.messages() {
                await receive(line)
            }
        } catch {
            Log.ipc.error("MCP input failed: \(error.localizedDescription, privacy: .public)")
        }
        let remaining = Array(running.values)
        for task in remaining { await task.value }
    }

    /// Sends `notifications/tools/list_changed`.
    public func notifyToolsChanged() async {
        guard initialized else { return }
        await write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
    }

    // MARK: Receiving

    func receive(_ data: Data) async {
        guard !data.allSatisfy({ $0 == 0x20 || $0 == 0x09 || $0 == 0x0D }) else { return }
        guard let message = try? JSONValue(data: data) else {
            await respond(id: .null, error: .parseError())
            return
        }
        guard case .object(let members) = message, members["jsonrpc"] == "2.0" else {
            // JSON-RPC batches were removed from MCP in 2025-06-18.
            await respond(id: message["id"].flatMap(RequestID.init) ?? .null, error: .invalidRequest())
            return
        }
        let params = members["params"]
        guard let method = members["method"]?.stringValue else {
            return  // A response to a request we never send; ignore.
        }
        guard let rawID = members["id"] else {
            handleNotification(method, params: params)
            return
        }
        guard let id = RequestID(rawID) else {
            await respond(id: .null, error: .invalidRequest("Invalid request id"))
            return
        }
        guard running[id] == nil else {
            await respond(id: id, error: .invalidRequest("Duplicate request id"))
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.handleRequest(id: id, method: method, params: params)
        }
        running[id] = task
    }

    private func handleNotification(_ method: String, params: JSONValue?) {
        switch method {
        case "notifications/cancelled":
            if let raw = params?["requestId"], let id = RequestID(raw) {
                running[id]?.cancel()
            }
        default:
            break  // notifications/initialized and others need no action.
        }
    }

    private func handleRequest(id: RequestID, method: String, params: JSONValue?) async {
        defer { running[id] = nil }
        do throws(MCPError) {
            let result: JSONValue
            switch method {
            case "initialize": result = await initialize(params)
            case "ping": result = [:]
            case "tools/list": result = ["tools": .array(try await provider.listTools())]
            case "tools/call": result = try await callTool(params)
            default: throw .methodNotFound(method)
            }
            // A cancelled request must not get a response (MCP cancellation rules).
            guard !Task.isCancelled else { return }
            await respond(id: id, result: result)
        } catch {
            guard !Task.isCancelled else { return }
            await respond(id: id, error: error)
        }
    }

    private func initialize(_ params: JSONValue?) async -> JSONValue {
        let requested = params?["protocolVersion"]?.stringValue
        let version = requested.flatMap { Self.supportedProtocolVersions.contains($0) ? $0 : nil }
            ?? Self.supportedProtocolVersions[0]
        let client = params?["clientInfo"]
        await provider.clientDidInitialize(
            name: client?["name"]?.stringValue ?? "MCP client",
            version: client?["version"]?.stringValue ?? ""
        )
        initialized = true
        let serverInfo: [String: JSONValue] = [
            "name": .string(info.name),
            "title": .string(info.title),
            "version": .string(info.version),
        ]
        var result: [String: JSONValue] = [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": true]],
            "serverInfo": .object(serverInfo),
        ]
        if let instructions = info.instructions { result["instructions"] = .string(instructions) }
        return .object(result)
    }

    private func callTool(_ params: JSONValue?) async throws(MCPError) -> JSONValue {
        guard let name = params?["name"]?.stringValue else {
            throw .invalidParams("tools/call requires “name”.")
        }
        let arguments = params?["arguments"]
        guard let token = params?["_meta"]?["progressToken"], token.stringValue != nil || token.intValue != nil else {
            return await provider.callTool(name: name, arguments: arguments, progress: nil)
        }

        // One ordered stream per call keeps progress increasing (MCP requires it),
        // and the result is sent only after every update.
        let (updates, feed) = AsyncStream.makeStream(of: (Int, Int, String?).self, bufferingPolicy: .bufferingNewest(1))
        let sender = Task { [weak self] in
            var last = -1
            for await (completed, total, message) in updates where completed > last {
                last = completed
                await self?.write(.compact([
                    "jsonrpc": "2.0",
                    "method": "notifications/progress",
                    "params": .compact([
                        "progressToken": token,
                        "progress": .int(completed),
                        "total": .int(total),
                        "message": message.map(JSONValue.string) ?? .null,
                    ]),
                ]))
            }
        }
        let result = await provider.callTool(name: name, arguments: arguments) { completed, total, message in
            feed.yield((completed, total, message))
        }
        feed.finish()
        await sender.value
        return result
    }

    // MARK: Sending

    private func respond(id: RequestID, result: JSONValue) async {
        await write(["jsonrpc": "2.0", "id": id.json, "result": result])
    }

    private func respond(id: RequestID, error: MCPError) async {
        await write(["jsonrpc": "2.0", "id": id.json, "error": ["code": .int(error.code), "message": .string(error.message)]])
    }

    private func write(_ message: JSONValue) async {
        do {
            try await transport.send(message.data())
        } catch {
            Log.ipc.error("Could not write an MCP message: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// A JSON-RPC request id: a string or an integer (or null in error responses).
enum RequestID: Hashable, Sendable {
    case string(String)
    case int(Int)
    case null

    init?(_ value: JSONValue) {
        switch value {
        case .string(let string): self = .string(string)
        case .int(let int): self = .int(int)
        default: return nil
        }
    }

    var json: JSONValue {
        switch self {
        case .string(let string): .string(string)
        case .int(let int): .int(int)
        case .null: .null
        }
    }
}
