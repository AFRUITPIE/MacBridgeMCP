import Foundation
import MacBridgeCore

extension MusicService {
    struct SearchInput: ToolInput {
        var query: String
        var scope: MusicScope
        var types: [String]?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable { case query, scope, types, limit, cursor }

        static let schema = Schema.object(nil, [
            "query": .string("Search text: a song, album, artist or playlist name.", minLength: 1, maxLength: 200),
            "scope": .string("library (the user's own music) or catalog (all of Apple Music).", oneOf: MusicScope.allCases.map(\.rawValue)),
            "types": .array(of: .string(nil, oneOf: MusicItemType.allCases.map(\.plural)), "Item types (default songs).", minItems: 1, maxItems: 4),
            "limit": .integer("Maximum results (default 10).", min: 1, max: 25),
            "cursor": .cursor,
        ], required: ["query", "scope"])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "music_search",
            title: "Search music",
            description: "Searches the user's music library or the Apple Music catalog. Results include artist, album and id so different recordings can be told apart.",
            integration: .music,
            access: .read,
            hints: ToolHints(openWorld: true),
            input: SearchInput.self
        ) { input, context in
            try await ready(context, .read)
            guard let query = input.query.nonEmpty else { throw ToolError.invalidArgument("“query” must not be blank.") }
            if input.scope == .library { try await requireSubscription(.library) }
            var types: [MusicItemType] = []
            for name in input.types ?? ["songs"] {
                if let type = MusicItemType(plural: name), !types.contains(type) { types.append(type) }
            }
            let items = try await backendCall("Searching Apple Music") {
                try await backend.search(query, types: types, scope: input.scope, limit: Self.searchWindow)
            }
            let page = try Paging.page(items, cursor: input.cursor, limit: input.limit ?? 10, context: context)
            struct Output: Encodable { var items: [MusicItem]; var nextCursor: String? }
            return try .encoding(Output(items: page.items, nextCursor: page.nextCursor), summary: "\(plural(page.items.count, "result")) in the \(input.scope.rawValue).")
        }
    }

    struct GetInput: ToolInput {
        var id: String
        var type: MusicItemType
        var scope: MusicScope

        enum CodingKeys: String, CodingKey, CaseIterable { case id, type, scope }

        static let schema = Schema.object(nil, [
            "id": .string("The id from music_search.", minLength: 1),
            "type": .string("Item type.", oneOf: MusicItemType.allCases.map(\.rawValue)),
            "scope": .string("Where the id comes from.", oneOf: MusicScope.allCases.map(\.rawValue)),
        ], required: ["id", "type", "scope"])
    }

    var getItem: ToolDefinition {
        ToolDefinition(
            "music_get_item",
            title: "Get music item",
            description: "Returns details for one song, album (with its tracks), artist (with albums and top songs) or playlist from the library or catalog.",
            integration: .music,
            access: .read,
            hints: ToolHints(openWorld: true),
            input: GetInput.self
        ) { input, context in
            try await ready(context, .read)
            if input.scope == .library { try await requireSubscription(.library) }
            let detail = try await backendCall("Reading from Apple Music") { try await backend.item(id: input.id, type: input.type, scope: input.scope) }
            guard let detail else { throw ToolError.notFound("The \(input.type.rawValue)") }
            struct Output: Encodable {
                var item: MusicItem
                var description: String?
                var tracks: [MusicItem]?
                var albums: [MusicItem]?
            }
            let description = TruncatedText(detail.description, limit: 2000)?.text
            return try .encoding(Output(
                item: detail.item, description: description,
                tracks: detail.tracks.isEmpty ? nil : detail.tracks, albums: detail.albums.isEmpty ? nil : detail.albums
            ))
        }
    }

    struct TracksInput: ToolInput {
        var playlistId: String
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case playlistId = "playlist_id"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "playlist_id": .string("A library playlist id from music_search, or a catalog playlist id (starting with “pl.”).", minLength: 1),
            "limit": .limit,
            "cursor": .cursor,
        ], required: ["playlist_id"])
    }

    var listPlaylistTracks: ToolDefinition {
        ToolDefinition(
            "music_list_playlist_tracks",
            title: "List playlist tracks",
            description: "Lists a playlist's tracks in order (paginated). Accepts library playlist ids from music_search and catalog playlist ids (starting with “pl.”).",
            integration: .music,
            access: .read,
            hints: ToolHints(openWorld: true),
            input: TracksInput.self
        ) { input, context in
            try await ready(context, .read)
            if !input.playlistId.hasPrefix("pl.") { try await requireSubscription(.library) }
            let tracks = try await backendCall("Reading the playlist") { try await backend.playlistTracks(playlistID: input.playlistId) }
            guard let tracks else { throw ToolError.notFound("The playlist") }
            let page = try Paging.page(tracks, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var tracks: [MusicItem]; var total: Int; var nextCursor: String? }
            return try .encoding(Output(tracks: page.items, total: page.total, nextCursor: page.nextCursor), summary: "\(plural(page.total, "track")).")
        }
    }

    struct CreatePlaylistInput: ToolInput {
        var name: String
        var description: String?
        var trackIds: [String]?
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name, description
            case trackIds = "track_ids"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "name": .string("Playlist name.", minLength: 1, maxLength: 200),
            "description": .string("Playlist description.", maxLength: 1000),
            "track_ids": .array(of: .string(), "Song ids in order (catalog or library ids from music_search).", maxItems: MusicService.maxTracks),
            "idempotency_key": .idempotencyKey,
        ], required: ["name"])
    }

    var createPlaylist: ToolDefinition {
        ToolDefinition(
            "music_create_playlist",
            title: "Create playlist",
            description: "Creates a library playlist, optionally with tracks in the given order. Pass idempotency_key so a retry doesn't create a second playlist or duplicate tracks.",
            integration: .music,
            access: .write,
            hints: ToolHints(openWorld: true),
            input: CreatePlaylistInput.self
        ) { input, context in
            try await ready(context, .write)
            guard let name = input.name.nonEmpty else { throw ToolError.invalidArgument("“name” must not be blank.") }
            let tracks = try Self.validIDs(input.trackIds ?? [], argument: "track_ids")
            try await requireSubscription(.library)
            return try await context.idempotent(key: input.idempotencyKey) { journal in
                // Two steps, each recorded, so a retry after a failure adding tracks
                // doesn't create a second playlist.
                let playlistID: String
                if let earlier = journal.outcome(of: "playlist")?.stringValue {
                    playlistID = earlier
                } else {
                    let playlist = try await backendCall("Creating the playlist") { try await backend.createPlaylist(name: name, description: input.description?.nonEmpty) }
                    playlistID = playlist.id
                    await journal.record("playlist", .string(playlistID))
                }
                var failed = 0
                var trackError: JSONValue?
                if !tracks.isEmpty, journal.outcome(of: "tracks") == nil {
                    do {
                        try await backendCall("Adding tracks") { try await backend.addTracks(tracks, toPlaylist: playlistID) }
                        await journal.record("tracks", .int(tracks.count))
                    } catch let error as ToolError {
                        failed = tracks.count
                        trackError = error.json
                    }
                }
                let structured: JSONValue = .object([
                    "playlist_id": .string(playlistID),
                    "name": .string(name),
                    "added_track_count": .int(tracks.count - failed),
                    "failed_count": .int(failed),
                    "error": trackError ?? .null,
                ].filter { !$0.value.isNull })
                let summary = failed == 0
                    ? "Created “\(name)” with \(plural(tracks.count, "track"))."
                    : "Created “\(name)”, but adding tracks failed. Retry with the same idempotency_key to add them."
                return ToolResult(structured: structured, summary: summary)
            }
        }
    }

    struct AddToPlaylistInput: ToolInput {
        var playlistId: String
        var trackIds: [String]
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case playlistId = "playlist_id"
            case trackIds = "track_ids"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "playlist_id": .string("A library playlist the user created.", minLength: 1),
            "track_ids": .array(of: .string(), "Song ids in order.", minItems: 1, maxItems: MusicService.maxTracks),
            "idempotency_key": .idempotencyKey,
        ], required: ["playlist_id", "track_ids"])
    }

    var addToPlaylist: ToolDefinition {
        ToolDefinition(
            "music_add_to_playlist",
            title: "Add to playlist",
            description: "Appends songs to the end of a library playlist, in the given order. Apple Music only allows this for playlists the user created. Pass idempotency_key to avoid duplicates on retry.",
            integration: .music,
            access: .write,
            hints: ToolHints(openWorld: true),
            input: AddToPlaylistInput.self
        ) { input, context in
            try await ready(context, .write)
            let tracks = try Self.validIDs(input.trackIds, argument: "track_ids")
            try await requireSubscription(.library)
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                guard try await backendCall("Reading the playlist", { try await backend.canEditPlaylist(id: input.playlistId) }) else {
                    throw ToolError(.unsupported, "Apple Music only allows adding tracks to playlists the user created.",
                                    remedy: "Create a new playlist with music_create_playlist instead.")
                }
                try await backendCall("Adding tracks") { try await backend.addTracks(tracks, toPlaylist: input.playlistId) }
                struct Output: Encodable { var playlistId: String; var addedTrackCount: Int }
                return try .encoding(Output(playlistId: input.playlistId, addedTrackCount: tracks.count), summary: "Added \(plural(tracks.count, "track")).")
            }
        }
    }

    struct LibraryItem: Decodable, Sendable {
        var id: String
        var type: MusicItemType

        static let schema = Schema.object(nil, [
            "id": .string("Catalog id.", minLength: 1),
            "type": .string("Item type.", oneOf: ["song", "album", "playlist"]),
        ], required: ["id", "type"])
    }

    struct AddToLibraryInput: ToolInput {
        var items: [LibraryItem]
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case items
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "items": .array(of: LibraryItem.schema, "Catalog items to add.", minItems: 1, maxItems: 100),
            "idempotency_key": .idempotencyKey,
        ], required: ["items"])
    }

    var addToLibrary: ToolDefinition {
        ToolDefinition(
            "music_add_to_library",
            title: "Add to library",
            description: "Adds Apple Music catalog songs, albums or playlists to the user's library. Needs an Apple Music subscription and Sync Library. Returns an outcome per item.",
            integration: .music,
            access: .write,
            hints: ToolHints(idempotent: true, openWorld: true),
            input: AddToLibraryInput.self
        ) { input, context in
            try await ready(context, .write)
            try await requireSubscription(.catalogToLibrary)
            return try await context.idempotent(key: input.idempotencyKey) { journal in
                let batch = try await Batch.run(input.items, journal: journal, context: context) { _, item in
                    try await backendCall("Adding to the library") { try await backend.addToLibrary(id: item.id, type: item.type) }
                    return ["id": .string(item.id), "type": .string(item.type.rawValue)]
                }
                return ToolResult(structured: batch.structured(), summary: "Added \(batch.succeededCount) of \(plural(input.items.count, "item")) to the library.")
            }
        }
    }
}
