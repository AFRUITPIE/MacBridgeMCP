import Foundation
import os
import SQLite3
import Testing
@testable import MacBridgeMCP

// MARK: - Mock AppleScript Runner (Never launches Notes.app or Mail.app!)

private final class FakeAppleScriptRunner: AppleScriptRunning {
    typealias Handler = @Sendable (String, [NSAppleEventDescriptor]) throws -> NSAppleEventDescriptor

    private let status: AppleScriptHost.AutomationStatus
    private let handler: Handler

    init(status: AppleScriptHost.AutomationStatus = .authorized, handler: @escaping Handler) {
        self.status = status
        self.handler = handler
    }

    func call(_ name: String, _ args: [NSAppleEventDescriptor]) async throws -> NSAppleEventDescriptor {
        try handler(name, args)
    }

    func automationStatus(prompt: Bool) async -> AppleScriptHost.AutomationStatus {
        status
    }
}

// MARK: - Fake Photos Backend (Never touches real PhotoKit!)

private final class FakePhotosBackend: PhotosBackend {
    struct State: Sendable {
        var permission: PermissionState = .authorized
        var albums: [PhotoAlbumInfo] = []
        var assets: [PhotoAssetInfo] = []
        var albumMembers: [String: [String]] = [:]
        var visionResults: [String: PhotoVision.Result] = [:]
        var jpegData: Data = Data([0xFF, 0xD8, 0xFF, 0xD9])
        var addBatches: [[String]] = []
        var deleteOutcome: PhotoConfirmedChangeOutcome = .succeeded
    }

    let state: OSAllocatedUnfairLock<State>

    init(_ initial: State = State()) {
        self.state = OSAllocatedUnfairLock(initialState: initial)
    }

    func permission() async -> PermissionState { state.withLock(\.permission) }
    func requestPermission() async -> PermissionState { state.withLock(\.permission) }
    func albums() async throws -> [PhotoAlbumInfo] { state.withLock(\.albums) }
    func album(id: String) async throws -> PhotoAlbumInfo? { state.withLock { $0.albums.first { $0.id == id } } }

    func assets(in albumID: String?, criteria: PhotoSearchCriteria, sharedAlbumIDs: Set<String>?) async throws -> [PhotoAssetInfo] {
        state.withLock { state in
            state.assets.filter { asset in
                if let albumID, !(state.albumMembers[albumID]?.contains(asset.id) ?? false) { return false }
                if let sharedAlbumIDs, !asset.albumIDs.contains(where: { sharedAlbumIDs.contains($0) }) { return false }
                if let after = criteria.createdAfter, let date = asset.creationDate, date < after { return false }
                if let before = criteria.createdBefore, let date = asset.creationDate, date >= before { return false }
                if let type = criteria.mediaType, asset.mediaType != type { return false }
                if criteria.favoritesOnly, !asset.isFavorite { return false }
                return true
            }
        }
    }

    func assets(ids: [String]) async throws -> [PhotoAssetInfo] {
        let idSet = Set(ids)
        return state.withLock { $0.assets.filter { idSet.contains($0.id) } }
    }

    func albumAssetIDs(albumID: String) async throws -> Set<String> {
        state.withLock { Set($0.albumMembers[albumID] ?? []) }
    }

    func albumAssetCount(albumID: String) async throws -> Int {
        state.withLock { $0.albumMembers[albumID]?.count ?? 0 }
    }

    func assetAlbumSummaries(assetID: String) async throws -> [(id: String, name: String)] {
        state.withLock { state in
            guard let asset = state.assets.first(where: { $0.id == assetID }) else { return [] }
            return asset.albumIDs.compactMap { aid in
                state.albums.first { $0.id == aid }.map { ($0.id, $0.title) }
            }
        }
    }

    func imageJPEG(assetID: String, maxPixels: Int) async -> Data? {
        state.withLock(\.jpegData)
    }

    func analyze(
        assetIDs: [String],
        options: PhotoVision.Options,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> [String: PhotoVision.Result] {
        progress(assetIDs.count, assetIDs.count)
        return state.withLock { state in
            var out: [String: PhotoVision.Result] = [:]
            for id in assetIDs {
                if let result = state.visionResults[id] { out[id] = result }
            }
            return out
        }
    }

    func createAlbum(name: String) async throws -> PhotoAlbumInfo {
        state.withLock { state in
            let album = PhotoAlbumInfo(
                id: "alb-new-\(state.albums.count + 1)",
                title: name,
                isSmart: false,
                estimatedAssetCount: 0,
                canAddContent: true,
                canDelete: true
            )
            state.albums.append(album)
            return album
        }
    }

    func addAssets(ids: [String], toAlbum albumID: String) async throws {
        state.withLock { state in
            state.addBatches.append(ids)
            state.albumMembers[albumID, default: []].append(contentsOf: ids)
        }
    }

    func setFavorite(assetID: String, favorite: Bool) async throws -> PhotoAssetInfo {
        try state.withLock { state in
            guard let idx = state.assets.firstIndex(where: { $0.id == assetID }) else {
                throw ToolError.stale("The photo")
            }
            let old = state.assets[idx]
            let updated = PhotoAssetInfo(
                id: old.id,
                mediaType: old.mediaType,
                creationDate: old.creationDate,
                modificationDate: old.modificationDate,
                pixelWidth: old.pixelWidth,
                pixelHeight: old.pixelHeight,
                isFavorite: favorite,
                duration: old.duration,
                location: old.location,
                isScreenshot: old.isScreenshot,
                isLivePhoto: old.isLivePhoto,
                isHidden: old.isHidden,
                filename: old.filename,
                albumIDs: old.albumIDs
            )
            state.assets[idx] = updated
            return updated
        }
    }

    func deleteAssets(ids: [String], timeout: Duration) async -> PhotoConfirmedChangeOutcome {
        state.withLock { state in
            if case .succeeded = state.deleteOutcome {
                let idSet = Set(ids)
                state.assets.removeAll { idSet.contains($0.id) }
            }
            return state.deleteOutcome
        }
    }

    func deleteAlbum(id: String, timeout: Duration, onSuccess: @escaping @Sendable () -> Void) async -> PhotoConfirmedChangeOutcome {
        let outcome = state.withLock { state -> PhotoConfirmedChangeOutcome in
            if case .succeeded = state.deleteOutcome {
                state.albums.removeAll { $0.id == id }
            }
            return state.deleteOutcome
        }
        if case .succeeded = outcome { onSuccess() }
        return outcome
    }
}

// MARK: - Notes Tests

@Suite("Notes Integration (Mocked)")
struct NotesIntegrationTests {
    @Test("notes_search isolates identically named folders across different accounts and excludes Recently Deleted")
    func crossAccountFolderIsolation() async throws {
        let searchedFolderIDs = OSAllocatedUnfairLock<[String]>(initialState: [])

        let runner = FakeAppleScriptRunner { handler, args in
            switch handler {
            case "list_tree":
                // Account A has "Work" (f-a-work) -> child "Secret" (f-a-secret) + "Recently Deleted"
                // Account B has "Work" (f-b-work)
                let acctA = NSAppleEventDescriptor.list([
                    .str("acct-a"),
                    .str("iCloud"),
                    .list([
                        .list([.str("f-a-work"), .str("Work"), .str("")]),
                        .list([.str("f-a-secret"), .str("Secret"), .str("f-a-work")]),
                        .list([.str("f-a-deleted"), .str("Recently Deleted"), .str("")]),
                    ]),
                ])
                let acctB = NSAppleEventDescriptor.list([
                    .str("acct-b"),
                    .str("On My Mac"),
                    .list([
                        .list([.str("f-b-work"), .str("Work"), .str("")]),
                    ]),
                ])
                return .list([acctA, acctB])
            case "search_notes":
                let ids = args[0].items.compactMap(\.text)
                searchedFolderIDs.withLock { $0 = ids }
                return .list([])
            default:
                return .list([])
            }
        }

        let provider = NotesProvider(host: runner)
        var grants = Grants()
        grants[.notes].enabled = true
        grants[.notes].selected = ["account:acct-a", "account:acct-b"]
        let ctx = TestHarness.makeContext(grants: grants)

        // Recently Deleted must never appear in notes_list_folders.
        let folders = try await TestHarness.call(provider: provider, tool: "notes_list_folders", context: ctx)
        let folderIDs = (folders.structured?["folders"]?.arrayValue ?? []).compactMap { $0["id"]?.stringValue }
        #expect(!folderIDs.contains("f-a-deleted"))

        // Regression test: scoping to Account B's "Work" must NOT include Account A's "Work / Secret".
        _ = try await TestHarness.call(
            provider: provider,
            tool: "notes_search",
            args: ["folder_id": "f-b-work"],
            context: ctx
        )
        #expect(searchedFolderIDs.withLock { $0 } == ["f-b-work"])
    }

    @Test("notes_append rejects unsafe HTML and maps concurrent-edit error 1003 to conflict")
    func appendSafetyAndErrorMapping() async throws {
        #expect(NotesProvider.unsafeReason("<div><table><tr><td>1</td></tr></table></div>", attachments: 0) != nil)
        #expect(NotesProvider.unsafeReason("<div><ul><li>item</li></ul></div>", attachments: 0) != nil)
        #expect(NotesProvider.unsafeReason("<div>Plain</div>", attachments: 2) != nil)
        #expect(NotesProvider.unsafeReason("<div><b>Safe</b> text</div>", attachments: 0) == nil)

        // Error 1003 from NotesScript.set_body must map to .conflict.
        let err = AppleScriptHost.mapError(
            [NSAppleScript.errorNumber: 1003, NSAppleScript.errorMessage: "The note changed while appending"] as NSDictionary,
            appName: "Notes"
        )
        #expect(err.code == .conflict)
    }
}

// MARK: - Mail Tests

@Suite("Mail Integration (Mocked)")
struct MailIntegrationTests {
    @Test("Mail mailbox keys escape slashes without collision and search sorts accurately across DST transitions")
    func mailboxSlashSafetyAndDSTSort() async throws {
        let mbSlash = MailProvider.Mailbox(accountID: "a1", accountName: "iCloud", path: ["2025/2026"])
        let mbNested = MailProvider.Mailbox(accountID: "a1", accountName: "iCloud", path: ["2025", "2026"])
        #expect(mbSlash.key != mbNested.key)

        // 2026-11-01 in America/New_York (EDT -04:00 -> EST -05:00):
        // 01:30-04:00 is 05:30Z (OLDER), 01:15-05:00 is 06:15Z (NEWER),
        // even though lexicographical string "01:30-04:00" > "01:15-05:00"!
        let olderEDT = try DateCodec.instant("2026-11-01T01:30:00-04:00", field: "d1", tz: .gmt)
        let newerEST = try DateCodec.instant("2026-11-01T01:15:00-05:00", field: "d2", tz: .gmt)
        #expect(newerEST > olderEDT)

        let runner = FakeAppleScriptRunner { handler, _ in
            switch handler {
            case "list_tree":
                return .list([
                    .list([
                        .str("a1"),
                        .str("iCloud"),
                        .list([
                            .list([.str("INBOX")]),
                            .list([.str("2025/2026")]),
                            .list([.str("2025"), .str("2026")]),
                        ]),
                    ]),
                ])
            case "search":
                return .list([
                    .list([.int(10), .int(20)]),
                    .list([.date(olderEDT), .date(newerEST)]),
                ])
            case "details":
                return .list([
                    .list([.int(10), .str("<m10>"), .str("a@test"), .str("Older EDT"), .date(olderEDT), .bool(true)]),
                    .list([.int(20), .str("<m20>"), .str("b@test"), .str("Newer EST"), .date(newerEST), .bool(false)]),
                ])
            default:
                return .list([])
            }
        }

        let provider = MailProvider(host: runner)
        var grants = Grants()
        grants[.mail].enabled = true
        grants[.mail].selected = [
            MailProvider.Mailbox.key(accountID: "a1", path: ["INBOX"]),
            mbSlash.key,
        ]
        let ctx = TestHarness.makeContext(grants: grants)

        // Sharing "2025/2026" must NOT share nested ["2025", "2026"].
        #expect(provider.isShared(mbSlash, grants[.mail]) == true)
        #expect(provider.isShared(mbNested, grants[.mail]) == false)

        // Regression test: DST sort must place newerEST (01:15-05:00) BEFORE olderEDT (01:30-04:00).
        let search = try await TestHarness.call(
            provider: provider,
            tool: "mail_search_messages",
            args: ["time_zone": "America/New_York"],
            context: ctx
        )
        #expect(search.isError == false)
        let messages = try #require(search.structured?["messages"]?.arrayValue)
        #expect(messages.count == 2)
        #expect(messages[0]["subject"]?.stringValue == "Newer EST")
        #expect(messages[1]["subject"]?.stringValue == "Older EDT")
    }
}

// MARK: - Photos Tests

@Suite("Photos Integration (Mocked)")
struct PhotosIntegrationTests {
    private func makeFixture() -> (PhotosProvider, FakePhotosBackend, ToolContext) {
        let albumTrips = PhotoAlbumInfo(id: "alb-trips", title: "Trips", isSmart: false, estimatedAssetCount: 2, canAddContent: true, canDelete: true)
        let albumPrivate = PhotoAlbumInfo(id: "alb-private", title: "Private", isSmart: false, estimatedAssetCount: 1, canAddContent: true, canDelete: true)
        let t1 = Date(timeIntervalSince1970: 1_796_000_000)
        let t2 = t1.addingTimeInterval(3)

        let assets = [
            PhotoAssetInfo(
                id: "p1", mediaType: "photo", creationDate: t1, modificationDate: t1,
                pixelWidth: 4000, pixelHeight: 3000, isFavorite: false, duration: 0,
                location: PhotoCoordinate(latitude: 37.7749, longitude: -122.4194),
                isScreenshot: false, isLivePhoto: false, isHidden: false, filename: "IMG_1.HEIC",
                albumIDs: ["alb-trips"]
            ),
            PhotoAssetInfo(
                id: "p2", mediaType: "photo", creationDate: t2, modificationDate: t2,
                pixelWidth: 4000, pixelHeight: 3000, isFavorite: true, duration: 0,
                location: PhotoCoordinate(latitude: 37.7750, longitude: -122.4195),
                isScreenshot: false, isLivePhoto: false, isHidden: false, filename: "IMG_2.HEIC",
                albumIDs: ["alb-trips"]
            ),
            PhotoAssetInfo(
                id: "p-secret", mediaType: "photo", creationDate: t1, modificationDate: t1,
                pixelWidth: 1000, pixelHeight: 1000, isFavorite: false, duration: 0,
                location: nil, isScreenshot: false, isLivePhoto: false, isHidden: false,
                filename: "SECRET.HEIC", albumIDs: ["alb-private"]
            ),
        ]

        var vision: [String: PhotoVision.Result] = [:]
        vision["p1"] = PhotoVision.Result(
            json: ["quality_score": 0.4], fingerprint: [1.0, 0.0, 0.0], quality: 0.4, isUtility: false
        )
        vision["p2"] = PhotoVision.Result(
            json: ["quality_score": 0.85], fingerprint: [0.98, 0.05, 0.0], quality: 0.85, isUtility: false
        )

        let backend = FakePhotosBackend(.init(
            albums: [albumTrips, albumPrivate],
            assets: assets,
            albumMembers: ["alb-trips": ["p1", "p2"], "alb-private": ["p-secret"]],
            visionResults: vision
        ))
        let provider = PhotosProvider(backend: backend)
        var grants = Grants()
        grants[.photos].enabled = true
        grants[.photos].writesEnabled = true
        grants[.photos].options = [GrantOption.deletions]
        grants[.photos].selected = ["album:alb-trips"]
        return (provider, backend, TestHarness.makeContext(grants: grants))
    }

    @Test("Photos enforces location opt-in, numeric bounds, album isolation, similarity clustering, and batch dedup")
    func photosComprehensive() async throws {
        let (provider, backend, ctx) = makeFixture()

        // Location search must fail when include_location option is off.
        let locDenied = try await TestHarness.call(
            provider: provider,
            tool: "photos_search",
            args: ["near_latitude": 37.77, "near_longitude": -122.41],
            context: ctx
        )
        #expect(locDenied.errorCode == "unsupported")

        // Enable location opt-in, then verify negative radius_km is rejected.
        ctx.grantStore.update(.photos) { grant in
            var opts = grant.options ?? []
            opts.insert(PhotosProvider.includeLocationOption)
            grant.options = opts
        }
        let badRadius = try await TestHarness.call(
            provider: provider,
            tool: "photos_search",
            args: ["near_latitude": 37.77, "near_longitude": -122.41, "radius_km": -5],
            context: ctx
        )
        #expect(badRadius.errorCode == "invalid_argument")

        // Unshared photo must be denied.
        let denied = try await TestHarness.call(provider: provider, tool: "photos_get", args: ["photo_id": "p-secret"], context: ctx)
        #expect(denied.errorCode == "not_shared")

        // photos_get with include_image returns an image content block.
        let withImage = try await TestHarness.call(
            provider: provider,
            tool: "photos_get",
            args: ["photo_id": "p1", "include_image": true],
            context: ctx
        )
        #expect(withImage.isError == false)
        #expect(withImage.content.contains { $0["type"]?.stringValue == "image" })

        // photos_find_similar clusters p1 and p2 (taken 3s apart, distance ~0.054 < 0.4).
        let similar = try await TestHarness.call(
            provider: provider,
            tool: "photos_find_similar",
            args: ["album_id": "alb-trips", "include_distances": true],
            context: ctx
        )
        #expect(similar.structured?["total_groups"]?.intValue == 1)

        // Create album auto-shares in injected grantStore and add_to_album deduplicates duplicate photo_ids.
        let createdAlbum = try await TestHarness.call(provider: provider, tool: "photos_create_album", args: ["name": "Picks"], context: ctx)
        let newAlbumID = try #require(createdAlbum.structured?["album"]?["id"]?.stringValue)
        #expect(ctx.grantStore.grant(.photos).selected.contains("album:\(newAlbumID)"))

        let added = try await TestHarness.call(
            provider: provider,
            tool: "photos_add_to_album",
            args: ["album_id": .string(newAlbumID), "photo_ids": ["p1", "p1", "p2"]],
            context: ctx
        )
        #expect(added.structured?["added_count"]?.intValue == 2)
        #expect(added.structured?["skipped_count"]?.intValue == 1)

        // Delete album updates grantStore on confirmation.
        let deleted = try await TestHarness.call(provider: provider, tool: "photos_delete_album", args: ["album_id": .string(newAlbumID)], context: ctx)
        #expect(deleted.structured?["deleted"]?.boolValue == true)
        #expect(!ctx.grantStore.grant(.photos).selected.contains("album:\(newAlbumID)"))
        _ = backend
    }
}

// MARK: - Messages Tests (Temporary SQLite Fixture)

@Suite("Messages Integration (Temporary SQLite Fixture)")
struct MessagesIntegrationTests {
    /// Builds a realistic typedstream NSAttributedString blob for testing both NSString and NSMutableString layouts.
    private static func makeTypedStreamBlob(text: String, mutable: Bool) -> Data {
        var data = Data([4, 11] + Array("streamtyped".utf8))
        data.append(contentsOf: [0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 18])
        data.append(contentsOf: Array("NSAttributedString".utf8))
        data.append(contentsOf: [0x00, 0x84, 0x84, 8])
        data.append(contentsOf: Array("NSObject".utf8))
        data.append(contentsOf: [0x00, 0x85, 0x92, 0x84])
        if mutable {
            data.append(contentsOf: [0x84, 15])
            data.append(contentsOf: Array("NSMutableString".utf8))
            data.append(contentsOf: [0x00])
        } else {
            data.append(contentsOf: [0x84])
        }
        data.append(contentsOf: [0x84, 8])
        data.append(contentsOf: Array("NSString".utf8))
        data.append(contentsOf: [1, 0x94, 0x84, 1, 0x2b])
        let utf8 = Array(text.utf8)
        if utf8.count <= 127 {
            data.append(UInt8(utf8.count))
        } else {
            data.append(0x81)
            data.append(UInt8(utf8.count & 0xFF))
            data.append(UInt8((utf8.count >> 8) & 0xFF))
        }
        data.append(contentsOf: utf8)
        data.append(0x86)
        return data
    }

    @Test("decodeAttributedBody handles both NSString and NSMutableString typedstreams")
    func attributedBodyDecoding() {
        let plainBlob = Self.makeTypedStreamBlob(text: "Hello from NSString!", mutable: false)
        #expect(MessagesStore.decodeAttributedBody(plainBlob) == "Hello from NSString!")

        // Regression test: edited/rich iMessages archive NSMutableString before NSString.
        let mutableBlob = Self.makeTypedStreamBlob(text: "Edited via NSMutableString!", mutable: true)
        #expect(MessagesStore.decodeAttributedBody(mutableBlob) == "Edited via NSMutableString!")

        // Long string (> 127 bytes, 0x81 2-byte length).
        let longText = String(repeating: "a", count: 200)
        let longBlob = Self.makeTypedStreamBlob(text: longText, mutable: true)
        #expect(MessagesStore.decodeAttributedBody(longBlob) == longText)
    }

    @Test("MessagesProvider tools enforce shared conversations and read Int64 timestamps + attributedBody from SQLite fixture")
    func messagesToolsEndToEnd() async throws {
        let dir = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("macbridge-msg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dbURL = dir.appendingPathComponent("chat.db")
        var handle: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &handle) == SQLITE_OK)
        let db = try #require(handle)
        defer { sqlite3_close(db) }

        func exec(_ sql: String) throws {
            if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK {
                throw NSError(domain: "SQLiteFixture", code: Int(sqlite3_errcode(db)))
            }
        }
        try exec("""
            CREATE TABLE chat (guid TEXT, display_name TEXT, chat_identifier TEXT, service_name TEXT);
            CREATE TABLE handle (id TEXT, service TEXT);
            CREATE TABLE chat_handle_join (chat_id INT, handle_id INT);
            CREATE TABLE chat_message_join (chat_id INT, message_id INT);
            CREATE TABLE message (guid TEXT, text TEXT, attributedBody BLOB, date INT, service TEXT, is_from_me INT,
                handle_id INT, is_system_message INT DEFAULT 0, item_type INT DEFAULT 0, associated_message_type INT DEFAULT 0);
            INSERT INTO handle VALUES ('+15550101', 'iMessage');
            INSERT INTO chat VALUES ('iMessage;-;+15550101', 'Alice', '+15550101', 'iMessage'),
                                    ('iMessage;-;+15559999', 'Secret', '+15559999', 'iMessage');
            INSERT INTO chat_handle_join VALUES (1, 1);
            """)

        // Insert a message with NULL text and an NSMutableString attributedBody + 64-bit nanosecond timestamp.
        let blob = Self.makeTypedStreamBlob(text: "Dinner at 7pm?", mutable: true)
        var stmt: OpaquePointer?
        let insertSQL = "INSERT INTO message (guid, text, attributedBody, date, service, is_from_me, handle_id) VALUES ('m-1', NULL, ?, 818000000123456789, 'iMessage', 0, 1);"
        #expect(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK)
        blob.withUnsafeBytes { raw in
            _ = sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
        try exec("INSERT INTO chat_message_join VALUES (1, 1);")

        let store = MessagesStore(url: dbURL)
        let provider = MessagesProvider(store: store, resolveContactNames: { _ in [:] })
        var grants = Grants()
        grants[.messages].enabled = true
        grants[.messages].selected = ["iMessage;-;+15550101"]
        let ctx = TestHarness.makeContext(grants: grants)

        let list = try await TestHarness.call(provider: provider, tool: "messages_list_conversations", context: ctx)
        #expect(list.structured?["conversations"]?.arrayValue?.count == 1)

        // Unshared conversation denied.
        let denied = try await TestHarness.call(
            provider: provider,
            tool: "messages_search",
            args: ["conversation_id": "iMessage;-;+15559999"],
            context: ctx
        )
        #expect(denied.errorCode == "not_shared")

        // Search matches text decoded from attributedBody!
        let search = try await TestHarness.call(
            provider: provider,
            tool: "messages_search",
            args: ["conversation_id": "iMessage;-;+15550101", "query": "Dinner"],
            context: ctx
        )
        let hits = try #require(search.structured?["messages"]?.arrayValue)
        #expect(hits.count == 1)
        let ref = try #require(hits[0]["ref"]?.stringValue)

        // messages_get returns decoded body.
        let full = try await TestHarness.call(provider: provider, tool: "messages_get", args: ["ref": .string(ref)], context: ctx)
        #expect(full.structured?["message"]?["body_available"]?.boolValue == true)
        #expect(full.structured?["message"]?["body"]?.stringValue == "Dinner at 7pm?")
    }
}
