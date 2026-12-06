import Foundation
import MacBridgeCore
import MacBridgeIntegrations

/// The Apple Music API, used for everything so library IDs are always the API's own
/// (`i.…`, `l.…`, `p.…`). MusicKit's local library IDs differ and can't be written to.
/// The transport is injected: MusicKit signs live requests; tests replay fixtures.
struct AppleMusicAPI: Sendable {
    typealias Transport = @Sendable (_ request: URLRequest) async throws -> (data: Data, status: Int)

    let transport: Transport
    let storefront: @Sendable () async throws -> String

    static let pageSize = 25

    // MARK: Requests

    func search(_ term: String, types: [MusicItemType], scope: MusicScope, limit: Int) async throws -> [MusicItem] {
        let keys = types.map { scope == .library ? "library-\($0.plural)" : $0.plural }
        let base = scope == .library ? "/v1/me/library/search" : "/v1/catalog/\(try await storefront())/search"
        var items: [String: [MusicItem]] = [:]
        var offset = 0
        // The API returns at most 25 per type per page.
        while offset < limit {
            let json = try await get(base, ["term": term, "types": keys.joined(separator: ","), "limit": "\(Self.pageSize)", "offset": "\(offset)"])
            var more = false
            for key in keys {
                let group: JSONValue = json["results"]?[key] ?? .null
                let data: [JSONValue] = group["data"]?.arrayValue ?? []
                items[key, default: []] += data.compactMap(Self.item)
                if group["next"] != nil { more = true }
            }
            guard more else { break }
            offset += Self.pageSize
        }
        return Array(keys.flatMap { items[$0] ?? [] }.prefix(limit))
    }

    func item(id: String, type: MusicItemType, scope: MusicScope) async throws -> MusicItemDetail? {
        let path = scope == .library ? "/v1/me/library/\(type.plural)/\(id.urlPathSegment)" : "/v1/catalog/\(try await storefront())/\(type.plural)/\(id.urlPathSegment)"
        let query: [String: String] = switch type {
        case .song: [:]
        case .album, .playlist: ["include": "tracks"]
        case .artist: scope == .library ? ["include": "albums"] : ["include": "albums", "views": "top-songs"]
        }
        guard let resource = try await getOptional(path, query)?["data"]?[0], let item = Self.item(resource) else { return nil }
        let relationships: JSONValue = resource["relationships"] ?? .null
        let attributes: JSONValue = resource["attributes"] ?? .null
        let topSongs: [JSONValue]? = resource["views"]?["top-songs"]?["data"]?.arrayValue
        let tracks: [JSONValue] = topSongs ?? relationships["tracks"]?["data"]?.arrayValue ?? []
        let albums: [JSONValue] = relationships["albums"]?["data"]?.arrayValue ?? []
        let description: String? = attributes["description"]?["standard"]?.stringValue ?? attributes["editorialNotes"]?["standard"]?.stringValue
        return MusicItemDetail(item: item, description: description.map(Self.plainText), tracks: tracks.compactMap(Self.item), albums: albums.compactMap(Self.item))
    }

    func playlistTracks(playlistID: String) async throws -> [MusicItem]? {
        // Catalog playlists ("pl.…") live under the storefront; library ones under /me.
        let base = Self.isLibraryID(playlistID)
            ? "/v1/me/library/playlists/\(playlistID.urlPathSegment)"
            : "/v1/catalog/\(try await storefront())/playlists/\(playlistID.urlPathSegment)"
        var path: String? = "\(base)/tracks?limit=100"
        var tracks: [MusicItem] = []
        var first = true
        while let next = path, tracks.count < 10_000 {
            guard let page = try await getOptional(next, [:]) else {
                // An empty playlist has no tracks resource; tell it apart from a missing playlist.
                if first, try await getOptional(base, [:]) != nil { return [] }
                return first ? nil : tracks
            }
            tracks += (page["data"]?.arrayValue ?? []).compactMap(Self.item)
            path = page["next"]?.stringValue
            first = false
        }
        return tracks
    }

    func createPlaylist(name: String, description: String?) async throws -> MusicItem {
        var attributes: [String: JSONValue] = ["name": .string(name)]
        if let description { attributes["description"] = .string(description) }
        let json = try await send("POST", "/v1/me/library/playlists", body: ["attributes": .object(attributes)])
        guard let item = json?["data"]?[0].flatMap(Self.item) else { throw ToolError(.internalError, "Apple Music didn't return the new playlist.") }
        return item
    }

    func canEditPlaylist(id: String) async throws -> Bool {
        try await getOptional("/v1/me/library/playlists/\(id.urlPathSegment)", [:])?["data"]?[0]?["attributes"]?["canEdit"] == true
    }

    func addTracks(_ trackIDs: [String], toPlaylist playlistID: String) async throws {
        let data = trackIDs.map { id -> JSONValue in ["id": .string(id), "type": .string(Self.isLibraryID(id) ? "library-songs" : "songs")] }
        _ = try await send("POST", "/v1/me/library/playlists/\(playlistID.urlPathSegment)/tracks", body: ["data": .array(data)])
    }

    func addToLibrary(id: String, type: MusicItemType) async throws {
        _ = try await send("POST", "/v1/me/library", query: ["ids[\(type.plural)]": id])
    }

    // MARK: Transport

    private func get(_ path: String, _ query: [String: String]) async throws -> JSONValue {
        guard let json = try await getOptional(path, query) else { throw ToolError.notFound("That item") }
        return json
    }

    private func getOptional(_ path: String, _ query: [String: String]) async throws -> JSONValue? {
        try await send("GET", path, query: query, notFoundIsNil: true)
    }

    private func send(_ method: String, _ path: String, query: [String: String] = [:], body: JSONValue? = nil, notFoundIsNil: Bool = false) async throws -> JSONValue? {
        guard var components = URLComponents(string: "https://api.music.apple.com" + path) else { throw ToolError.invalidArgument("Invalid Apple Music path.") }
        if !query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = components.url else { throw ToolError.invalidArgument("Invalid Apple Music request.") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body.data()
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, status) = try await transport(request)
        if status == 404, notFoundIsNil { return nil }
        guard (200..<300).contains(status) else { throw Self.error(status: status, data: data) }
        return data.isEmpty ? nil : try JSONValue(data: data)
    }

    static func error(status: Int, data: Data) -> ToolError {
        let title = (try? JSONValue(data: data))?["errors"]?[0]?["title"]?.stringValue
        switch status {
        case 401, 403:
            return ToolError(.permissionDenied, "Apple Music refused the request\(title.map { " (\($0))" } ?? "").",
                             remedy: "Check that the Mac is signed in to Apple Music with an active subscription and Sync Library on.")
        case 404:
            return ToolError.notFound("That item")
        case 429:
            return ToolError(.appNotAvailable, "Apple Music is limiting requests.", remedy: "Wait a minute and retry.")
        case 500...:
            return ToolError(.appNotAvailable, "Apple Music is unavailable (HTTP \(status)).", remedy: "Retry later.")
        default:
            return ToolError(.internalError, "Apple Music returned HTTP \(status)\(title.map { ": \($0)" } ?? "").")
        }
    }

    // MARK: Parsing

    static func isLibraryID(_ id: String) -> Bool {
        id.count > 2 && id.dropFirst().hasPrefix(".") && "ilpr".contains(id.first!)
    }

    static func item(_ resource: JSONValue) -> MusicItem? {
        guard let id = resource["id"]?.stringValue, let rawType = resource["type"]?.stringValue else { return nil }
        let typeName = rawType.hasPrefix("library-") ? String(rawType.dropFirst("library-".count)) : rawType
        guard let type = MusicItemType(plural: typeName) ?? (typeName == "music-videos" ? .song : nil) else { return nil }
        let attributes = resource["attributes"]
        let catalogID = attributes?["playParams"]?["catalogId"]?.stringValue ?? attributes?["playParams"]?["globalId"]?.stringValue
        return MusicItem(
            id: id,
            type: type,
            title: attributes?["name"]?.stringValue ?? "",
            artist: (attributes?["artistName"] ?? attributes?["curatorName"])?.stringValue,
            album: attributes?["albumName"]?.stringValue,
            durationSeconds: attributes?["durationInMillis"]?.doubleValue.map { Int(($0 / 1000).rounded()) },
            releaseDate: attributes?["releaseDate"]?.stringValue,
            trackCount: attributes?["trackCount"]?.doubleValue.map { Int($0) },
            genre: attributes?["genreNames"]?[0]?.stringValue,
            explicit: attributes?["contentRating"]?.stringValue == "explicit" ? true : nil,
            catalogId: catalogID != id ? catalogID : nil,
            url: attributes?["url"]?.stringValue.flatMap(URL.init(string:))
        )
    }

    /// Editorial notes may contain simple HTML.
    static func plainText(_ html: String) -> String {
        html.replacing(/<br\s*\/?>/.ignoresCase(), with: "\n").replacing(/<[^>]+>/, with: "")
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
    }
}

extension String {
    var urlPathSegment: String {
        addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? self
    }
}
