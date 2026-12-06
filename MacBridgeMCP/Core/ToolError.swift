import Foundation

/// A tool failure the assistant can act on. `message` says what happened;
/// `remedy` says what the user or assistant can do about it.
struct ToolError: Error, Sendable {
    enum Code: String, Sendable {
        case invalidArgument = "invalid_argument"
        case integrationDisabled = "integration_disabled"
        case readOnly = "read_only"
        case notShared = "not_shared"
        case permissionDenied = "permission_denied"
        case permissionNotDetermined = "permission_not_determined"
        case notFound = "not_found"
        case staleReference = "stale_reference"
        case ambiguous = "ambiguous"
        case unsupported = "unsupported"
        case locked = "locked"
        case conflict = "conflict"
        case subscriptionRequired = "subscription_required"
        case appNotAvailable = "app_not_available"
        case automationFailed = "automation_failed"
        case unknownTool = "unknown_tool"
        case cancelled = "cancelled"
        case `internal` = "internal_error"
    }

    let code: Code
    let message: String
    let remedy: String?
    var details: JSONValue?

    init(_ code: Code, _ message: String, remedy: String? = nil, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.remedy = remedy
        self.details = details
    }

    var json: JSONValue {
        .compact([
            "code": .string(code.rawValue),
            "message": .string(message),
            "remedy": .from(remedy),
            "details": details ?? .null,
        ])
    }

    static func invalid(_ message: String) -> ToolError { ToolError(.invalidArgument, message) }

    static func notShared(_ what: String, integration: Integration) -> ToolError {
        ToolError(.notShared,
                  "\(what) is not shared with MacBridgeMCP.",
                  remedy: "Ask the user to share it in MacBridgeMCP Settings › \(integration.displayName), or use one of the resources returned by the list tool.")
    }

    static func readOnly(_ what: String, integration: Integration) -> ToolError {
        ToolError(.readOnly,
                  "\(what) is shared read-only.",
                  remedy: integration.supportsWrites
                    ? "Ask the user to turn on “Allow changes” in MacBridgeMCP Settings › \(integration.displayName)."
                    : "\(integration.displayName) access through MacBridgeMCP is always read-only.")
    }

    static func stale(_ what: String) -> ToolError {
        ToolError(.staleReference,
                  "\(what) no longer exists or has moved.",
                  remedy: "Search again to get a current reference.")
    }
}
