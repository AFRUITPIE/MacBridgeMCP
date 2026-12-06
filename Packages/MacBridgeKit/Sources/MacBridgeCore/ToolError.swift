/// A tool failure the assistant can act on.
///
/// `message` says what happened. `remedy` says what the assistant or the user can
/// do next. Messages must never contain the user's personal content beyond what
/// the assistant itself sent (for example, an ID it passed in).
public struct ToolError: Error, Sendable, Equatable {
    public enum Code: String, Sendable, Codable, CaseIterable {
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
        case internalError = "internal_error"
    }

    public var code: Code
    public var message: String
    public var remedy: String?
    public var details: JSONValue?

    public init(_ code: Code, _ message: String, remedy: String? = nil, details: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.remedy = remedy
        self.details = details
    }

    public var json: JSONValue {
        .compact([
            "code": .string(code.rawValue),
            "message": .string(message),
            "remedy": remedy.map(JSONValue.string) ?? .null,
            "details": details ?? .null,
        ])
    }
}

// MARK: - Common errors

extension ToolError {
    public static func invalidArgument(_ message: String, remedy: String? = nil) -> ToolError {
        ToolError(.invalidArgument, message, remedy: remedy)
    }

    public static func notShared(_ what: String, in integration: Integration) -> ToolError {
        ToolError(
            .notShared,
            "\(what) is not shared with MacBridgeMCP.",
            remedy: "Ask the user to share it in MacBridgeMCP Settings › \(integration.displayName), "
                + "or use one returned by a list tool."
        )
    }

    public static func readOnly(_ what: String, in integration: Integration) -> ToolError {
        ToolError(
            .readOnly,
            "\(what) is shared read-only.",
            remedy: integration.supportsWrites
                ? "Ask the user to turn on “Allow changes” in MacBridgeMCP Settings › \(integration.displayName)."
                : "\(integration.displayName) is always read-only in MacBridgeMCP."
        )
    }

    public static func stale(_ what: String) -> ToolError {
        ToolError(.staleReference, "\(what) no longer exists or has moved.", remedy: "Search again for a current reference.")
    }

    public static func notFound(_ what: String) -> ToolError {
        ToolError(.notFound, "\(what) was not found.", remedy: "Search again for a current reference.")
    }

    public static let cancelled = ToolError(.cancelled, "The call was cancelled.")
}
