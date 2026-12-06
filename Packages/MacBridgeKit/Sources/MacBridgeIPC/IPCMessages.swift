public import Foundation

/// Names shared by the app, the helper, and the LaunchAgent plist.
public struct IPCServiceNames: Sendable, Equatable {
    /// The app's bundle identifier, such as `com.haydenhong.MacBridgeMCP`.
    public var appIdentifier: String

    public init(appIdentifier: String) {
        self.appIdentifier = appIdentifier
    }

    /// The helper's signing identifier.
    public var helperIdentifier: String { "\(appIdentifier).cli" }
    /// The Mach service vended by the app's LaunchAgent.
    public var machService: String { "\(appIdentifier).xpc" }
    public var agentLabel: String { "\(appIdentifier).agent" }
    public var agentPlistName: String { "\(agentLabel).plist" }

    /// Derives the app identifier from a bundle identifier of the app, helper, or tests.
    public static func fromBundleIdentifier(_ identifier: String?) -> IPCServiceNames {
        var base = identifier ?? "com.haydenhong.MacBridgeMCP"
        for suffix in [".cli", ".tests"] where base.hasSuffix(suffix) {
            base.removeLast(suffix.count)
        }
        return IPCServiceNames(appIdentifier: base)
    }
}

/// Bumped whenever messages change incompatibly. Both sides must match.
public let ipcWireVersion = 4

/// A request from a client (the helper, or a second copy of the app) to the service.
public enum IPCRequest: Codable, Sendable, Equatable {
    /// Must be the first request on a helper connection.
    case openSession(ClientInfo)
    case listTools
    /// `arguments` is a UTF-8 JSON object.
    case callTool(callID: UUID, name: String, arguments: Data)
    case cancelCall(callID: UUID)
    /// Sent by a second copy of the app so the running service opens Settings.
    case showSettings
}

public struct ClientInfo: Codable, Sendable, Equatable {
    public var name: String
    public var version: String
    public var wireVersion: Int

    public init(name: String, version: String, wireVersion: Int = ipcWireVersion) {
        self.name = name
        self.version = version
        self.wireVersion = wireVersion
    }
}

/// The service's reply to an ``IPCRequest``.
public enum IPCResponse: Codable, Sendable, Equatable {
    case sessionOpened(serverVersion: String)
    /// UTF-8 JSON array of MCP `Tool` objects.
    case tools(Data)
    /// UTF-8 JSON MCP `CallToolResult`.
    case toolResult(Data)
    case acknowledged
    case failure(IPCFailure)
}

public struct IPCFailure: Codable, Sendable, Equatable, Error, LocalizedError {
    public enum Code: String, Codable, Sendable {
        case versionMismatch = "version_mismatch"
        case sessionNotOpen = "session_not_open"
        case notPermitted = "not_permitted"
        case badRequest = "bad_request"
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

/// A message the service pushes to a connected helper.
public enum IPCEvent: Codable, Sendable, Equatable {
    case toolsChanged
    case progress(callID: UUID, completed: Int, total: Int, message: String?)
}
