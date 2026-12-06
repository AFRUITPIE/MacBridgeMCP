import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakeMusicBackend: MusicBackend {
    struct State {
        var permission = PermissionState.authorized
        var subscription = MusicSubscription(canPlayCatalogContent: true, hasCloudLibraryEnabled: true)
        var library: [MusicItem] = []
        var catalog: [MusicItem] = []
        var playlists: [String: [MusicItem]] = [:]
        var editable: Set<String> = []
        var addedToLibrary: [String] = []
        var createdPlaylists: [String] = []
        var addTrackCalls = 0
        var failAddingTracks = false
        var failingLibraryIDs: Set<String> = []
    }

    let state = Mutex(State())

    init(library: [MusicItem] = [], catalog: [MusicItem] = []) {
        state.withLock {
            $0.library = library
            $0.catalog = catalog
        }
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func subscription() async throws -> MusicSubscription { state.withLock(\.subscription) }

    func search(_ term: String, types: [MusicItemType], scope: MusicScope, limit: Int) async throws -> [MusicItem] {
        state.withLock { state in
            let source = scope == .library ? state.library : state.catalog
            return types.flatMap { type in
                source.filter { $0.type == type && ($0.title.localizedCaseInsensitiveContains(term) || ($0.artist?.localizedCaseInsensitiveContains(term) ?? false)) }
            }.prefix(limit).map { $0 }
        }
    }

    func item(id: String, type: MusicItemType, scope: MusicScope) async throws -> MusicItemDetail? {
        state.withLock { state in
            let source = scope == .library ? state.library : state.catalog
            guard let item = source.first(where: { $0.id == id && $0.type == type }) else { return nil }
            let tracks = type == .album ? source.filter { $0.type == .song && $0.album == item.title } : []
            return MusicItemDetail(item: item, description: type == .playlist ? String(repeating: "d", count: 3000) : nil, tracks: tracks)
        }
    }

    func playlistTracks(playlistID: String) async throws -> [MusicItem]? {
        state.withLock { $0.playlists[playlistID] }
    }

    func createPlaylist(name: String, description: String?) async throws -> MusicItem {
        state.withLock { state in
            let id = "p.\(state.createdPlaylists.count + 1)"
            state.createdPlaylists.append(name)
            state.playlists[id] = []
            state.editable.insert(id)
            return MusicItem(id: id, type: .playlist, title: name)
        }
    }

    func canEditPlaylist(id: String) async throws -> Bool { state.withLock { $0.editable.contains(id) } }

    func addTracks(_ trackIDs: [String], toPlaylist playlistID: String) async throws {
        try state.withLock { state in
            state.addTrackCalls += 1
            if state.failAddingTracks { throw ToolError(.internalError, "Apple Music returned 500.") }
            state.playlists[playlistID, default: []] += trackIDs.map { MusicItem(id: $0, type: .song, title: $0) }
        }
    }

    func addToLibrary(id: String, type: MusicItemType) async throws {
        try state.withLock { state in
            if state.failingLibraryIDs.contains(id) { throw ToolError(.notFound, "No catalog item \(id).") }
            state.addedToLibrary.append(id)
        }
    }
}
