//
//  IPC.swift
//  Shared between MacBridgeMCP.app and the bundled macbridge-mcp executable.
//
//  The executable is a thin MCP-over-stdio front end. Every Apple framework call
//  and Apple Event happens inside the signed app, reached over this XPC interface.
//

import Foundation
import os
import Security

enum MacBridgeIPC {
    static let appBundleIdentifier: String = {
        if let configured = Bundle.main.object(forInfoDictionaryKey: "MacBridgeAppBundleIdentifier") as? String,
           !configured.isEmpty {
            return configured
        }
        let raw = Bundle.main.bundleIdentifier ?? "com.haydenhong.MacBridgeMCP"
        for suffix in [".cli", ".tests"] where raw.hasSuffix(suffix) {
            return String(raw.dropLast(suffix.count))
        }
        return raw
    }()

    static var helperIdentifier: String { "\(appBundleIdentifier).cli" }

    /// Mach service vended by the app when launchd starts it as a LaunchAgent.
    static var machServiceName: String { "\(appBundleIdentifier).xpc" }
    static var agentLabel: String { "\(appBundleIdentifier).agent" }
    static var agentPlistName: String { "\(agentLabel).plist" }

    /// Bumped when the XPC payload format changes incompatibly.
    static let wireVersion = 3

    static func serviceInterface() -> NSXPCInterface {
        NSXPCInterface(with: MacBridgeServiceProtocol.self)
    }

    static func clientInterface() -> NSXPCInterface {
        NSXPCInterface(with: MacBridgeClientProtocol.self)
    }
}

/// Thread-safe one-shot claim flag used to guarantee continuations resume at most once.
final class OnceFlag: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)

    func claim() -> Bool {
        state.withLock { claimed in
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Thin Sendable wrapper for Objective-C types documented as thread-safe by Apple
/// (such as `NSXPCConnection` and `NSXPCListener`) whose SDK headers do not declare `Sendable`.
struct SendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

final class WeakBox<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

/// Exported by the app. Payloads are UTF-8 JSON.
///
/// - `listTools` replies with a JSON array of MCP `Tool` objects (MCP wire format).
/// - `callTool` replies with an MCP `CallToolResult` object (MCP wire format).
/// - The `String?` in each reply is a transport-level failure message; tool-level
///   failures are reported inside the result with `isError: true`.
@objc protocol MacBridgeServiceProtocol {
    /// Registers this connection as a client session. `clientInfo` is
    /// `{"name": String, "version": String, "wireVersion": Int}`.
    func openSession(_ clientInfo: Data, reply: @escaping (Data?, String?) -> Void)
    func listTools(reply: @escaping (Data?, String?) -> Void)
    /// `callID` identifies the call in `toolProgress` updates sent back to the client.
    func callTool(_ name: String, arguments: Data, callID: String, reply: @escaping (Data?, String?) -> Void)
    /// Stops a call the client cancelled. The call still replies, with a cancellation error.
    func cancelCall(_ callID: String)
    /// Used by a second copy of the app (for example, opened from Finder) to hand
    /// off to the launchd-managed instance.
    func activateUserInterface(showSettings: Bool, reply: @escaping () -> Void)
}

/// Exported by each client so the app can push changes into an existing session.
@objc protocol MacBridgeClientProtocol {
    func toolsDidChange()
    /// Progress for a long-running tool call.
    func toolProgress(_ callID: String, completed: Int, total: Int, message: String?)
}

enum CodeSigningIdentity {
    /// The Team ID this process is signed with, or nil if unsigned / ad hoc.
    static func currentTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }

    /// A code-signing requirement matching any of `identifiers` signed by the same
    /// Apple-issued team certificate as this process. Returns nil when this process
    /// has no Team ID, in which case callers must refuse to connect.
    static func requirement(forIdentifiers identifiers: [String]) -> String? {
        guard let team = currentTeamIdentifier(), !identifiers.isEmpty else { return nil }
        let clauses = identifiers.map { "identifier \"\($0)\"" }.joined(separator: " or ")
        return "(\(clauses)) and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }
}
