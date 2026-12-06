import Foundation
import MacBridgeCore
public import MacBridgeIntegrations
import MusicKit

/// Apple Music through MusicKit's authorization and signed Apple Music API requests.
/// Needs the MusicKit App Service enabled for the app's bundle ID.
public struct LiveMusicBackend: MusicBackend {
    private let api = AppleMusicAPI(
        transport: { request in
            do {
                let response = try await MusicDataRequest(urlRequest: request).response()
                return (response.data, response.urlResponse.statusCode)
            } catch let error as MusicDataRequest.Error {
                return (Data(), error.status)
            } catch let error as MusicTokenRequestError {
                throw ToolError(.permissionDenied, "MusicKit couldn't get a token: \(error.localizedDescription)",
                                remedy: "Check that MacBridgeMCP is allowed in System Settings › Privacy & Security › Media & Apple Music.")
            }
        },
        storefront: { try await MusicDataRequest.currentCountryCode }
    )

    public init() {}

    public func permission() async -> PermissionState { Self.map(MusicAuthorization.currentStatus) }
    public func requestPermission() async -> PermissionState { Self.map(await MusicAuthorization.request()) }

    private static func map(_ status: MusicAuthorization.Status) -> PermissionState {
        switch status {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    public func subscription() async throws -> MacBridgeIntegrations.MusicSubscription {
        let current = try await MusicKit.MusicSubscription.current
        return MacBridgeIntegrations.MusicSubscription(canPlayCatalogContent: current.canPlayCatalogContent, hasCloudLibraryEnabled: current.hasCloudLibraryEnabled)
    }

    public func search(_ term: String, types: [MusicItemType], scope: MusicScope, limit: Int) async throws -> [MacBridgeIntegrations.MusicItem] {
        try await api.search(term, types: types, scope: scope, limit: limit)
    }

    public func item(id: String, type: MusicItemType, scope: MusicScope) async throws -> MusicItemDetail? {
        try await api.item(id: id, type: type, scope: scope)
    }

    public func playlistTracks(playlistID: String) async throws -> [MacBridgeIntegrations.MusicItem]? { try await api.playlistTracks(playlistID: playlistID) }
    public func createPlaylist(name: String, description: String?) async throws -> MacBridgeIntegrations.MusicItem { try await api.createPlaylist(name: name, description: description) }
    public func canEditPlaylist(id: String) async throws -> Bool { try await api.canEditPlaylist(id: id) }
    public func addTracks(_ trackIDs: [String], toPlaylist playlistID: String) async throws { try await api.addTracks(trackIDs, toPlaylist: playlistID) }
    public func addToLibrary(id: String, type: MusicItemType) async throws { try await api.addToLibrary(id: id, type: type) }
}
