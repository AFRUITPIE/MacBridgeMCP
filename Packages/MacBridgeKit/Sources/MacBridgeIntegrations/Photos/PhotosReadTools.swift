import Foundation
import MacBridgeCore

extension PhotosService {
    var listAlbums: ToolDefinition {
        ToolDefinition(
            "photos_list_albums",
            title: "List albums",
            description: "Lists the photo albums the user shared (or every album if the whole library is shared), and whether each accepts changes.",
            integration: .photos,
            access: .read,
            input: NoInput.self
        ) { _, context in
            let grant = try await ready(context, .read)
            let albums = try await backendCall("Reading albums") { try await backend.albums() }
                .filter { Self.isShared(album: $0.id, grant) }
            struct Album: Encodable { var id: String; var title: String; var kind: PhotoAlbum.Kind; var count: Int?; var editable: Bool }
            struct Output: Encodable { var albums: [Album]; var entireLibraryShared: Bool }
            let output = Output(
                albums: albums.map { Album(id: $0.id, title: $0.title, kind: $0.kind, count: $0.assetCount, editable: $0.isEditable && grant.canWrite) },
                entireLibraryShared: Self.wholeLibrary(grant)
            )
            return try .encoding(output, summary: plural(albums.count, "album"))
        }
    }

    enum MediaFilter: String, Decodable, CaseIterable { case any, photo, video }
    enum Tristate: String, Decodable, CaseIterable { case any, only, exclude }

    struct SearchInput: ToolInput {
        var albumId: String?
        var createdAfter: DateInput?
        var createdBefore: DateInput?
        var mediaType: MediaFilter?
        var favoritesOnly: Bool?
        var screenshots: Tristate?
        var nearLatitude: Double?
        var nearLongitude: Double?
        var radiusKm: Double?
        var timeZone: String?
        var limit: Int?
        var cursor: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case albumId = "album_id"
            case createdAfter = "created_after"
            case createdBefore = "created_before"
            case mediaType = "media_type"
            case favoritesOnly = "favorites_only"
            case screenshots
            case nearLatitude = "near_latitude"
            case nearLongitude = "near_longitude"
            case radiusKm = "radius_km"
            case timeZone = "time_zone"
            case limit, cursor
        }

        static let schema = Schema.object(nil, [
            "album_id": .string("Only this shared album."),
            "created_after": .string("Taken at or after this date or date-time."),
            "created_before": .string("Taken before this date or date-time. A date includes that whole day."),
            "media_type": .string("any (default), photo or video.", oneOf: MediaFilter.allCases.map(\.rawValue)),
            "favorites_only": .boolean("Only favorites."),
            "screenshots": .string("any (default), only or exclude.", oneOf: Tristate.allCases.map(\.rawValue)),
            "near_latitude": .number("Taken near this latitude (needs photo locations allowed).", min: -90, max: 90),
            "near_longitude": .number("Taken near this longitude.", min: -180, max: 180),
            "radius_km": .number("Radius for the location filter (default 1).", min: 0.01, max: 20_000),
            "time_zone": .timeZone,
            "limit": .limit,
            "cursor": .cursor,
        ])
    }

    var search: ToolDefinition {
        ToolDefinition(
            "photos_search",
            title: "Search photos",
            description: "Finds photos and videos by date, album, media type, favorites, screenshots or location (if allowed). Returns metadata only, newest first. Use photos_analyze to judge content or quality.",
            integration: .photos,
            access: .read,
            input: SearchInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            var query = PhotoQuery(
                createdAfter: input.createdAfter?.instant(in: zone),
                createdBefore: input.createdBefore?.exclusiveEnd(in: zone),
                favoritesOnly: input.favoritesOnly ?? false
            )
            switch input.mediaType ?? .any {
            case .any: break
            case .photo: query.mediaType = .photo
            case .video: query.mediaType = .video
            }
            let near: (PhotoLocation, Double)?
            switch (input.nearLatitude, input.nearLongitude) {
            case (nil, nil):
                near = nil
            case let (latitude?, longitude?):
                guard grant.options.contains(.includeLocation) else {
                    throw ToolError(.unsupported, "Location search is off.", remedy: "The user can allow photo locations in MacBridgeMCP Settings › Photos.")
                }
                near = (PhotoLocation(latitude: latitude, longitude: longitude), (input.radiusKm ?? 1) * 1000)
            default:
                throw ToolError.invalidArgument("Pass both “near_latitude” and “near_longitude”.")
            }

            var assets = try await sharedAssets(grant, albumID: input.albumId, query: query)
            switch input.screenshots ?? .any {
            case .any: break
            case .only: assets.removeAll { !$0.isScreenshot }
            case .exclude: assets.removeAll(where: \.isScreenshot)
            }
            if let (center, radius) = near {
                assets.removeAll { asset in asset.location.map { $0.distance(to: center) > radius } ?? true }
            }
            let page = try Paging.page(assets, cursor: input.cursor, limit: input.limit, context: context)
            struct Output: Encodable { var photos: [PhotoJSON]; var total: Int; var nextCursor: String? }
            return try .encoding(
                Output(photos: page.items.map { PhotoJSON($0, grant: grant, zone: zone) }, total: page.total, nextCursor: page.nextCursor),
                summary: "\(plural(page.total, "item")) found."
            )
        }
    }

    struct GetInput: ToolInput {
        var photoId: String
        var includeImage: Bool?
        var imageSize: Int?
        var timeZone: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case photoId = "photo_id"
            case includeImage = "include_image"
            case imageSize = "image_size"
            case timeZone = "time_zone"
        }

        static let schema = Schema.object(nil, [
            "photo_id": .string("The photo_id from photos_search."),
            "include_image": .boolean("Return the photo as a JPEG (default false)."),
            "image_size": .integer("Longest edge in pixels (default 1568). At or above the photo's size returns full resolution.", min: 64, max: 20_000),
            "time_zone": .timeZone,
        ], required: ["photo_id"])
    }

    var get: ToolDefinition {
        ToolDefinition(
            "photos_get",
            title: "Get photo",
            description: "Returns a photo's metadata and, if include_image is true, the photo as a JPEG. image_size sets the longest edge; a value at or above the photo's dimensions returns full resolution.",
            integration: .photos,
            access: .read,
            input: GetInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let (assets, _) = try await sharedAssets(ids: [input.photoId], grant)
            guard let asset = assets.first else { throw ToolError.notFound("The photo") }
            var images: [ToolImage] = []
            if input.includeImage == true {
                guard asset.mediaType == .photo || asset.mediaType == .video else { throw ToolError(.unsupported, "This item has no image.") }
                let size = input.imageSize ?? Self.defaultImageSize
                let maxPixels = size >= max(asset.pixelWidth, asset.pixelHeight) ? nil : size
                guard let data = try await backendCall("Loading the photo", { try await backend.jpeg(assetID: asset.id, maxPixels: maxPixels) }) else {
                    throw ToolError(.appNotAvailable, "The photo couldn't be loaded.", remedy: "If it's stored only in iCloud, check that the Mac is online and retry.")
                }
                images.append(ToolImage(data: data, mimeType: "image/jpeg"))
            }
            let albums = try await backendCall("Reading albums") { try await backend.albums() }
            struct Output: Encodable { var photo: PhotoJSON }
            return try .encoding(Output(photo: PhotoJSON(detail: asset, albums: albums, grant: grant, zone: zone)), images: images)
        }
    }
}
