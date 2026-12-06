import Foundation
import MacBridgeCore
import Synchronization
public import XPC

/// The client side of the XPC connection to the service.
///
/// One instance is one connection. When it ends (the app quit, or the peer failed
/// the signing check), `onDisconnect` runs once and every pending request fails.
public final class IPCClient: Sendable {
    private let session: UncheckedBox<XPCSession>
    private let disconnected = OnceFlag()

    /// Connects to the app's Mach service. The app must be signed by the same team
    /// with the app's identifier; otherwise XPC cancels the session.
    public convenience init(
        names: IPCServiceNames,
        onEvent: @escaping @Sendable (IPCEvent) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) throws {
        try self.init(onEvent: onEvent, onDisconnect: onDisconnect) { incoming, cancellation in
            try XPCSession(
                machService: names.machService,
                requirement: .isFromSameTeam(andMatchesSigningIdentifier: names.appIdentifier),
                incomingMessageHandler: incoming,
                cancellationHandler: cancellation
            )
        }
    }

    /// Connects to an anonymous in-process listener (tests).
    public convenience init(
        endpoint: XPCEndpoint,
        onEvent: @escaping @Sendable (IPCEvent) -> Void,
        onDisconnect: @escaping @Sendable () -> Void
    ) throws {
        try self.init(onEvent: onEvent, onDisconnect: onDisconnect) { incoming, cancellation in
            try XPCSession(endpoint: endpoint, incomingMessageHandler: incoming, cancellationHandler: cancellation)
        }
    }

    private init(
        onEvent: @escaping @Sendable (IPCEvent) -> Void,
        onDisconnect: @escaping @Sendable () -> Void,
        make: (
            _ incoming: @escaping @Sendable (IPCEvent) -> (any Encodable)?,
            _ cancellation: @escaping @Sendable (XPCRichError) -> Void
        ) throws -> XPCSession
    ) throws {
        let disconnected = self.disconnected
        let session = try make(
            { event in
                onEvent(event)
                return nil
            },
            { _ in
                if disconnected.claim() { onDisconnect() }
            }
        )
        self.session = UncheckedBox(session)
    }

    public var isDisconnected: Bool {
        disconnected.isClaimed
    }

    /// Sends a request and waits for the reply. XPC calls the reply handler exactly
    /// once, with an error if the connection drops first.
    public func send(_ request: IPCRequest) async throws -> IPCResponse {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<IPCResponse, any Error>) in
            do {
                try session.value.send(request) { (result: Result<IPCResponse, any Error>) in
                    continuation.resume(with: result)
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    public func close() {
        session.value.cancel(reason: "Client closed the connection")
    }

    // XPC traps if a session is released without being cancelled.
    deinit {
        session.value.cancel(reason: "Client released the connection")
    }
}

/// A flag that can be claimed once, from any thread.
final class OnceFlag: Sendable {
    private let claimed = Mutex(false)

    /// Returns true for the first caller only.
    func claim() -> Bool {
        claimed.withLock { flag in
            defer { flag = true }
            return !flag
        }
    }

    var isClaimed: Bool { claimed.withLock { $0 } }
}
