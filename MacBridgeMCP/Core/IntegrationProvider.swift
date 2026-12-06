import AppKit
import Foundation
import os

enum PermissionState: String, Sendable {
    case authorized
    case limited
    case writeOnly = "write_only"
    case denied
    case restricted
    case notDetermined = "not_determined"
    case appNotRunning = "unknown_app_not_running"
    case unavailable

    var isUsable: Bool { self == .authorized || self == .limited }

    var label: String {
        switch self {
        case .authorized: "Allowed"
        case .limited: "Limited access"
        case .writeOnly: "Add-only access"
        case .denied: "Denied"
        case .restricted: "Restricted by policy"
        case .notDetermined: "Not yet requested"
        case .appNotRunning: "Checked when the app is running"
        case .unavailable: "Unavailable"
        }
    }
}

/// A shareable resource shown in Settings (a calendar, list, container, folder, mailbox, album).
struct ResourceItem: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    /// Usually the account name, so identically named resources can be told apart.
    let group: String
    var detail: String? = nil
    var depth: Int = 0
    var readOnlySource = false
    /// ID of the parent resource, for hierarchical resources (Notes folders, Mail mailboxes).
    var parentID: String? = nil
}

struct Issue: Sendable {
    let message: String
    let remedy: String
    var json: JSONValue { ["message": .string(message), "remedy": .string(remedy)] }
}

protocol IntegrationProvider: AnyObject, Sendable {
    var integration: Integration { get }
    var tools: [ToolSpec] { get }
    func permission() async -> PermissionState
    /// Shows the macOS prompt if needed. Called when the user enables the integration.
    func requestPermission() async -> PermissionState
    func resources() async throws -> [ResourceItem]
    /// The macOS privacy pane to open when permission is denied.
    var privacySettingsURL: URL { get }
    func permissionError(_ state: PermissionState) -> ToolError
    /// Extra problems beyond permission state (e.g. no subscription).
    func additionalIssues() async -> [Issue]
}

extension IntegrationProvider {
    func additionalIssues() async -> [Issue] { [] }

    func permissionError(_ state: PermissionState) -> ToolError {
        let name = integration.displayName
        switch state {
        case .notDetermined:
            return ToolError(
                .permissionNotDetermined,
                "macOS has not granted MacBridgeMCP access to \(name) yet.",
                remedy: "Ask the user to open MacBridgeMCP Settings › \(name) and turn it off and on to show the permission prompt."
            )
        case .writeOnly:
            return ToolError(
                .permissionDenied,
                "MacBridgeMCP only has add-only access to \(name).",
                remedy: "Ask the user to choose Full Access for MacBridgeMCP in System Settings › Privacy & Security › \(name)."
            )
        case .restricted:
            return ToolError(
                .permissionDenied,
                "Access to \(name) is restricted by a device policy.",
                remedy: "Contact the Mac's administrator."
            )
        default:
            return ToolError(
                .permissionDenied,
                "macOS has denied MacBridgeMCP access to \(name).",
                remedy: "Ask the user to allow MacBridgeMCP in System Settings › Privacy & Security › \(name)."
            )
        }
    }

    func requirePermission() async throws {
        let state = await permission()
        guard state.isUsable || state == .appNotRunning else {
            throw permissionError(state)
        }
    }
}

enum Providers {
    private static let storage = OSAllocatedUnfairLock(initialState: [Integration: any IntegrationProvider]())

    static var all: [Integration: any IntegrationProvider] {
        storage.withLock { $0 }
    }

    static func provider(for integration: Integration) -> (any IntegrationProvider)? {
        storage.withLock { $0[integration] }
    }

    static func register(_ provider: any IntegrationProvider, into registry: ToolRegistry = .shared) {
        storage.withLock { $0[provider.integration] = provider }
        registry.register(provider.tools)
    }

    static func privacyURL(_ anchor: String) -> URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")
            ?? URL(fileURLWithPath: "/System/Applications/System Settings.app")
    }
}
