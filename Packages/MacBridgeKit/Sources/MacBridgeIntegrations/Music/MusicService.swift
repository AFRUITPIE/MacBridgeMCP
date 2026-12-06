public import Foundation
public import MacBridgeCore

/// Apple Music tools over a ``MusicBackend``. The whole library is shared; there's no selection.
public struct MusicService: IntegrationService {
    public let backend: any MusicBackend
    public var integration: Integration { .music }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Media") }

    /// The most results a search fetches; pages are cut from these.
    static let searchWindow = 100
    static let maxTracks = 1000

    public init(backend: any MusicBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }
    public func resources() async throws -> [ShareableResource] { [] }

    public func additionalIssues() async -> [Issue] {
        guard await backend.permission().isUsable else { return [] }
        guard let subscription = try? await backend.subscription() else {
            return [Issue(message: "Couldn't check the Apple Music subscription.", remedy: "Make sure the Mac is online and signed in to Apple Music.")]
        }
        var issues: [Issue] = []
        if !subscription.canPlayCatalogContent {
            issues.append(Issue(
                message: "No active Apple Music subscription. Searching the catalog works; adding songs to the library or playlists doesn't.",
                remedy: "Subscribe to Apple Music to add catalog items."
            ))
        }
        if !subscription.hasCloudLibraryEnabled {
            issues.append(Issue(
                message: "Sync Library is off, so the library can't be read or changed.",
                remedy: "Turn on Music › Settings › General › Sync Library."
            ))
        }
        return issues
    }

    public var tools: [ToolDefinition] {
        [search, getItem, listPlaylistTracks, createPlaylist, addToPlaylist, addToLibrary]
    }

    func ready(_ context: ToolContext, _ access: Access) async throws {
        try context.require(.music, access)
        try await backend.permission().require(for: .music)
    }

    enum Need { case library, catalogToLibrary }

    /// Checks the subscription before an operation that depends on it.
    func requireSubscription(_ need: Need) async throws {
        let subscription = try await backendCall("Checking the Apple Music subscription") { try await backend.subscription() }
        if !subscription.hasCloudLibraryEnabled {
            throw ToolError(.subscriptionRequired, "Sync Library is off, so MacBridgeMCP can't use the music library.",
                            remedy: "Ask the user to turn on Music › Settings › General › Sync Library.")
        }
        if need == .catalogToLibrary, !subscription.canPlayCatalogContent {
            throw ToolError(.subscriptionRequired, "Adding Apple Music catalog items needs an active Apple Music subscription.",
                            remedy: "Tell the user; library items they already own can still be used.")
        }
    }

    static func validIDs(_ ids: [String], argument: String) throws(ToolError) -> [String] {
        var result: [String] = []
        for (index, id) in ids.enumerated() {
            guard let id = id.nonEmpty else { throw .invalidArgument("\(argument)[\(index)] must not be blank.") }
            result.append(id)
        }
        return result
    }
}
