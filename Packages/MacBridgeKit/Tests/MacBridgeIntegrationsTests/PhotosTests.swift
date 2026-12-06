import Foundation
import MacBridgeCore
@testable import MacBridgeIntegrations
import Synchronization
import Testing

@Suite("Photos")
struct PhotosTests {
    let backend: FakePhotosBackend

    static let albums = [
        PhotoAlbum(id: "trip", title: "Japan Trip", assetCount: 4),
        PhotoAlbum(id: "family", title: "Family", assetCount: 1),
        PhotoAlbum(id: "smart", title: "Recently Added", kind: .smart),
        PhotoAlbum(id: "private", title: "Private"),
    ]

    static let tokyo = PhotoLocation(latitude: 35.6762, longitude: 139.6503)

    static let assets = [
        PhotoAsset(id: "p1", created: Date("2026-10-01T03:00:00Z"), isFavorite: true, location: tokyo, filename: "IMG_1.HEIC", albumIDs: ["trip", "smart"]),
        PhotoAsset(id: "p2", created: Date("2026-10-01T03:00:04Z"), location: PhotoLocation(latitude: 35.68, longitude: 139.65), albumIDs: ["trip"]),
        PhotoAsset(id: "p3", created: Date("2026-10-01T03:00:30Z"), albumIDs: ["trip"]),
        PhotoAsset(id: "v1", mediaType: .video, created: Date("2026-10-02T03:00:00Z"), duration: 12.4, albumIDs: ["trip"]),
        PhotoAsset(id: "s1", created: Date("2026-11-01T03:00:00Z"), isScreenshot: true, albumIDs: ["family"]),
        PhotoAsset(id: "secret", created: Date("2026-11-02T03:00:00Z"), albumIDs: ["private"]),
    ]

    static let vision: [String: VisionResult] = [
        "p1": VisionResult(fields: ["quality_score": 0.8, "labels": ["temple", "sky"]], quality: 0.8, isUtility: false, labels: ["temple", "sky"], faceCount: 0, fingerprint: [0, 0, 0]),
        "p2": VisionResult(fields: ["quality_score": -0.2], quality: -0.2, isUtility: false, labels: ["temple"], faceCount: 2, bestFaceQuality: 0.61, fingerprint: [0.1, 0, 0]),
        "p3": VisionResult(fields: ["quality_score": 0.1], quality: 0.1, isUtility: false, labels: ["dog"], faceCount: 1, fingerprint: [0.15, 0, 0]),
        "s1": VisionResult(fields: ["quality_score": -0.5, "text": "Total $42"], quality: -0.5, isUtility: true, labels: ["document"], text: "Total $42", fingerprint: [5, 5, 5]),
    ]

    init() {
        backend = FakePhotosBackend(albums: Self.albums, assets: Self.assets, vision: Self.vision)
    }

    func harness(_ selected: Set<String> = ["album:trip", "album:family", "album:smart"], location: Bool = false, writes: Bool = true, deletions: Bool = false) -> ToolHarness {
        var grants = Grants()
        grants[.photos] = IntegrationGrant(enabled: true, writesEnabled: writes, deletionsEnabled: deletions, selected: selected, options: location ? [.includeLocation] : [])
        return ToolHarness(tools: PhotosService(backend: backend).tools, grants: grants)
    }

    func ids(_ value: JSONValue?, _ key: String = "photos") -> [String] {
        value?[key]?.arrayValue?.compactMap { $0["photo_id"]?.stringValue } ?? []
    }

    // MARK: Reading

    @Test func listsSharedAlbumsOrAllWithTheWholeLibrary() async {
        let some = await harness().ok("photos_list_albums")
        #expect(some["albums"]?.arrayValue?.compactMap { $0["id"]?.stringValue } == ["trip", "family", "smart"])
        #expect(some["albums"]?[2]?["editable"] == false)
        #expect(some["entire_library_shared"] == false)
        let all = await harness(["library"]).ok("photos_list_albums")
        #expect(all["albums"]?.arrayValue?.count == 4)
    }

    @Test func searchReturnsSharedMetadataNewestFirst() async {
        let harness = harness()
        let result = await harness.ok("photos_search")
        #expect(ids(result) == ["s1", "v1", "p3", "p2", "p1"])
        #expect(result["photos"]?[1]?["duration_seconds"] == 12)
        #expect(result["photos"]?[4]?["location"] == nil, "Locations are withheld by default")
        #expect(ids(await harness.ok("photos_search", ["media_type": "video"])) == ["v1"])
        #expect(ids(await harness.ok("photos_search", ["favorites_only": true])) == ["p1"])
        #expect(ids(await harness.ok("photos_search", ["screenshots": "exclude", "album_id": "family"])) == [])
        let october = await harness.ok("photos_search", ["created_after": "2026-10-01", "created_before": "2026-10-30"])
        #expect(ids(october) == ["v1"])
        #expect(await harness.errorCode("photos_search", ["album_id": "private"]) == "not_shared")
        #expect(ids(await self.harness(["library"]).ok("photos_search")).first == "secret")
    }

    @Test func locationNeedsTheOptIn() async {
        #expect(await harness().errorCode("photos_search", ["near_latitude": 35.67, "near_longitude": 139.65]) == "unsupported")
        let harness = harness(location: true)
        let near = await harness.ok("photos_search", ["near_latitude": 35.6762, "near_longitude": 139.6503, "radius_km": 0.5])
        #expect(ids(near) == ["p2", "p1"])
        #expect(near["photos"]?[1]?["location"] == ["latitude": 35.676, "longitude": 139.65])
        #expect(await harness.errorCode("photos_search", ["near_latitude": 35.67]) == "invalid_argument")
    }

    @Test func getReturnsAnImageOnRequest() async throws {
        let harness = harness()
        let plain = await harness.call("photos_get", ["photo_id": "p1"])
        #expect(plain["content"]?.arrayValue?.contains { $0["type"] == "image" } == false)
        #expect(plain["structuredContent"]?["photo"]?["albums"] == [["id": "trip", "title": "Japan Trip"], ["id": "smart", "title": "Recently Added"]])
        let withImage = await harness.call("photos_get", ["photo_id": "p1", "include_image": true])
        let image = try #require(withImage["content"]?.arrayValue?.first { $0["type"] == "image" })
        #expect(image["mimeType"] == "image/jpeg")
        await harness.ok("photos_get", ["photo_id": "p1", "include_image": true, "image_size": 10_000])
        #expect(backend.state.withLock(\.jpegRequests) == [1568, nil], "A size at or above the original is full resolution")
        #expect(await harness.errorCode("photos_get", ["photo_id": "secret"]) == "not_shared")
        #expect(await harness.errorCode("photos_get", ["photo_id": "gone"]) == "not_found")
    }

    // MARK: Vision

    @Test func analyzeFiltersAndSorts() async throws {
        let harness = harness()
        let progress = Counter()
        let result = await harness.runner.call("photos_analyze", arguments: ["album_id": "trip", "sort": "quality_high"]) { _, _, _ in progress.increment() }
        let structured = try #require(result["structuredContent"])
        #expect(ids(structured, "results") == ["p1", "p3", "p2"], "Videos are skipped; best first")
        #expect(structured["results"]?[0]?["labels"] == ["temple", "sky"])
        #expect(structured["analyzed_count"] == 3)
        #expect(progress.count == 3)

        #expect(ids(await harness.ok("photos_analyze", ["album_id": "trip", "label": "dog"]), "results") == ["p3"])
        #expect(ids(await harness.ok("photos_analyze", ["album_id": "trip", "min_faces": 1, "sort": "oldest"]), "results") == ["p2", "p3"])
        #expect(ids(await harness.ok("photos_analyze", ["photo_ids": ["s1"], "utility": "only", "text_contains": "total"]), "results") == ["s1"])
    }

    @Test func analyzeScopeRules() async {
        let harness = harness()
        #expect(await harness.errorCode("photos_analyze") == "invalid_argument")
        #expect(await harness.errorCode("photos_analyze", ["photo_ids": ["p1"], "album_id": "trip"]) == "invalid_argument")
        #expect(await harness.errorCode("photos_analyze", ["photo_ids": ["secret"]]) == "not_shared")
        let skipped = await harness.ok("photos_analyze", ["photo_ids": ["p1", "v1", "gone"]])
        #expect(skipped["not_found"] == ["gone"])
        #expect(skipped["skipped_not_photos"] == ["v1"])
        #expect(!backend.state.withLock(\.analyzedIDs).contains("secret"))
    }

    @Test func findsNearDuplicatesWithinTheTimeWindow() async {
        let harness = harness()
        let windowed = await harness.ok("photos_find_similar", ["album_id": "trip", "include_distances": true])
        // p1–p2 are 4 s apart and close; p3 is close but 30 s later, outside the 10 s window.
        #expect(windowed["groups"]?.arrayValue?.count == 1)
        #expect(ids(windowed["groups"]?[0]) == ["p1", "p2"])
        #expect(windowed["groups"]?[0]?["photos"]?[1]?["best_face_quality"] == 0.61)
        #expect(windowed["groups"]?[0]?["distances"]?[0]?["distance"] == 0.1)

        let explicit = await harness.ok("photos_find_similar", ["photo_ids": ["p1", "p2", "p3", "s1"]])
        #expect(ids(explicit["groups"]?[0]) == ["p1", "p2", "p3"], "Explicit sets compare every pair")
    }

    @Test func groupingIsTransitiveAndNewestFirst() {
        let base = Date("2026-01-01T00:00:00Z")
        let dates = (0..<5).map { base.addingTimeInterval(Double($0)) }
        let (groups, _) = SimilarityGrouper.group(
            fingerprints: [[0], [0.3], [0.6], [10], [10.1]],
            dates: dates, threshold: 0.35, window: nil
        )
        #expect(groups == [[3, 4], [0, 1, 2]])
        #expect(SimilarityGrouper.distance([3, 4], [0, 0]) == 5)
        #expect(SimilarityGrouper.distance([1], [1, 2]) == .infinity)
    }

    // MARK: Writing

    @Test func createdAlbumsAreSharedAndEditable() async throws {
        let harness = harness()
        let album = await harness.ok("photos_create_album", ["name": "Best of 2026"])
        let id = try #require(album["id"]?.stringValue)
        #expect(harness.grants.grant(for: .photos).selected.contains("album:\(id)"))
        let added = await harness.ok("photos_add_to_album", ["album_id": .string(id), "photo_ids": ["p1", "p2", "p1", "gone"]])
        #expect(added["succeeded_count"] == 2, "Duplicates in the request are added once")
        #expect(added["not_found"] == ["gone"])
        let again = await harness.ok("photos_add_to_album", ["album_id": .string(id), "photo_ids": ["p1"]])
        #expect(again["results"]?[0]?["already_in_album"] == true)
        #expect(backend.state.withLock(\.addCalls) == 2)
    }

    @Test func albumWriteRules() async {
        let harness = harness()
        #expect(await harness.errorCode("photos_add_to_album", ["album_id": "smart", "photo_ids": ["p1"]]) == "read_only")
        #expect(await harness.errorCode("photos_add_to_album", ["album_id": "private", "photo_ids": ["p1"]]) == "not_shared")
        #expect(await harness.errorCode("photos_add_to_album", ["album_id": "trip", "photo_ids": ["secret"]]) == "not_shared")
    }

    @Test func favoritesAreIdempotent() async {
        let harness = harness()
        let result = await harness.ok("photos_set_favorite", ["photo_id": "p2", "favorite": true])
        #expect(result["favorite"] == true)
        #expect(backend.state.withLock { $0.assets.first { $0.id == "p2" }?.isFavorite } == true)
        #expect(await harness.errorCode("photos_set_favorite", ["photo_id": "secret", "favorite": true]) == "not_shared")
    }

    @Test func deletingNeedsTheSwitchAndSharedPhotos() async {
        #expect(await harness().errorCode("photos_delete", ["photo_ids": ["p1"]]) == "read_only")
        let harness = harness(deletions: true)
        #expect(await harness.errorCode("photos_delete", ["photo_ids": ["p1", "secret"]]) == "not_shared")
        #expect(backend.state.withLock(\.deleted).isEmpty, "Nothing is deleted if any photo isn't shared")
        let result = await harness.ok("photos_delete", ["photo_ids": ["p1", "gone"]])
        #expect(result["deleted_count"] == 1)
        #expect(result["not_found"] == ["gone"])
        backend.state.withLock { $0.refuseDeletion = true }
        #expect(await harness.errorCode("photos_delete", ["photo_ids": ["p2"]]) == "conflict")
    }

    @Test func deletingAnAlbumKeepsPhotosAndUnshares() async {
        let harness = harness(deletions: true)
        #expect(await harness.errorCode("photos_delete_album", ["album_id": "smart"]) == "read_only")
        let result = await harness.ok("photos_delete_album", ["album_id": "family"])
        #expect(result["photos_kept"] == true)
        #expect(!harness.grants.grant(for: .photos).selected.contains("album:family"))
    }
}
