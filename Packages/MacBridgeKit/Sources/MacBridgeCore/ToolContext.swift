public import Foundation

/// Clock and locale for a tool call. Injected so tests are deterministic.
public struct ToolEnvironment: Sendable {
    public var now: @Sendable () -> Date
    /// The Mac's time zone, used when the assistant doesn't pass `time_zone`.
    public var timeZone: TimeZone

    public init(now: @escaping @Sendable () -> Date = Date.init, timeZone: TimeZone = .current) {
        self.now = now
        self.timeZone = timeZone
    }
}

/// Reports progress on long operations; forwarded as MCP progress notifications.
public typealias ToolProgressHandler = @Sendable (_ completed: Int, _ total: Int, _ message: String?) -> Void

/// Everything a handler needs besides its arguments.
public struct ToolContext: Sendable {
    public let toolName: String
    /// The arguments as sent, for cursor fingerprints and idempotency hashes.
    public let arguments: [String: JSONValue]
    /// Grants captured when the call started. Every handler re-checks them.
    public let grants: Grants
    public let environment: ToolEnvironment
    public let idempotency: IdempotencyStore
    public let progress: ToolProgressHandler
    /// Where resources created by a tool are shared. `nil` in contexts that can't change grants.
    let grantStore: GrantStore?

    public init(
        toolName: String,
        arguments: [String: JSONValue] = [:],
        grants: Grants,
        environment: ToolEnvironment = ToolEnvironment(),
        idempotency: IdempotencyStore = IdempotencyStore(),
        progress: @escaping ToolProgressHandler = { _, _, _ in },
        grantStore: GrantStore? = nil
    ) {
        self.toolName = toolName
        self.arguments = arguments
        self.grants = grants
        self.environment = environment
        self.idempotency = idempotency
        self.progress = progress
        self.grantStore = grantStore
    }

    /// Shares a resource the tool just created (a list, folder or album), so the
    /// assistant can use it right away. Lists created through MacBridgeMCP are
    /// shared automatically, as Settings explains.
    public func share(_ resourceID: String, in integration: Integration) {
        grantStore?.update(integration) { $0.selected.insert(resourceID) }
    }

    /// Stops sharing a resource the tool just deleted.
    public func unshare(_ resourceID: String, in integration: Integration) {
        grantStore?.update(integration) { $0.selected.remove(resourceID) }
    }

    public var now: Date { environment.now() }

    /// Returns the grant if it allows `access`, otherwise an error explaining which switch to turn on.
    @discardableResult
    public func require(_ integration: Integration, _ access: Access) throws(ToolError) -> IntegrationGrant {
        let grant = grants[integration]
        let name = integration.displayName
        guard grant.enabled else {
            throw ToolError(
                .integrationDisabled,
                "\(name) is turned off in MacBridgeMCP.",
                remedy: "Ask the user to turn on \(name) in MacBridgeMCP Settings."
            )
        }
        if access >= .write, !grant.writesEnabled {
            throw .readOnly(name, in: integration)
        }
        if access == .delete, !grant.deletionsEnabled {
            throw ToolError(
                .readOnly,
                "Deleting is not allowed for \(name).",
                remedy: "Ask the user to turn on deleting in MacBridgeMCP Settings › \(name)."
            )
        }
        return grant
    }

    /// The time zone named by `identifier`, or the Mac's.
    public func timeZone(_ identifier: String?) throws(ToolError) -> TimeZone {
        guard let identifier else { return environment.timeZone }
        guard let zone = TimeZone(identifier: identifier) else {
            throw .invalidArgument("Unknown time zone “\(identifier)”. Use an IANA name such as “Europe/London”.")
        }
        return zone
    }
}
