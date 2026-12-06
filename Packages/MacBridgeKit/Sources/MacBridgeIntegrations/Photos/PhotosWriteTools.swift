import Foundation
import MacBridgeCore

extension PhotosService {
    struct CreateAlbumInput: ToolInput {
        var name: String
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case name
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "name": .string("Album name.", minLength: 1, maxLength: 200),
            "idempotency_key": .idempotencyKey,
        ], required: ["name"])
    }

    var createAlbum: ToolDefinition {
        ToolDefinition(
            "photos_create_album",
            title: "Create album",
            description: "Creates an album in Photos and shares it with MacBridgeMCP. Pass idempotency_key to avoid duplicates.",
            integration: .photos,
            access: .write,
            input: CreateAlbumInput.self
        ) { input, context in
            _ = try await ready(context, .write)
            guard let name = input.name.nonEmpty else { throw ToolError.invalidArgument("“name” must not be blank.") }
            return try await context.idempotent(key: input.idempotencyKey) { _ in
                let album = try await backendCall("Creating the album") { try await backend.createAlbum(name: name) }
                context.share(Self.albumKey(album.id), in: .photos)
                struct Output: Encodable { var id: String; var title: String }
                return try .encoding(Output(id: album.id, title: album.title), summary: "Created the album “\(album.title)”.")
            }
        }
    }

    struct AddToAlbumInput: ToolInput {
        var albumId: String
        var photoIds: [String]
        var idempotencyKey: String?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case albumId = "album_id"
            case photoIds = "photo_ids"
            case idempotencyKey = "idempotency_key"
        }

        static let schema = Schema.object(nil, [
            "album_id": .string("A shared album the user owns."),
            "photo_ids": .array(of: .string(), "Photos to add, in order.", minItems: 1, maxItems: PhotosService.maxBatch),
            "idempotency_key": .idempotencyKey,
        ], required: ["album_id", "photo_ids"])
    }

    var addToAlbum: ToolDefinition {
        ToolDefinition(
            "photos_add_to_album",
            title: "Add to album",
            description: "Adds shared photos to a shared album the user owns, in the given order. Photos already in the album are skipped. Pass idempotency_key to resume a partial batch.",
            integration: .photos,
            access: .write,
            hints: ToolHints(idempotent: true),
            input: AddToAlbumInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let album = try await editableAlbum(input.albumId, grant)
            let (assets, missing) = try await sharedAssets(ids: input.photoIds, grant)
            return try await context.idempotent(key: input.idempotencyKey) { journal in
                let batch = try await Batch.run(assets, journal: journal, context: context) { _, asset in
                    if asset.albumIDs.contains(album.id) {
                        return ["photo_id": .string(asset.id), "already_in_album": true]
                    }
                    try await backendCall("Adding to the album") { try await backend.add(assetIDs: [asset.id], toAlbum: album.id) }
                    return ["photo_id": .string(asset.id)]
                }
                var extra: [String: JSONValue] = ["album_id": .string(album.id)]
                if !missing.isEmpty { extra["not_found"] = .array(missing.map(JSONValue.string)) }
                return ToolResult(structured: batch.structured(extra: extra), summary: "Added \(plural(batch.succeededCount, "photo")) to “\(album.title)”.")
            }
        }
    }

    struct FavoriteInput: ToolInput {
        var photoId: String
        var favorite: Bool

        enum CodingKeys: String, CodingKey, CaseIterable {
            case photoId = "photo_id"
            case favorite
        }

        static let schema = Schema.object(nil, [
            "photo_id": .string("The photo."),
            "favorite": .boolean("true to mark as a favorite, false to unmark."),
        ], required: ["photo_id", "favorite"])
    }

    var setFavorite: ToolDefinition {
        ToolDefinition(
            "photos_set_favorite",
            title: "Set favorite",
            description: "Sets a shared photo's favorite flag to the value given. Repeating the call has no further effect.",
            integration: .photos,
            access: .write,
            hints: ToolHints(idempotent: true),
            input: FavoriteInput.self
        ) { input, context in
            let grant = try await ready(context, .write)
            let (assets, _) = try await sharedAssets(ids: [input.photoId], grant)
            guard let asset = assets.first else { throw ToolError.notFound("The photo") }
            if asset.isFavorite != input.favorite {
                try await backendCall("Updating the photo") { try await backend.setFavorite(assetID: asset.id, input.favorite) }
            }
            struct Output: Encodable { var photoId: String; var favorite: Bool }
            return try .encoding(Output(photoId: asset.id, favorite: input.favorite))
        }
    }

    struct DeleteInput: ToolInput {
        var photoIds: [String]
        enum CodingKeys: String, CodingKey, CaseIterable { case photoIds = "photo_ids" }
        static let schema = Schema.object(nil, [
            "photo_ids": .array(of: .string(), "Photos to delete.", minItems: 1, maxItems: PhotosService.maxBatch),
        ], required: ["photo_ids"])
    }

    var delete: ToolDefinition {
        ToolDefinition(
            "photos_delete",
            title: "Delete photos",
            description: "Moves shared photos to Recently Deleted in Photos, where the user can recover them for 30 days. macOS asks the user to confirm.",
            integration: .photos,
            access: .delete,
            input: DeleteInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let (assets, missing) = try await sharedAssets(ids: input.photoIds, grant)
            if !assets.isEmpty {
                try await backendCall("Deleting photos") { try await backend.delete(assetIDs: assets.map(\.id)) }
            }
            var structured: [String: JSONValue] = ["deleted_count": .int(assets.count), "recoverable": true]
            if !missing.isEmpty { structured["not_found"] = .array(missing.map(JSONValue.string)) }
            return ToolResult(structured: .object(structured), summary: "Moved \(plural(assets.count, "item")) to Recently Deleted.")
        }
    }

    struct DeleteAlbumInput: ToolInput {
        var albumId: String
        enum CodingKeys: String, CodingKey, CaseIterable { case albumId = "album_id" }
        static let schema = Schema.object(nil, ["album_id": .string("The album to delete.")], required: ["album_id"])
    }

    var deleteAlbum: ToolDefinition {
        ToolDefinition(
            "photos_delete_album",
            title: "Delete album",
            description: "Deletes one of the user's own albums. The photos in it stay in the library. macOS may ask the user to confirm.",
            integration: .photos,
            access: .delete,
            input: DeleteAlbumInput.self
        ) { input, context in
            let grant = try await ready(context, .delete)
            let album = try await editableAlbum(input.albumId, grant)
            try await backendCall("Deleting the album") { try await backend.deleteAlbum(id: album.id) }
            context.unshare(Self.albumKey(album.id), in: .photos)
            struct Output: Encodable { var deleted: Bool; var albumId: String; var photosKept: Bool }
            return try .encoding(Output(deleted: true, albumId: album.id, photosKept: true), summary: "Deleted the album “\(album.title)”; its photos are still in the library.")
        }
    }
}
