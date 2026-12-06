import Foundation
import MusicKit

// MARK: - Backend abstraction

struct MusicSubscriptionInfo: Sendable, Equatable {
    let canPlayCatalogContent: Bool
    let hasCloudLibraryEnabled: Bool
}

struct MusicLibrarySearchResult: Sendable {
    let items: [JSONValue]
    let hasMore: Bool
}

protocol MusicBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func subscription() async throws -> MusicSubscriptionInfo
    func storefront() async throws -> String
    func api(method: String, path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue
    func librarySearch(term: String, types: [String], limit: Int, offset: Int) async throws -> MusicLibrarySearchResult
    func libraryItem(type: String, id: String) async throws -> JSONValue?
    func libraryPlaylistTracks(id: String) async throws -> [JSONValue]
    func resolveCloudPlaylistID(localID: String) async throws -> String?
}

// MARK: - Live MusicKit backend

final class MusicKitBackend: MusicBackend {
    func permission() async -> PermissionState { map(MusicAuthorization.currentStatus) }
    func requestPermission() async -> PermissionState { map(await MusicAuthorization.request()) }

    private func map(_ status: MusicAuthorization.Status) -> PermissionState {
        switch status {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    func subscription() async throws -> MusicSubscriptionInfo {
        do {
            let sub = try await MusicSubscription.current
            return MusicSubscriptionInfo(
                canPlayCatalogContent: sub.canPlayCatalogContent,
                hasCloudLibraryEnabled: sub.hasCloudLibraryEnabled
            )
        } catch {
            throw ToolError(
                .subscriptionRequired,
                "Could not verify the Apple Music account.",
                remedy: "Ask the user to sign in to Apple Music in the Music app."
            )
        }
    }

    func storefront() async throws -> String {
        do {
            return try await MusicDataRequest.currentCountryCode
        } catch {
            throw ToolError(
                .subscriptionRequired,
                "Could not determine the Apple Music storefront.",
                remedy: "Ask the user to sign in to Apple Music."
            )
        }
    }

    func api(method: String, path: String, query: [URLQueryItem], body: JSONValue?) async throws -> JSONValue {
        guard var components = URLComponents(string: "https://api.music.apple.com" + path) else {
            throw ToolError.invalid("Invalid Apple Music API path.")
        }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else {
            throw ToolError.invalid("Could not construct Apple Music API URL.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body.encoded(sorted: false)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            var response = try await MusicDataRequest(urlRequest: request).response()
            if response.urlResponse.statusCode == 401 {
                try await Task.sleep(for: .milliseconds(800))
                response = try await MusicDataRequest(urlRequest: request).response()
            }
            let status = response.urlResponse.statusCode
            if !(200..<300).contains(status) {
                throw MusicProvider.httpError(status)
            }
            if response.data.isEmpty { return .object([:]) }
            do {
                return try JSONValue.decode(response.data)
            } catch {
                Log.error("Apple Music API: undecodable response (\(response.data.count) bytes) for \(method) \(path)")
                throw ToolError(.internal, "Apple Music returned a response MacBridgeMCP could not read.")
            }
        } catch let error as MusicDataRequest.Error {
            if ![401, 403, 404, 429].contains(error.status) {
                throw ToolError(.internal, "Apple Music error \(error.status): \(error.title)")
            }
            throw MusicProvider.httpError(error.status, title: error.title)
        } catch let error as ToolError {
            throw error
        } catch where String(describing: error).localizedCaseInsensitiveContains("developer token") {
            throw MusicProvider.musicKitError(error, action: "This Apple Music request")
        } catch {
            throw ToolError(
                .internal,
                "Could not reach Apple Music: \(error.localizedDescription)",
                remedy: "Check the Mac's internet connection and retry."
            )
        }
    }

    func librarySearch(term: String, types: [String], limit: Int, offset: Int) async throws -> MusicLibrarySearchResult {
        var request = MusicLibrarySearchRequest(term: term, types: types.map(libraryType))
        // MusicLibrarySearchRequest does not expose an offset property; fetch enough items to slice.
        let maxFetch = 500
        let needed = offset + limit + 1
        request.limit = min(maxFetch, needed)
        let response: MusicLibrarySearchResponse
        do {
            response = try await request.response()
        } catch {
            throw ToolError(.internal, "Library search failed: \(error.localizedDescription)")
        }

        var results: [JSONValue] = []
        var hasMore = false
        func collect<T>(_ collection: MusicItemCollection<T>, _ format: (T) -> JSONValue) {
            let array = Array(collection)
            if array.count > offset + limit && offset + limit < maxFetch { hasMore = true }
            results += array.dropFirst(offset).prefix(limit).map(format)
        }
        if types.contains("songs") { collect(response.songs) { songJSON($0, library: true) } }
        if types.contains("albums") { collect(response.albums) { albumJSON($0, library: true) } }
        if types.contains("artists") { collect(response.artists) { artistJSON($0, library: true) } }
        if types.contains("playlists") { collect(response.playlists) { playlistJSON($0, library: true) } }
        return MusicLibrarySearchResult(items: results, hasMore: hasMore)
    }

    func libraryItem(type: String, id: String) async throws -> JSONValue? {
        let itemID = MusicItemID(id)
        switch type {
        case "song":
            var req = MusicLibraryRequest<Song>()
            req.filter(matching: \.id, equalTo: itemID)
            return try await req.response().items.first.map { songJSON($0, library: true) }
        case "album":
            var req = MusicLibraryRequest<Album>()
            req.filter(matching: \.id, equalTo: itemID)
            guard let album = try await req.response().items.first else { return nil }
            var out = albumJSON(album, library: true).objectValue ?? [:]
            if let tracks = try? await album.with([.tracks]).tracks {
                out["tracks"] = .array(tracks.prefix(100).map(trackJSON))
            }
            return .object(out)
        case "artist":
            var req = MusicLibraryRequest<Artist>()
            req.filter(matching: \.id, equalTo: itemID)
            return try await req.response().items.first.map { artistJSON($0, library: true) }
        default:
            var req = MusicLibraryRequest<Playlist>()
            req.filter(matching: \.id, equalTo: itemID)
            guard let playlist = try await req.response().items.first else { return nil }
            var out = playlistJSON(playlist, library: true).objectValue ?? [:]
            if let tracks = try? await playlist.with([.tracks]).tracks {
                out["track_count"] = .int(tracks.count)
                out["first_tracks"] = .array(tracks.prefix(20).map(trackJSON))
            }
            return .object(out)
        }
    }

    func libraryPlaylistTracks(id: String) async throws -> [JSONValue] {
        var req = MusicLibraryRequest<Playlist>()
        req.filter(matching: \.id, equalTo: MusicItemID(id))
        guard let playlist = try await req.response().items.first else {
            throw ToolError.stale("The playlist")
        }
        let full = try await playlist.with([.tracks])
        var all = Array(full.tracks ?? [])
        var batch = full.tracks
        while let current = batch, current.hasNextBatch, all.count < 5000,
              let next = try await current.nextBatch() {
            all += next
            batch = next
        }
        return all.map(trackJSON)
    }

    /// Maps a local macOS MusicKit library playlist ID (from `MusicLibrarySearchRequest`) to its
    /// cloud Apple Music API `"p."` ID by inspecting `playParameters` or matching the playlist name.
    func resolveCloudPlaylistID(localID: String) async throws -> String? {
        var req = MusicLibraryRequest<Playlist>()
        req.filter(matching: \.id, equalTo: MusicItemID(localID))
        guard let playlist = try await req.response().items.first else { return nil }
        if let params = playlist.playParameters,
           let data = try? JSONEncoder().encode(params),
           let decoded = try? JSONValue.decode(data) {
            if let globalID = decoded["globalId"]?.stringValue, globalID.hasPrefix("p.") {
                return globalID
            }
            if let id = decoded["id"]?.stringValue, id.hasPrefix("p.") {
                return id
            }
        }
        // Fallback: look up editable cloud playlists matching the exact title.
        var offset = 0
        var matches: [String] = []
        while offset < 500 {
            let page = try await api(
                method: "GET",
                path: "/v1/me/library/playlists",
                query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "offset", value: "\(offset)")],
                body: nil
            )
            let rows = page["data"]?.arrayValue ?? []
            for row in rows {
                if row["attributes"]?["name"]?.stringValue == playlist.name,
                   row["attributes"]?["canEdit"]?.boolValue != false,
                   let cloudID = row["id"]?.stringValue,
                   cloudID.hasPrefix("p.") {
                    matches.append(cloudID)
                }
            }
            if page["next"]?.stringValue == nil || rows.isEmpty { break }
            offset += rows.count
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private func libraryType(_ name: String) -> any MusicLibrarySearchable.Type {
        switch name {
        case "albums": Album.self
        case "artists": Artist.self
        case "playlists": Playlist.self
        default: Song.self
        }
    }

    private func songJSON(_ song: Song, library: Bool) -> JSONValue {
        .compact([
            "id": .string(song.id.rawValue),
            "type": "song",
            "source": .string(library ? "library" : "catalog"),
            "title": .string(song.title),
            "artist": .string(song.artistName),
            "album": .from(song.albumTitle),
            "duration_seconds": .from(song.duration.map { Int($0) }),
            "release_date": .from(song.releaseDate.map { DateCodec.dateOnly($0, tz: .gmt) }),
            "isrc": .from(song.isrc),
            "explicit": song.contentRating == .explicit ? true : .null,
        ])
    }

    private func albumJSON(_ album: Album, library: Bool) -> JSONValue {
        .compact([
            "id": .string(album.id.rawValue),
            "type": "album",
            "source": .string(library ? "library" : "catalog"),
            "title": .string(album.title),
            "artist": .string(album.artistName),
            "track_count": .int(album.trackCount),
            "release_date": .from(album.releaseDate.map { DateCodec.dateOnly($0, tz: .gmt) }),
        ])
    }

    private func artistJSON(_ artist: Artist, library: Bool) -> JSONValue {
        [
            "id": .string(artist.id.rawValue),
            "type": "artist",
            "source": .string(library ? "library" : "catalog"),
            "title": .string(artist.name),
        ]
    }

    private func playlistJSON(_ playlist: Playlist, library: Bool) -> JSONValue {
        .compact([
            "id": .string(playlist.id.rawValue),
            "type": "playlist",
            "source": .string(library ? "library" : "catalog"),
            "title": .string(playlist.name),
            "artist": .from(playlist.curatorName),
        ])
    }

    private func trackJSON(_ track: Track) -> JSONValue {
        let typeName: String = if case .musicVideo = track { "music_video" } else { "song" }
        return .compact([
            "id": .string(track.id.rawValue),
            "type": .string(typeName),
            "source": "library",
            "title": .string(track.title),
            "artist": .string(track.artistName),
            "album": .from(track.albumTitle),
            "duration_seconds": .from(track.duration.map { Int($0) }),
        ])
    }
}

// MARK: - Provider

/// Apple Music via MusicKit. Search uses MusicKit's typed requests. On macOS,
/// MusicLibrary's write APIs are unavailable, so library and playlist changes
/// go through MusicKit's MusicDataRequest against the Apple Music API.
final class MusicProvider: IntegrationProvider {
    static let shared = MusicProvider()
    let integration = Integration.music
    let privacySettingsURL = Providers.privacyURL("Privacy_Media")
    private let backend: any MusicBackend

    private static let typeNames = ["songs", "albums", "artists", "playlists"]
    private nonisolated(unsafe) static let idPattern = /^[A-Za-z0-9._-]{1,64}$/

    init(backend: any MusicBackend = MusicKitBackend()) {
        self.backend = backend
    }

    func permission() async -> PermissionState { await backend.permission() }
    func requestPermission() async -> PermissionState { await backend.requestPermission() }
    func resources() async throws -> [ResourceItem] { [] }

    func additionalIssues() async -> [Issue] {
        guard await backend.permission() == .authorized else { return [] }
        guard let sub = try? await backend.subscription() else {
            return [Issue(
                message: "Could not check the Apple Music subscription.",
                remedy: "Make sure the user is signed in to Apple Music in the Music app."
            )]
        }
        var issues: [Issue] = []
        if !sub.canPlayCatalogContent {
            issues.append(Issue(
                message: "No active Apple Music subscription. Catalog search works; adding catalog items to the library or playlists does not.",
                remedy: "The user can subscribe to Apple Music in the Music app."
            ))
        }
        if !sub.hasCloudLibraryEnabled {
            issues.append(Issue(
                message: "Sync Library is off, so library and playlist tools cannot change the library.",
                remedy: "The user can turn on Music › Settings › General › Sync Library."
            ))
        }
        return issues
    }

    // MARK: Requirements

    private enum Need { case catalog, libraryRead, libraryWrite, catalogToLibrary }

    private func require(_ need: Need) async throws {
        try await requirePermission()
        guard need != .catalog else { return }
        let sub = try await backend.subscription()
        if (need == .libraryWrite || need == .catalogToLibrary) && !sub.hasCloudLibraryEnabled {
            throw ToolError(
                .subscriptionRequired,
                "Changing the library requires Sync Library.",
                remedy: "Ask the user to turn on Music › Settings › General › Sync Library."
            )
        }
        if need == .catalogToLibrary && !sub.canPlayCatalogContent {
            throw ToolError(
                .subscriptionRequired,
                "Adding Apple Music catalog items requires an active Apple Music subscription.",
                remedy: "Use items already in the user's library, or ask the user to subscribe."
            )
        }
    }

    // MARK: Formatting & Errors

    private func resourceJSON(_ resource: JSONValue) -> JSONValue {
        let attributes = resource["attributes"] ?? .object([:])
        let type = resource["type"]?.stringValue ?? ""
        let isLibrary = type.hasPrefix("library-")
        let kind = type.replacingOccurrences(of: "library-", with: "")
        let singular = kind.hasSuffix("s") ? String(kind.dropLast()) : kind
        let catalogID = attributes["playParams"]?["catalogId"]?.stringValue ?? (isLibrary ? nil : resource["id"]?.stringValue)
        return .compact([
            "id": .from(resource["id"]?.stringValue),
            "type": .string(singular),
            "source": .string(isLibrary ? "library" : "catalog"),
            "title": .from(attributes["name"]?.stringValue),
            "artist": .from(attributes["artistName"]?.stringValue ?? attributes["curatorName"]?.stringValue),
            "album": .from(attributes["albumName"]?.stringValue),
            "duration_seconds": attributes["durationInMillis"]?.intValue.map { .int($0 / 1000) } ?? .null,
            "release_date": .from(attributes["releaseDate"]?.stringValue),
            "track_number": .from(attributes["trackNumber"]?.intValue),
            "isrc": .from(attributes["isrc"]?.stringValue),
            "explicit": attributes["contentRating"]?.stringValue == "explicit" ? true : .null,
            "catalog_id": catalogID != resource["id"]?.stringValue ? .from(catalogID) : .null,
            "can_edit": .from(attributes["canEdit"]?.boolValue),
            "track_count": .from(attributes["trackCount"]?.intValue),
        ])
    }

    static func httpError(_ status: Int, title: String = "") -> ToolError {
        switch status {
        case 401:
            return ToolError(
                .permissionDenied,
                "Apple Music rejected MacBridgeMCP's developer token.",
                remedy: "If MusicKit was just enabled for the App ID, wait a few minutes and retry. Otherwise see README › MusicKit setup."
            )
        case 403:
            return ToolError(
                .subscriptionRequired,
                "Apple Music refused the request\(title.isEmpty ? "" : ": " + title).",
                remedy: "This usually means no active subscription, Sync Library is off, or the playlist was not created by the user."
            )
        case 404:
            return ToolError.stale("The Apple Music item")
        case 429:
            return ToolError(.conflict, "Apple Music is rate limiting requests.", remedy: "Wait a moment and retry.")
        default:
            return ToolError(.internal, "Apple Music returned HTTP \(status).")
        }
    }

    static func musicKitError(_ error: Error, action: String) -> ToolError {
        let text = String(describing: error) + " " + error.localizedDescription
        if text.localizedCaseInsensitiveContains("developer token") {
            return ToolError(
                .permissionDenied,
                "\(action) needs MusicKit, which isn't set up for MacBridgeMCP yet.",
                remedy: "Enable the MusicKit app service for the \(MacBridgeIPC.appBundleIdentifier) App ID (README › MusicKit setup). Library search still works."
            )
        }
        return ToolError(.internal, "\(action) failed: \(error.localizedDescription)")
    }

    /// Catalog song IDs are numeric; library song IDs start with `"i."`.
    static func trackRef(_ id: String) throws -> JSONValue {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count < 64 else {
            throw ToolError.invalid("Track id “\(id)” is invalid.")
        }
        if trimmed.hasPrefix("i.") {
            return ["id": .string(trimmed), "type": "library-songs"]
        }
        guard trimmed.allSatisfy(\.isNumber) else {
            throw ToolError.invalid("“\(id)” is not a song id. Use song ids from music_search (catalog numeric ids or library ids starting with “i.”).")
        }
        return ["id": .string(trimmed), "type": "songs"]
    }

    /// Appends tracks in order, 100 per request, journaling each finished chunk.
    private func appendTracks(
        _ playlistID: String,
        _ refs: [JSONValue],
        journal: IdempotencyJournal,
        startChunk: Int = 0
    ) async throws -> (added: Int, failed: JSONValue?) {
        let chunks = stride(from: 0, to: refs.count, by: 100).map { Array(refs[$0..<min(refs.count, $0 + 100)]) }
        var added = 0
        for (index, chunk) in chunks.enumerated() {
            let chunkIndex = index + startChunk
            let key = "chunk:\(chunkIndex)"
            if journal.completed(key) != nil {
                added += chunk.count
                continue
            }
            do {
                _ = try await backend.api(
                    method: "POST",
                    path: "/v1/me/library/playlists/\(playlistID)/tracks",
                    query: [],
                    body: ["data": .array(chunk)]
                )
                await journal.record(key, ["count": .int(chunk.count)])
                added += chunk.count
            } catch let error as ToolError {
                return (added, ["chunk_start_index": .int(chunkIndex * 100), "error": error.json])
            }
        }
        return (added, nil)
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let item = Schema.anyObject
        let scope = Schema.string("Where to search: the user's library or the Apple Music catalog.", enum: ["library", "catalog"])
        return [
            ToolSpec(
                name: "music_search",
                integration: .music,
                access: .read,
                title: "Search Apple Music",
                description: "Searches the user's music library or the Apple Music catalog. Results include artist, album, and id so different recordings can be told apart.",
                input: Schema.object([
                    "query": Schema.string("Search text"),
                    "scope": scope,
                    "types": Schema.array(Schema.string("Type", enum: Self.typeNames), "Item types (default: songs)"),
                    "limit": Schema.integer("Results per type (default 10, max 25)", min: 1, max: 25),
                    "cursor": Schema.cursor,
                ], required: ["query", "scope"]),
                output: Schema.output(["results": ["type": "array", "items": item], "next_cursor": ["type": "string"]], required: ["results"]),
                openWorld: true,
                handler: { [self] args, ctx in try await search(args, ctx) }
            ),
            ToolSpec(
                name: "music_get_item",
                integration: .music,
                access: .read,
                title: "Get music item",
                description: "Returns details for one song, album (with its tracks), artist, or playlist from the library or catalog.",
                input: Schema.object([
                    "id": Schema.string("Item id from music_search"),
                    "type": Schema.string("Item type", enum: ["song", "album", "artist", "playlist"]),
                    "scope": scope,
                ], required: ["id", "type", "scope"]),
                output: Schema.output(["item": item], required: ["item"]),
                openWorld: true,
                handler: { [self] args, ctx in try await getItem(args, ctx) }
            ),
            ToolSpec(
                name: "music_list_playlist_tracks",
                integration: .music,
                access: .read,
                title: "List playlist tracks",
                description: "Lists a playlist's tracks in order (paginated). Accepts library playlist ids from music_search and catalog playlist ids (starting with “pl.”).",
                input: Schema.object([
                    "playlist_id": Schema.string("Playlist id"),
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ], required: ["playlist_id"]),
                output: Schema.listOutput("tracks", item: item),
                openWorld: true,
                handler: { [self] args, ctx in try await listPlaylistTracks(args, ctx) }
            ),
            ToolSpec(
                name: "music_create_playlist",
                integration: .music,
                access: .write,
                title: "Create playlist",
                description: "Creates a library playlist, optionally with tracks in the given order. Use idempotency_key so a retry does not create a second playlist or duplicate tracks.",
                input: Schema.object([
                    "name": Schema.string("Playlist name"),
                    "description": Schema.string("Optional description"),
                    "track_ids": Schema.stringArray("Song ids in order (catalog or library ids from music_search)", maxItems: 1000),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["name"]),
                output: Schema.output([
                    "playlist_id": ["type": "string"],
                    "added_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                ], required: ["playlist_id"]),
                openWorld: true,
                handler: { [self] args, ctx in try await createPlaylist(args, ctx) }
            ),
            ToolSpec(
                name: "music_add_to_playlist",
                integration: .music,
                access: .write,
                title: "Add to playlist",
                description: "Appends songs to the end of a library playlist, preserving the given order. Accepts library playlist ids from music_search or music_create_playlist. Apple Music only allows this for playlists the user created. Use idempotency_key to avoid duplicates on retry.",
                input: Schema.object([
                    "playlist_id": Schema.string("Library playlist id"),
                    "track_ids": Schema.stringArray("Song ids in order", maxItems: 1000),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["playlist_id", "track_ids"]),
                output: Schema.output([
                    "added_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                ], required: ["added_count"]),
                openWorld: true,
                handler: { [self] args, ctx in try await addToPlaylist(args, ctx) }
            ),
            ToolSpec(
                name: "music_add_to_library",
                integration: .music,
                access: .write,
                title: "Add to library",
                description: "Adds Apple Music catalog songs, albums, or playlists to the user's library. Requires an Apple Music subscription and Sync Library.",
                input: Schema.object([
                    "items": Schema.array(
                        Schema.object([
                            "id": Schema.string("Catalog id"),
                            "type": Schema.string("Type", enum: ["song", "album", "playlist"]),
                        ], required: ["id", "type"]),
                        "Catalog items to add",
                        minItems: 1,
                        maxItems: 100
                    ),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["items"]),
                output: Schema.output(["added_count": ["type": "integer"]], required: ["added_count"]),
                idempotent: true,
                openWorld: true,
                handler: { [self] args, ctx in try await addToLibrary(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func search(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .read)
        let term = try args.requiredString("query")
        guard let scopeValue = try args.oneOf("scope", ["library", "catalog"]) else {
            throw ToolError.invalid("“scope” is required: library or catalog.")
        }
        let types = try args.stringArray("types") ?? ["songs"]
        guard !types.isEmpty, Set(types).isSubset(of: Set(Self.typeNames)) else {
            throw ToolError.invalid("“types” must use: \(Self.typeNames.joined(separator: ", ")).")
        }
        let limit = try args.int("limit", min: 1, max: 25) ?? 10
        let offset = try Paging.offset(args)
        var results: [JSONValue] = []
        var more = false

        if scopeValue == "catalog" {
            try await require(.catalog)
            let storefront = try await backend.storefront()
            let response = try await backend.api(
                method: "GET",
                path: "/v1/catalog/\(storefront)/search",
                query: [
                    URLQueryItem(name: "term", value: term),
                    URLQueryItem(name: "types", value: types.joined(separator: ",")),
                    URLQueryItem(name: "limit", value: String(limit)),
                    URLQueryItem(name: "offset", value: String(offset)),
                ],
                body: nil
            )
            for typeName in types {
                let group = response["results"]?[typeName]
                results += (group?["data"]?.arrayValue ?? []).map(resourceJSON)
                if group?["next"]?.stringValue != nil { more = true }
            }
        } else {
            try await require(.libraryRead)
            let response = try await backend.librarySearch(term: term, types: types, limit: limit, offset: offset)
            results = response.items
            more = response.hasMore
        }
        return ToolOutput(.compact([
            "results": .array(results),
            "next_cursor": more ? .string(Paging.cursor(offset: offset + limit, args: args)) : .null,
        ]))
    }

    private func getItem(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .read)
        let id = try args.requiredString("id")
        guard id.wholeMatch(of: Self.idPattern) != nil else {
            throw ToolError.invalid("“id” is invalid.")
        }
        guard let type = try args.oneOf("type", ["song", "album", "artist", "playlist"]),
              let scope = try args.oneOf("scope", ["library", "catalog"]) else {
            throw ToolError.invalid("“type” and “scope” are required.")
        }
        let path: String
        if scope == "catalog" {
            try await require(.catalog)
            path = "/v1/catalog/\(try await backend.storefront())/\(type)s/\(id)"
        } else {
            try await require(.libraryRead)
            if !id.contains(".") || id.hasPrefix("i.") || id.hasPrefix("l.") || id.hasPrefix("r.") {
                if let native = try await backend.libraryItem(type: type, id: id) {
                    return ToolOutput(["item": native])
                }
            }
            path = "/v1/me/library/\(type)s/\(id)"
        }
        let include = type == "album" ? [URLQueryItem(name: "include", value: "tracks")] : []
        let response = try await backend.api(method: "GET", path: path, query: include, body: nil)
        guard let resource = response["data"]?.arrayValue?.first else {
            throw ToolError.stale("The Apple Music item")
        }
        var out = resourceJSON(resource).objectValue ?? [:]
        if let tracks = resource["relationships"]?["tracks"]?["data"]?.arrayValue {
            out["tracks"] = .array(tracks.prefix(100).map(resourceJSON))
        }
        return ToolOutput(["item": .object(out)])
    }

    private func listPlaylistTracks(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .read)
        let playlistID = try args.requiredString("playlist_id")
        guard playlistID.wholeMatch(of: Self.idPattern) != nil else {
            throw ToolError.invalid("“playlist_id” is invalid.")
        }
        let limit = try args.limit()
        let offset = try Paging.offset(args)
        let isLibrary = !playlistID.hasPrefix("pl.")
        try await require(isLibrary ? .libraryRead : .catalog)

        if isLibrary && !playlistID.hasPrefix("p.") {
            let all = try await backend.libraryPlaylistTracks(id: playlistID)
            let page = try Paging.page(all, args: args, limit: limit)
            let tracks = page.items.enumerated().map { index, track -> JSONValue in
                var object = track.objectValue ?? [:]
                object["position"] = .int(offset + index + 1)
                return .object(object)
            }
            return ToolOutput(.compact([
                "tracks": .array(tracks),
                "total": .int(all.count),
                "next_cursor": .from(page.next),
            ]))
        }
        let path = isLibrary
            ? "/v1/me/library/playlists/\(playlistID)/tracks"
            : "/v1/catalog/\(try await backend.storefront())/playlists/\(playlistID)/tracks"
        let response = try await backend.api(
            method: "GET",
            path: path,
            query: [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "offset", value: String(offset)),
            ],
            body: nil
        )
        let tracks = (response["data"]?.arrayValue ?? []).enumerated().map { index, track -> JSONValue in
            var object = resourceJSON(track).objectValue ?? [:]
            object["position"] = .int(offset + index + 1)
            return .object(object)
        }
        let next = response["next"]?.stringValue != nil ? Paging.cursor(offset: offset + tracks.count, args: args) : nil
        return ToolOutput(.compact(["tracks": .array(tracks), "next_cursor": .from(next)]))
    }

    private func createPlaylist(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .write)
        let refs = try (args.stringArray("track_ids") ?? []).map(Self.trackRef)
        let needsCatalog = refs.contains { $0["type"]?.stringValue == "songs" }
        try await require(needsCatalog ? .catalogToLibrary : .libraryWrite)
        let name = try args.requiredString("name")

        return try await Idempotent.run(tool: "music_create_playlist", args: args, context: ctx) { journal in
            let playlistID: String
            let first = Array(refs.prefix(100))
            if let existingID = journal.completed("playlist")?.stringValue {
                playlistID = existingID
            } else {
                var body: [String: JSONValue] = [
                    "attributes": .compact(["name": .string(name), "description": .from(try args.string("description"))]),
                ]
                if !first.isEmpty {
                    body["relationships"] = ["tracks": ["data": .array(first)]]
                }
                let response = try await backend.api(
                    method: "POST",
                    path: "/v1/me/library/playlists",
                    query: [],
                    body: .object(body)
                )
                guard let id = response["data"]?.arrayValue?.first?["id"]?.stringValue else {
                    throw ToolError(.internal, "Apple Music did not return the new playlist.")
                }
                playlistID = id
                await journal.record("playlist", .string(id))
            }
            let rest = Array(refs.dropFirst(100))
            let (added, failure) = try await appendTracks(playlistID, rest, journal: journal, startChunk: 1)
            let total = first.count + added
            return ToolOutput(
                .compact([
                    "playlist_id": .string(playlistID),
                    "added_count": .int(total),
                    "failed_count": .int(refs.count - total),
                    "failure": failure ?? .null,
                ]),
                summary: failure == nil
                    ? "Created playlist with \(total) tracks."
                    : "Created playlist; \(refs.count - total) tracks were not added. Retry with the same idempotency_key to resume."
            )
        }
    }

    private func addToPlaylist(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .write)
        let rawID = try args.requiredString("playlist_id")
        guard rawID.wholeMatch(of: Self.idPattern) != nil else {
            throw ToolError.invalid("“playlist_id” is invalid.")
        }
        guard !rawID.hasPrefix("pl.") else {
            throw ToolError(.unsupported, "Only user library playlists can be changed, not Apple Music catalog playlists.")
        }
        let refs = try (args.stringArray("track_ids") ?? []).map(Self.trackRef)
        guard !refs.isEmpty else {
            throw ToolError.invalid("“track_ids” must not be empty.")
        }
        try await require(refs.contains { $0["type"]?.stringValue == "songs" } ? .catalogToLibrary : .libraryWrite)

        let cloudPlaylistID: String
        if rawID.hasPrefix("p.") {
            cloudPlaylistID = rawID
        } else if let resolved = try await backend.resolveCloudPlaylistID(localID: rawID) {
            cloudPlaylistID = resolved
        } else {
            throw ToolError(
                .unsupported,
                "Could not find a cloud-synced editable playlist for id “\(rawID)”.",
                remedy: "Make sure Sync Library is enabled and the playlist was created by the user, or use a playlist id starting with “p.”."
            )
        }

        return try await Idempotent.run(tool: "music_add_to_playlist", args: args, context: ctx) { journal in
            let (added, failure) = try await appendTracks(cloudPlaylistID, refs, journal: journal)
            return ToolOutput(
                .compact([
                    "added_count": .int(added),
                    "failed_count": .int(refs.count - added),
                    "failure": failure ?? .null,
                ]),
                summary: failure == nil ? nil : "Some tracks were not added. Retry with the same idempotency_key to resume."
            )
        }
    }

    private func addToLibrary(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.music, .write)
        let items = try args.objectArray("items") ?? []
        guard !items.isEmpty, items.count <= 100 else {
            throw ToolError.invalid("Provide 1–100 items.")
        }
        try await require(.catalogToLibrary)
        var byType: [String: [String]] = [:]
        for item in items {
            let id = try item.requiredString("id")
            guard id.wholeMatch(of: Self.idPattern) != nil,
                  !id.hasPrefix("i."), !id.hasPrefix("l."), !id.hasPrefix("p.") else {
                throw ToolError.invalid("“\(id)” is not a catalog id. Search with scope “catalog”.")
            }
            guard let type = try item.oneOf("type", ["song", "album", "playlist"]) else {
                throw ToolError.invalid("Each item needs a “type”.")
            }
            byType[type + "s", default: []].append(id)
        }
        return try await Idempotent.run(tool: "music_add_to_library", args: args, context: ctx) { _ in
            let query = byType.sorted { $0.key < $1.key }.map {
                URLQueryItem(name: "ids[\($0.key)]", value: $0.value.joined(separator: ","))
            }
            _ = try await backend.api(method: "POST", path: "/v1/me/library", query: query, body: nil)
            return ToolOutput(
                ["added_count": .int(items.count)],
                summary: "Added \(items.count) item\(items.count == 1 ? "" : "s") to the library."
            )
        }
    }
}
