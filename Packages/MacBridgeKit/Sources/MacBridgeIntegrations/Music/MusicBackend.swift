public import Foundation

/// Access to Apple Music. The live implementation uses MusicKit for reads and the
/// Apple Music API (with MusicKit's tokens) for library writes, which MusicKit
/// doesn't offer on macOS.
public protocol MusicBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func subscription() async throws -> MusicSubscription
    /// Up to `limit` results, grouped by type in the order of `types`.
    func search(_ term: String, types: [MusicItemType], scope: MusicScope, limit: Int) async throws -> [MusicItem]
    func item(id: String, type: MusicItemType, scope: MusicScope) async throws -> MusicItemDetail?
    /// A playlist's tracks in order, or `nil` if there's no such playlist.
    func playlistTracks(playlistID: String) async throws -> [MusicItem]?
    func createPlaylist(name: String, description: String?) async throws -> MusicItem
    /// Whether the user may add tracks (only playlists they created).
    func canEditPlaylist(id: String) async throws -> Bool
    func addTracks(_ trackIDs: [String], toPlaylist playlistID: String) async throws
    func addToLibrary(id: String, type: MusicItemType) async throws
}

public struct MusicSubscription: Sendable, Equatable {
    public var canPlayCatalogContent: Bool
    public var hasCloudLibraryEnabled: Bool

    public init(canPlayCatalogContent: Bool, hasCloudLibraryEnabled: Bool) {
        self.canPlayCatalogContent = canPlayCatalogContent
        self.hasCloudLibraryEnabled = hasCloudLibraryEnabled
    }
}

public enum MusicScope: String, Sendable, Codable, CaseIterable {
    case library, catalog
}

/// Singular item types, as `music_get_item` takes them.
public enum MusicItemType: String, Sendable, Codable, CaseIterable {
    case song, album, artist, playlist

    /// The plural form used by `music_search`.
    public var plural: String { rawValue + "s" }

    public init?(plural: String) {
        guard plural.hasSuffix("s"), let type = MusicItemType(rawValue: String(plural.dropLast())) else { return nil }
        self = type
    }
}

public struct MusicItem: Sendable, Equatable, Encodable {
    public var id: String
    public var type: MusicItemType
    public var title: String
    public var artist: String?
    public var album: String?
    public var durationSeconds: Int?
    public var releaseDate: String?
    public var trackCount: Int?
    public var genre: String?
    public var explicit: Bool?
    /// The catalog ID of a library item, when Apple Music knows it.
    public var catalogId: String?
    public var url: URL?

    public init(
        id: String, type: MusicItemType, title: String, artist: String? = nil, album: String? = nil, durationSeconds: Int? = nil,
        releaseDate: String? = nil, trackCount: Int? = nil, genre: String? = nil, explicit: Bool? = nil, catalogId: String? = nil, url: URL? = nil
    ) {
        self.id = id
        self.type = type
        self.title = title
        self.artist = artist
        self.album = album
        self.durationSeconds = durationSeconds
        self.releaseDate = releaseDate
        self.trackCount = trackCount
        self.genre = genre
        self.explicit = explicit
        self.catalogId = catalogId
        self.url = url
    }
}

public struct MusicItemDetail: Sendable, Equatable {
    public var item: MusicItem
    public var description: String?
    /// Album tracks, playlist tracks (first page) or an artist's top songs.
    public var tracks: [MusicItem]
    /// An artist's albums.
    public var albums: [MusicItem]

    public init(item: MusicItem, description: String? = nil, tracks: [MusicItem] = [], albums: [MusicItem] = []) {
        self.item = item
        self.description = description
        self.tracks = tracks
        self.albums = albums
    }
}
