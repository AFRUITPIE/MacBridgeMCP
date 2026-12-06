public import Foundation
public import MacBridgeCore

/// macOS privacy permission for an integration.
public enum PermissionState: String, Sendable, Codable {
    case authorized
    case limited
    case writeOnly = "write_only"
    case denied
    case restricted
    case notDetermined = "not_determined"
    /// Mail and Notes: Automation permission can only be checked while the app runs.
    case appNotRunning = "app_not_running"
    case unavailable

    public var isUsable: Bool { self == .authorized || self == .limited }

    public var label: String {
        switch self {
        case .authorized: String(localized: "Allowed")
        case .limited: String(localized: "Limited access")
        case .writeOnly: String(localized: "Add-only access")
        case .denied: String(localized: "Denied")
        case .restricted: String(localized: "Restricted by policy")
        case .notDetermined: String(localized: "Not yet requested")
        case .appNotRunning: String(localized: "Checked when the app is running")
        case .unavailable: String(localized: "Unavailable")
        }
    }
}

/// A resource the user can choose to share: a calendar, list, account, folder,
/// mailbox, album, or conversation.
public struct ShareableResource: Identifiable, Hashable, Sendable {
    public var id: String
    public var title: String
    /// Usually the account name, so resources with the same name can be told apart.
    /// Empty when there's only one group and a name would add nothing.
    public var group: String
    public var detail: String?
    /// The parent resource, for hierarchies (Notes folders, Mail mailboxes).
    public var parentID: String?
    public var isReadOnly: Bool

    public init(id: String, title: String, group: String, detail: String? = nil, parentID: String? = nil, isReadOnly: Bool = false) {
        self.id = id
        self.title = title
        self.group = group
        self.detail = detail
        self.parentID = parentID
        self.isReadOnly = isReadOnly
    }
}

/// A problem the user can fix, reported by `macbridge_status` and Settings.
public struct Issue: Sendable, Equatable {
    public var message: String
    public var remedy: String

    public init(message: String, remedy: String) {
        self.message = message
        self.remedy = remedy
    }

    var json: JSONValue { ["message": .string(message), "remedy": .string(remedy)] }
}

/// One integration as Settings and the status tool see it.
public protocol IntegrationService: Sendable {
    var integration: Integration { get }
    var tools: [ToolDefinition] { get }
    /// The System Settings pane to open when permission is denied.
    var privacySettingsURL: URL { get }
    func permission() async -> PermissionState
    /// Shows the macOS prompt if needed. Called when the user turns the integration on.
    func requestPermission() async -> PermissionState
    /// Everything the user could share, for the Settings picker.
    func resources() async throws -> [ShareableResource]
    /// Problems beyond permission, such as a missing Apple Music subscription.
    func additionalIssues() async -> [Issue]
}

extension IntegrationService {
    public func additionalIssues() async -> [Issue] { [] }
}

/// Opens a pane of System Settings › Privacy & Security.
public func privacySettingsURL(_ anchor: String) -> URL {
    URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)")!
}

extension PermissionState {
    /// The error a tool returns when permission blocks it.
    public func error(for integration: Integration) -> ToolError {
        let name = integration.displayName
        switch self {
        case .notDetermined:
            return ToolError(
                .permissionNotDetermined,
                "macOS hasn't granted MacBridgeMCP access to \(name) yet.",
                remedy: "Ask the user to open MacBridgeMCP Settings › \(name) and turn it off and on to show the permission prompt."
            )
        case .writeOnly:
            return ToolError(
                .permissionDenied,
                "MacBridgeMCP only has add-only access to \(name).",
                remedy: "Ask the user to choose Full Access for MacBridgeMCP in System Settings › Privacy & Security › \(name)."
            )
        case .restricted:
            return ToolError(.permissionDenied, "Access to \(name) is restricted by a device policy.", remedy: "Contact the Mac's administrator.")
        case .unavailable:
            return ToolError(.unsupported, "\(name) isn't available on this Mac.")
        default:
            return ToolError(
                .permissionDenied,
                "macOS denied MacBridgeMCP access to \(name).",
                remedy: "Ask the user to allow MacBridgeMCP in System Settings › Privacy & Security › \(name)."
            )
        }
    }

    /// Throws unless the integration can be used. Automation-based integrations
    /// report `appNotRunning` and find out on the first Apple Event instead.
    public func require(for integration: Integration) throws(ToolError) {
        guard isUsable || self == .appNotRunning else { throw error(for: integration) }
    }
}
