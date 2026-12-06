public import Foundation
public import MacBridgeCore

/// Photos tools over a ``PhotosBackend``. Users share the whole library (`library`)
/// or chosen albums (`album:<id>`). Locations are withheld unless they opt in.
public struct PhotosService: IntegrationService {
    public let backend: any PhotosBackend
    public var integration: Integration { .photos }
    public var privacySettingsURL: URL { MacBridgeIntegrations.privacySettingsURL("Privacy_Photos") }

    static let libraryKey = "library"
    static func albumKey(_ id: String) -> String { "album:\(id)" }
    static let defaultImageSize = 1568
    /// The most photos one analyze or find-similar call processes.
    static let maxScope = 5000
    static let maxBatch = 500

    public init(backend: any PhotosBackend) {
        self.backend = backend
    }

    public func permission() async -> PermissionState { await backend.permission() }
    public func requestPermission() async -> PermissionState { await backend.requestPermission() }

    public func resources() async throws -> [ShareableResource] {
        let albums = try await backend.albums()
        // Albums sit inside the library, so sharing the library covers them all.
        return [ShareableResource(id: Self.libraryKey, title: String(localized: "Entire Photo Library"), group: "")]
            + albums.map {
                ShareableResource(id: Self.albumKey($0.id), title: $0.title, group: "",
                                  detail: $0.assetCount.map { String(localized: "\($0) items") },
                                  parentID: Self.libraryKey, isReadOnly: !$0.isEditable)
            }
    }

    public var tools: [ToolDefinition] {
        [listAlbums, search, get, analyze, findSimilar, createAlbum, addToAlbum, setFavorite, delete, deleteAlbum]
    }

    // MARK: Sharing

    func ready(_ context: ToolContext, _ access: Access) async throws -> IntegrationGrant {
        let grant = try context.require(.photos, access)
        try await backend.permission().require(for: .photos)
        return grant
    }

    static func wholeLibrary(_ grant: IntegrationGrant) -> Bool { grant.selected.contains(libraryKey) }

    static func isShared(album id: String, _ grant: IntegrationGrant) -> Bool {
        wholeLibrary(grant) || grant.selected.contains(albumKey(id))
    }

    static func isShared(_ asset: PhotoAsset, _ grant: IntegrationGrant) -> Bool {
        wholeLibrary(grant) || asset.albumIDs.contains { grant.selected.contains(albumKey($0)) }
    }

    func sharedAlbum(_ id: String, _ grant: IntegrationGrant) async throws -> PhotoAlbum {
        let albums = try await backendCall("Reading albums") { try await backend.albums() }
        guard Self.isShared(album: id, grant) else { throw ToolError.notShared("The album “\(id)”", in: .photos) }
        guard let album = albums.first(where: { $0.id == id }) else { throw ToolError.stale("The album") }
        return album
    }

    func editableAlbum(_ id: String, _ grant: IntegrationGrant) async throws -> PhotoAlbum {
        let album = try await sharedAlbum(id, grant)
        guard album.isEditable else {
            throw ToolError(.readOnly, "“\(album.title)” is a \(album.kind == .smart ? "smart album" : "shared album") and can't be changed.",
                            remedy: "Use one of the user's own albums, or create one with photos_create_album.")
        }
        return album
    }

    /// Shared assets matching `query`, optionally within one album.
    func sharedAssets(_ grant: IntegrationGrant, albumID: String?, query: PhotoQuery) async throws -> [PhotoAsset] {
        var query = query
        if let albumID {
            _ = try await sharedAlbum(albumID, grant)
            query.albumIDs = [albumID]
        } else if !Self.wholeLibrary(grant) {
            let albums = try await backendCall("Reading albums") { try await backend.albums() }
            let shared = Set(albums.map(\.id).filter { grant.selected.contains(Self.albumKey($0)) })
            guard !shared.isEmpty else {
                throw ToolError(.notShared, "No photo albums are shared.", remedy: "Ask the user to choose albums in MacBridgeMCP Settings › Photos.")
            }
            query.albumIDs = shared
        }
        let assets = try await backendCall("Searching photos") { try await backend.assets(query) }
        // The backend already scoped the query; re-check each asset anyway.
        return assets.filter { Self.isShared($0, grant) }
    }

    /// The shared assets among `ids`, and the IDs that don't exist. Throws if any exists but isn't shared.
    func sharedAssets(ids: [String], _ grant: IntegrationGrant) async throws -> (assets: [PhotoAsset], missing: [String]) {
        let found = try await backendCall("Reading photos") { try await backend.assets(ids: ids) }
        let byID = Dictionary(found.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var assets: [PhotoAsset] = []
        var missing: [String] = []
        var seen: Set<String> = []
        for id in ids where seen.insert(id).inserted {
            guard let asset = byID[id] else { missing.append(id); continue }
            guard Self.isShared(asset, grant) else { throw ToolError.notShared("The photo “\(id)”", in: .photos) }
            assets.append(asset)
        }
        return (assets, missing)
    }
}

// MARK: - Output

struct PhotoJSON: Encodable {
    struct Location: Encodable { var latitude: Double; var longitude: Double }
    struct AlbumRef: Encodable { var id: String; var title: String }

    var photoId: String
    var mediaType: PhotoMediaType
    var created: String?
    var width: Int
    var height: Int
    var favorite: Bool
    var durationSeconds: Int?
    var isScreenshot: Bool?
    var location: Location?
    // Details
    var filename: String?
    var modified: String?
    var isLivePhoto: Bool?
    var hidden: Bool?
    var albums: [AlbumRef]?

    init(_ asset: PhotoAsset, grant: IntegrationGrant, zone: TimeZone) {
        photoId = asset.id
        mediaType = asset.mediaType
        created = asset.created.map { DateOutput.instant($0, in: zone) }
        width = asset.pixelWidth
        height = asset.pixelHeight
        favorite = asset.isFavorite
        durationSeconds = asset.mediaType == .video ? Int(asset.duration.rounded()) : nil
        isScreenshot = asset.isScreenshot ? true : nil
        if grant.options.contains(.includeLocation), let location = asset.location {
            // About 100 m of precision is enough to say where a photo was taken.
            self.location = Location(latitude: (location.latitude * 1000).rounded() / 1000, longitude: (location.longitude * 1000).rounded() / 1000)
        }
    }

    init(detail asset: PhotoAsset, albums: [PhotoAlbum], grant: IntegrationGrant, zone: TimeZone) {
        self.init(asset, grant: grant, zone: zone)
        filename = asset.filename
        modified = asset.modified.map { DateOutput.instant($0, in: zone) }
        isLivePhoto = asset.isLivePhoto
        hidden = asset.isHidden
        let byID = Dictionary(albums.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.albums = asset.albumIDs.compactMap { byID[$0] }.filter { PhotosService.isShared(album: $0.id, grant) }.map { AlbumRef(id: $0.id, title: $0.title) }
    }

    var json: JSONValue { (try? JSONValue(encodingSnakeCase: self)) ?? .null }
}
