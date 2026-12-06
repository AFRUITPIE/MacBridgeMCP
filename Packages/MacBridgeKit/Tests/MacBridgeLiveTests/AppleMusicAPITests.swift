import Foundation
import MacBridgeCore
import MacBridgeIntegrations
@testable import MacBridgeLive
import Synchronization
import Testing

/// Replays canned Apple Music API responses; no network.
final class MusicTransportStub: Sendable {
    let requests = Mutex<[URLRequest]>([])
    let routes: [String: (Int, String)]

    init(_ routes: [String: (Int, String)]) { self.routes = routes }

    var api: AppleMusicAPI {
        AppleMusicAPI(transport: { request in
            self.requests.withLock { $0.append(request) }
            let url = request.url!
            let key = "\(request.httpMethod ?? "GET") \(url.path())"
            let (status, body) = self.routes["\(key)?\(url.query() ?? "")"] ?? self.routes[key] ?? (404, "")
            return (Data(body.utf8), status)
        }, storefront: { "us" })
    }
}

@Suite("Apple Music API")
struct AppleMusicAPITests {
    static let song = #"{"id":"1440","type":"songs","attributes":{"name":"Song","artistName":"Artist","albumName":"Album","durationInMillis":201500,"genreNames":["Pop"],"contentRating":"explicit","url":"https://music.apple.com/us/song/1440"}}"#
    static let librarySong = #"{"id":"i.abc","type":"library-songs","attributes":{"name":"Mine","artistName":"Me","playParams":{"catalogId":"1440"}}}"#

    @Test func searchesCatalogGroupedByType() async throws {
        let stub = MusicTransportStub([
            "GET /v1/catalog/us/search": (200, #"{"results":{"songs":{"data":[\#(Self.song)]},"albums":{"data":[{"id":"9","type":"albums","attributes":{"name":"Album","trackCount":12}}]}}}"#),
        ])
        let items = try await stub.api.search("x", types: [.album, .song], scope: .catalog, limit: 10)
        #expect(items.map(\.id) == ["9", "1440"])
        #expect(items[1].durationSeconds == 202)
        #expect(items[1].explicit == true)
        #expect(items[0].trackCount == 12)
        let query = stub.requests.withLock { $0.first?.url?.query() } ?? ""
        #expect(query.contains("types=albums,songs"))
    }

    @Test func searchesLibraryWithLibraryTypes() async throws {
        let stub = MusicTransportStub(["GET /v1/me/library/search": (200, #"{"results":{"library-songs":{"data":[\#(Self.librarySong)]}}}"#)])
        let items = try await stub.api.search("x", types: [.song], scope: .library, limit: 10)
        #expect(items.first?.type == .song)
        #expect(items.first?.catalogId == "1440")
        #expect(stub.requests.withLock { $0.first?.url?.query() }?.contains("types=library-songs") == true)
    }

    @Test func missingItemsAreNil() async throws {
        let stub = MusicTransportStub([:])
        #expect(try await stub.api.item(id: "nope", type: .album, scope: .catalog) == nil)
        #expect(try await stub.api.playlistTracks(playlistID: "p.missing") == nil)
    }

    @Test func emptyPlaylistHasNoTracks() async throws {
        let stub = MusicTransportStub(["GET /v1/me/library/playlists/p.empty": (200, #"{"data":[{"id":"p.empty","type":"library-playlists","attributes":{"name":"E","canEdit":true}}]}"#)])
        #expect(try await stub.api.playlistTracks(playlistID: "p.empty") == [])
        #expect(try await stub.api.canEditPlaylist(id: "p.empty"))
    }

    @Test func readsCatalogPlaylistTracks() async throws {
        let stub = MusicTransportStub(["GET /v1/catalog/us/playlists/pl.u-1/tracks": (200, #"{"data":[\#(Self.song)]}"#)])
        #expect(try await stub.api.playlistTracks(playlistID: "pl.u-1")?.map(\.id) == ["1440"])
    }

    @Test func addsCatalogAndLibraryTracks() async throws {
        let stub = MusicTransportStub(["POST /v1/me/library/playlists/p.1/tracks": (204, "")])
        try await stub.api.addTracks(["1440", "i.abc"], toPlaylist: "p.1")
        let body = try JSONValue(data: stub.requests.withLock { $0[0].httpBody } ?? Data())
        #expect(body["data"]?[0]?["type"] == "songs")
        #expect(body["data"]?[1]?["type"] == "library-songs")
    }

    @Test func mapsHTTPErrors() async {
        let stub = MusicTransportStub(["POST /v1/me/library": (403, #"{"errors":[{"title":"Forbidden"}]}"#)])
        await #expect(throws: ToolError.self) { try await stub.api.addToLibrary(id: "1440", type: .song) }
        #expect(AppleMusicAPI.error(status: 403, data: Data()).code == .permissionDenied)
        #expect(AppleMusicAPI.error(status: 503, data: Data()).code == .appNotAvailable)
    }

    @Test func recognizesLibraryIDs() {
        #expect(AppleMusicAPI.isLibraryID("i.abc"))
        #expect(AppleMusicAPI.isLibraryID("p.xyz"))
        #expect(!AppleMusicAPI.isLibraryID("1440"))
        #expect(!AppleMusicAPI.isLibraryID("pl.u-123"))
        #expect(AppleMusicAPI.plainText("A &amp; B<br/>C <b>D</b>") == "A & B\nC D")
    }
}
