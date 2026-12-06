import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

@Suite("Apple Music")
struct MusicTests {
    let backend: FakeMusicBackend
    let harness: ToolHarness

    static let library = [
        MusicItem(id: "i.1", type: .song, title: "Blue in Green", artist: "Miles Davis", album: "Kind of Blue", durationSeconds: 337, catalogId: "268443097"),
        MusicItem(id: "i.2", type: .song, title: "So What", artist: "Miles Davis", album: "Kind of Blue"),
        MusicItem(id: "l.1", type: .album, title: "Kind of Blue", artist: "Miles Davis", trackCount: 5),
        MusicItem(id: "p.mine", type: .playlist, title: "Focus"),
    ]

    static let catalog = (1...30).map { MusicItem(id: "\(1000 + $0)", type: .song, title: "Blue \($0)", artist: "Various") }
        + [MusicItem(id: "pl.chill", type: .playlist, title: "Blue Chill")]

    static func grants(writes: Bool = true) -> Grants {
        var grants = Grants()
        grants[.music] = IntegrationGrant(enabled: true, writesEnabled: writes)
        return grants
    }

    init() {
        backend = FakeMusicBackend(library: Self.library, catalog: Self.catalog)
        backend.state.withLock {
            $0.playlists = ["p.mine": [Self.library[0]], "pl.chill": Array(Self.catalog.prefix(3)), "p.apple": []]
            $0.editable = ["p.mine"]
        }
        harness = ToolHarness(tools: MusicService(backend: backend).tools, grants: Self.grants())
    }

    @Test func searchesTheLibraryAndCatalog() async throws {
        let library = await harness.ok("music_search", ["query": "blue", "scope": "library", "types": ["songs", "albums"]])
        #expect(library["items"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["i.1", "l.1"])
        #expect(library["items"]?[0]?["duration_seconds"] == 337)
        #expect(library["items"]?[0]?["catalog_id"] == "268443097")

        let catalog = await harness.ok("music_search", ["query": "blue", "scope": "catalog", "limit": 25])
        #expect(catalog["items"]?.arrayValue?.count == 25)
        let cursor = try #require(catalog["next_cursor"]?.stringValue)
        let next = await harness.ok("music_search", ["query": "blue", "scope": "catalog", "limit": 25, "cursor": .string(cursor)])
        #expect(next["items"]?.arrayValue?.count == 5)
        #expect(next["next_cursor"] == nil)
        #expect(await harness.errorCode("music_search", ["query": "blue", "scope": "catalog", "types": ["videos"]]) == "invalid_argument")
        #expect(await harness.errorCode("music_search", ["query": "blue", "scope": "catalog", "limit": 50]) == "invalid_argument")
    }

    @Test func getsAnAlbumWithTracks() async {
        let album = await harness.ok("music_get_item", ["id": "l.1", "type": "album", "scope": "library"])
        #expect(album["item"]?["title"] == "Kind of Blue")
        #expect(album["tracks"]?.arrayValue?.count == 2)
        #expect(await harness.errorCode("music_get_item", ["id": "nope", "type": "song", "scope": "catalog"]) == "not_found")
        let playlist = await harness.ok("music_get_item", ["id": "pl.chill", "type": "playlist", "scope": "catalog"])
        #expect(playlist["description"]?.stringValue?.count == 2000)
    }

    @Test func listsPlaylistTracks() async {
        let tracks = await harness.ok("music_list_playlist_tracks", ["playlist_id": "pl.chill", "limit": 2])
        #expect(tracks["total"] == 3)
        #expect(tracks["tracks"]?.arrayValue?.count == 2)
        #expect(await harness.errorCode("music_list_playlist_tracks", ["playlist_id": "p.missing"]) == "not_found")
    }

    @Test func libraryNeedsSyncLibrary() async {
        backend.state.withLock { $0.subscription.hasCloudLibraryEnabled = false }
        #expect(await harness.errorCode("music_search", ["query": "blue", "scope": "library"]) == "subscription_required")
        // The catalog still works.
        await harness.ok("music_search", ["query": "blue", "scope": "catalog"])
        // Catalog playlists don't need the library either.
        await harness.ok("music_list_playlist_tracks", ["playlist_id": "pl.chill"])
        let issues = await MusicService(backend: backend).additionalIssues()
        #expect(issues.count == 1)
    }

    @Test func createsAPlaylistWithTracks() async {
        let result = await harness.ok("music_create_playlist", ["name": "Road Trip", "track_ids": ["1001", "i.2", "1001"]])
        #expect(result["added_track_count"] == 3)
        let id = result["playlist_id"]?.stringValue ?? ""
        let tracks = backend.state.withLock { $0.playlists[id] }
        #expect(tracks?.map(\.id) == ["1001", "i.2", "1001"], "Order and repeats are kept")
    }

    @Test func playlistCreationResumesWithoutDuplicating() async {
        backend.state.withLock { $0.failAddingTracks = true }
        let args: JSONValue = ["name": "Road Trip", "track_ids": ["1001", "1002"], "idempotency_key": "trip"]
        let first = await harness.ok("music_create_playlist", args)
        #expect(first["failed_count"] == 2)

        backend.state.withLock { $0.failAddingTracks = false }
        let second = await harness.ok("music_create_playlist", args)
        #expect(second["failed_count"] == 0)
        #expect(second["playlist_id"] == first["playlist_id"])
        #expect(backend.state.withLock(\.createdPlaylists) == ["Road Trip"], "Only one playlist was created")
        #expect(backend.state.withLock { $0.playlists[first["playlist_id"]?.stringValue ?? ""]?.count } == 2)
    }

    @Test func addsOnlyToPlaylistsTheUserCreated() async {
        await harness.ok("music_add_to_playlist", ["playlist_id": "p.mine", "track_ids": ["1003"]])
        #expect(backend.state.withLock { $0.playlists["p.mine"]?.map(\.id) } == ["i.1", "1003"])
        #expect(await harness.errorCode("music_add_to_playlist", ["playlist_id": "p.apple", "track_ids": ["1003"]]) == "unsupported")
        #expect(await harness.errorCode("music_add_to_playlist", ["playlist_id": "p.mine", "track_ids": []]) == "invalid_argument")
        #expect(await harness.errorCode("music_add_to_playlist", ["playlist_id": "p.mine", "track_ids": [" "]]) == "invalid_argument")
    }

    @Test func addsCatalogItemsToTheLibrary() async {
        backend.state.withLock { $0.failingLibraryIDs = ["bad"] }
        let result = await harness.ok("music_add_to_library", ["items": [["id": "1001", "type": "song"], ["id": "bad", "type": "album"]]])
        #expect(result["succeeded_count"] == 1)
        #expect(result["failed_count"] == 1)
        #expect(result["results"]?[1]?["error"]?["code"] == "not_found")
        #expect(await harness.errorCode("music_add_to_library", ["items": [["id": "x", "type": "artist"]]]) == "invalid_argument")

        backend.state.withLock { $0.subscription.canPlayCatalogContent = false }
        #expect(await harness.errorCode("music_add_to_library", ["items": [["id": "1001", "type": "song"]]]) == "subscription_required")
    }

    @Test func writesNeedAllowChanges() async {
        let harness = ToolHarness(tools: MusicService(backend: backend).tools, grants: Self.grants(writes: false))
        #expect(harness.runner.listTools().compactMap { $0["name"]?.stringValue } == ["music_search", "music_get_item", "music_list_playlist_tracks"])
        #expect(await harness.errorCode("music_create_playlist", ["name": "X"]) == "read_only")
        #expect(backend.state.withLock(\.createdPlaylists).isEmpty)
    }
}
