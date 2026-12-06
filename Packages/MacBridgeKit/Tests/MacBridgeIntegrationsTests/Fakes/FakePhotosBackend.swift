import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization

final class FakePhotosBackend: PhotosBackend {
    struct State {
        var permission = PermissionState.authorized
        var albums: [PhotoAlbum] = []
        var assets: [PhotoAsset] = []
        var vision: [String: VisionResult] = [:]
        var analyzedIDs: [String] = []
        var deleted: [String] = []
        var deletedAlbums: [String] = []
        var addCalls = 0
        var jpegRequests: [Int?] = []
        var refuseDeletion = false
    }

    let state = Mutex(State())

    init(albums: [PhotoAlbum], assets: [PhotoAsset], vision: [String: VisionResult] = [:]) {
        state.withLock {
            $0.albums = albums
            $0.assets = assets
            $0.vision = vision
        }
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func albums() async throws -> [PhotoAlbum] { state.withLock(\.albums) }

    func assets(_ query: PhotoQuery) async throws -> [PhotoAsset] {
        state.withLock { state in
            state.assets.filter { asset in
                if let albums = query.albumIDs, !asset.albumIDs.contains(where: albums.contains) { return false }
                if let after = query.createdAfter, (asset.created ?? .distantPast) < after { return false }
                if let before = query.createdBefore, (asset.created ?? .distantPast) >= before { return false }
                if let type = query.mediaType, asset.mediaType != type { return false }
                if query.favoritesOnly, !asset.isFavorite { return false }
                return true
            }.sorted { ($0.created ?? .distantPast) > ($1.created ?? .distantPast) }
        }
    }

    func assets(ids: [String]) async throws -> [PhotoAsset] {
        state.withLock { $0.assets.filter { ids.contains($0.id) } }
    }

    func jpeg(assetID: String, maxPixels: Int?) async throws -> Data? {
        state.withLock { $0.jpegRequests.append(maxPixels) }
        return Data([0xFF, 0xD8, 0xFF])
    }

    func analyze(assetIDs: [String], options: VisionOptions, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> [String: VisionResult] {
        let results = state.withLock { state in
            state.analyzedIDs += assetIDs
            return state.vision.filter { assetIDs.contains($0.key) }
        }
        for index in assetIDs.indices { progress(index + 1, assetIDs.count) }
        return results
    }

    func createAlbum(name: String) async throws -> PhotoAlbum {
        state.withLock { state in
            let album = PhotoAlbum(id: "album-new-\(state.albums.count)", title: name)
            state.albums.append(album)
            return album
        }
    }

    func add(assetIDs: [String], toAlbum albumID: String) async throws {
        state.withLock { state in
            state.addCalls += 1
            for index in state.assets.indices where assetIDs.contains(state.assets[index].id) {
                state.assets[index].albumIDs.append(albumID)
            }
        }
    }

    func delete(assetIDs: [String]) async throws {
        try state.withLock { state in
            if state.refuseDeletion { throw ToolError(.conflict, "The user declined to delete the photos.") }
            state.deleted += assetIDs
        }
    }

    func deleteAlbum(id: String) async throws {
        state.withLock { state in
            state.albums.removeAll { $0.id == id }
            state.deletedAlbums.append(id)
        }
    }

    func setFavorite(assetID: String, _ favorite: Bool) async throws {
        state.withLock { state in
            if let index = state.assets.firstIndex(where: { $0.id == assetID }) { state.assets[index].isFavorite = favorite }
        }
    }
}
