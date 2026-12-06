import AppKit
import CoreLocation
import Foundation
import ImageIO
import os
import Photos
import UniformTypeIdentifiers

// MARK: - Backend abstraction

struct PhotoAlbumInfo: Sendable, Equatable {
    let id: String
    let title: String
    let isSmart: Bool
    let estimatedAssetCount: Int?
    let canAddContent: Bool
    let canDelete: Bool
}

struct PhotoCoordinate: Sendable, Equatable {
    let latitude: Double
    let longitude: Double
}

struct PhotoAssetInfo: Sendable, Equatable {
    let id: String
    let mediaType: String // "photo", "video", "audio", "unknown"
    let creationDate: Date?
    let modificationDate: Date?
    let pixelWidth: Int
    let pixelHeight: Int
    let isFavorite: Bool
    let duration: TimeInterval
    let location: PhotoCoordinate?
    let isScreenshot: Bool
    let isLivePhoto: Bool
    let isHidden: Bool
    let filename: String?
    let albumIDs: [String]
}

struct PhotoSearchCriteria: Sendable {
    var albumID: String?
    var createdAfter: Date?
    var createdBefore: Date?
    var mediaType: String? // "photo" or "video"
    var favoritesOnly = false
}

enum PhotoConfirmedChangeOutcome: Sendable {
    case succeeded
    case failed(String)
    case timedOut
}

protocol PhotosBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func albums() async throws -> [PhotoAlbumInfo]
    func album(id: String) async throws -> PhotoAlbumInfo?
    func assets(in albumID: String?, criteria: PhotoSearchCriteria, sharedAlbumIDs: Set<String>?) async throws -> [PhotoAssetInfo]
    func assets(ids: [String]) async throws -> [PhotoAssetInfo]
    func albumAssetIDs(albumID: String) async throws -> Set<String>
    func albumAssetCount(albumID: String) async throws -> Int
    func assetAlbumSummaries(assetID: String) async throws -> [(id: String, name: String)]
    func imageJPEG(assetID: String, maxPixels: Int) async -> Data?
    func analyze(
        assetIDs: [String],
        options: PhotoVision.Options,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> [String: PhotoVision.Result]
    func createAlbum(name: String) async throws -> PhotoAlbumInfo
    func addAssets(ids: [String], toAlbum albumID: String) async throws
    func setFavorite(assetID: String, favorite: Bool) async throws -> PhotoAssetInfo
    func deleteAssets(ids: [String], timeout: Duration) async -> PhotoConfirmedChangeOutcome
    func deleteAlbum(id: String, timeout: Duration, onSuccess: @escaping @Sendable () -> Void) async -> PhotoConfirmedChangeOutcome
}

// MARK: - Live PhotoKit backend

final class PhotoKitBackend: PhotosBackend, @unchecked Sendable {
    private let queue = DispatchQueue(
        label: "\(MacBridgeIPC.appBundleIdentifier).photos",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let smartSubtypes: [PHAssetCollectionSubtype] = [
        .smartAlbumFavorites, .smartAlbumRecentlyAdded, .smartAlbumScreenshots, .smartAlbumSelfPortraits,
        .smartAlbumVideos, .smartAlbumPanoramas, .smartAlbumLivePhotos, .smartAlbumBursts,
    ]

    private func perform<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try body())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func permission() async -> PermissionState { map(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }
    func requestPermission() async -> PermissionState { map(await PHPhotoLibrary.requestAuthorization(for: .readWrite)) }

    private func map(_ status: PHAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .authorized
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    func albums() async throws -> [PhotoAlbumInfo] {
        try await perform {
            Self.rawAlbums().map { Self.albumInfo($0.0, smart: $0.1) }
        }
    }

    func album(id: String) async throws -> PhotoAlbumInfo? {
        try await perform {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
                return nil
            }
            return Self.albumInfo(collection, smart: collection.assetCollectionType == .smartAlbum)
        }
    }

    func assets(in albumID: String?, criteria: PhotoSearchCriteria, sharedAlbumIDs: Set<String>?) async throws -> [PhotoAssetInfo] {
        try await perform {
            let opts = Self.fetchOptions(for: criteria)
            var results: [PHAsset] = []
            var seen = Set<String>()
            func collect(_ fetched: PHFetchResult<PHAsset>) {
                fetched.enumerateObjects { asset, _, _ in
                    if seen.insert(asset.localIdentifier).inserted {
                        results.append(asset)
                    }
                }
            }

            if let albumID {
                guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
                    throw ToolError.stale("Album \(albumID)")
                }
                collect(PHAsset.fetchAssets(in: collection, options: opts))
            } else if let sharedAlbumIDs {
                for (collection, _) in Self.rawAlbums() where sharedAlbumIDs.contains(collection.localIdentifier) {
                    collect(PHAsset.fetchAssets(in: collection, options: opts))
                }
                results.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
            } else {
                collect(PHAsset.fetchAssets(with: opts))
            }
            return results.map { Self.assetInfo($0, includeDetail: false) }
        }
    }

    func assets(ids: [String]) async throws -> [PhotoAssetInfo] {
        try await perform {
            var out: [PhotoAssetInfo] = []
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                out.append(Self.assetInfo(asset, includeDetail: true))
            }
            return out
        }
    }

    func albumAssetIDs(albumID: String) async throws -> Set<String> {
        try await perform {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
                return []
            }
            var ids = Set<String>()
            PHAsset.fetchAssets(in: collection, options: nil).enumerateObjects { asset, _, _ in
                ids.insert(asset.localIdentifier)
            }
            return ids
        }
    }

    func albumAssetCount(albumID: String) async throws -> Int {
        try await perform {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
                return 0
            }
            return PHAsset.fetchAssets(in: collection, options: nil).count
        }
    }

    func assetAlbumSummaries(assetID: String) async throws -> [(id: String, name: String)] {
        try await perform {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
                return []
            }
            var summaries: [(id: String, name: String)] = []
            for type in [PHAssetCollectionType.album, .smartAlbum] {
                PHAssetCollection.fetchAssetCollectionsContaining(asset, with: type, options: nil).enumerateObjects { c, _, _ in
                    summaries.append((c.localIdentifier, c.localizedTitle ?? ""))
                }
            }
            return summaries
        }
    }

    /// Downscales and JPEG-encodes via ImageIO instead of allocating huge uncompressed TIFF buffers.
    func imageJPEG(assetID: String, maxPixels: Int) async -> Data? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return nil
        }
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        let requestIDBox = OSAllocatedUnfairLock<PHImageRequestID>(initialState: PHInvalidImageRequestID)
        let once = OnceFlag()

        let rawData: Data? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let requestID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                    guard once.claim() else { return }
                    continuation.resume(returning: data)
                }
                requestIDBox.withLock { $0 = requestID }
                if Task.isCancelled {
                    PHImageManager.default().cancelImageRequest(requestID)
                    if once.claim() { continuation.resume(returning: nil) }
                }
            }
        } onCancel: {
            let requestID = requestIDBox.withLock { $0 }
            if requestID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(requestID)
            }
        }

        if let rawData, let jpeg = Self.encodeJPEG(from: rawData, maxPixels: maxPixels) {
            return jpeg
        }

        // Video poster fallback via requestImage.
        let imageOptions = PHImageRequestOptions()
        imageOptions.deliveryMode = .highQualityFormat
        imageOptions.resizeMode = .exact
        imageOptions.isNetworkAccessAllowed = true
        let size = maxPixels >= max(asset.pixelWidth, asset.pixelHeight)
            ? PHImageManagerMaximumSize
            : CGSize(width: maxPixels, height: maxPixels)
        let videoOnce = OnceFlag()
        let videoReqBox = OSAllocatedUnfairLock<PHImageRequestID>(initialState: PHInvalidImageRequestID)
        let image: NSImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let requestID = PHImageManager.default().requestImage(
                    for: asset,
                    targetSize: size,
                    contentMode: .aspectFit,
                    options: imageOptions
                ) { image, info in
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    let cancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                    let hasError = info?[PHImageErrorKey] != nil
                    guard (!degraded || cancelled || hasError), videoOnce.claim() else { return }
                    continuation.resume(returning: cancelled || hasError ? nil : image)
                }
                videoReqBox.withLock { $0 = requestID }
                if Task.isCancelled {
                    PHImageManager.default().cancelImageRequest(requestID)
                    if videoOnce.claim() { continuation.resume(returning: nil) }
                }
            }
        } onCancel: {
            let requestID = videoReqBox.withLock { $0 }
            if requestID != PHInvalidImageRequestID {
                PHImageManager.default().cancelImageRequest(requestID)
            }
        }
        guard let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return Self.encodeJPEG(cgImage: cgImage)
    }

    func analyze(
        assetIDs: [String],
        options: PhotoVision.Options,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> [String: PhotoVision.Result] {
        var byID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil).enumerateObjects { asset, _, _ in
            byID[asset.localIdentifier] = asset
        }
        let ordered = assetIDs.compactMap { byID[$0] }
        return await PhotoVision.analyze(ordered, options, progress: progress)
    }

    func createAlbum(name: String) async throws -> PhotoAlbumInfo {
        let placeholderBox = OSAllocatedUnfairLock<String?>(initialState: nil)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
                    .placeholderForCreatedAssetCollection.localIdentifier
                placeholderBox.withLock { $0 = id }
            }
        } catch {
            throw ToolError(.internal, "Could not create the album: \(error.localizedDescription)")
        }
        guard let id = placeholderBox.withLock({ $0 }) else {
            throw ToolError(.internal, "Photos did not return the new album.")
        }
        return PhotoAlbumInfo(id: id, title: name, isSmart: false, estimatedAssetCount: 0, canAddContent: true, canDelete: true)
    }

    func addAssets(ids: [String], toAlbum albumID: String) async throws {
        guard let target = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject else {
            throw ToolError.stale("Album \(albumID)")
        }
        var byID: [String: PHAsset] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            byID[asset.localIdentifier] = asset
        }
        let ordered = ids.compactMap { byID[$0] }
        guard !ordered.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: target)?.addAssets(ordered as NSArray)
        }
    }

    func setFavorite(assetID: String, favorite: Bool) async throws -> PhotoAssetInfo {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            throw ToolError.stale("The photo")
        }
        if asset.isFavorite != favorite {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest(for: asset).isFavorite = favorite
                }
            } catch {
                throw ToolError(.internal, "Could not update the photo: \(error.localizedDescription)")
            }
        }
        let fresh = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject ?? asset
        return Self.assetInfo(fresh, includeDetail: false)
    }

    func deleteAssets(ids: [String], timeout: Duration) async -> PhotoConfirmedChangeOutcome {
        var fetched: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            fetched.append(asset)
        }
        guard !fetched.isEmpty else { return .succeeded }
        let assetsBox = SendableBox(fetched as NSArray)
        await MainActor.run { NSApp.activate() }
        return await Self.performConfirmedChange(timeout: timeout) {
            PHAssetChangeRequest.deleteAssets(assetsBox.value)
        }
    }

    func deleteAlbum(
        id: String,
        timeout: Duration,
        onSuccess: @escaping @Sendable () -> Void
    ) async -> PhotoConfirmedChangeOutcome {
        guard let target = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject else {
            return .failed("Album not found.")
        }
        let targetBox = SendableBox([target] as NSArray)
        await MainActor.run { NSApp.activate() }
        return await Self.performConfirmedChange(timeout: timeout, {
            PHAssetCollectionChangeRequest.deleteAssetCollections(targetBox.value)
        }, onSuccess: onSuccess)
    }

    // MARK: Helpers

    private static func performConfirmedChange(
        timeout: Duration,
        _ change: @escaping @Sendable () -> Void,
        onSuccess: @escaping @Sendable () -> Void = {}
    ) async -> PhotoConfirmedChangeOutcome {
        let once = OnceFlag()
        return await withCheckedContinuation { continuation in
            let timer = Task {
                try? await Task.sleep(for: timeout)
                if !Task.isCancelled, once.claim() {
                    continuation.resume(returning: .timedOut)
                }
            }
            Task {
                let outcome: PhotoConfirmedChangeOutcome
                do {
                    try await PHPhotoLibrary.shared().performChanges(change)
                    onSuccess()
                    outcome = .succeeded
                } catch {
                    outcome = .failed(error.localizedDescription)
                }
                timer.cancel()
                if once.claim() {
                    continuation.resume(returning: outcome)
                }
            }
        }
    }

    private static func encodeJPEG(from data: Data, maxPixels: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return encodeJPEG(cgImage: thumbnail)
    }

    private static func encodeJPEG(cgImage: CGImage) -> Data? {
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(mutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    private static func rawAlbums() -> [(PHAssetCollection, Bool)] {
        var out: [(PHAssetCollection, Bool)] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { c, _, _ in
            out.append((c, false))
        }
        for subtype in smartSubtypes {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil).enumerateObjects { c, _, _ in
                out.append((c, true))
            }
        }
        return out
    }

    private static func albumInfo(_ collection: PHAssetCollection, smart: Bool) -> PhotoAlbumInfo {
        PhotoAlbumInfo(
            id: collection.localIdentifier,
            title: collection.localizedTitle ?? "Untitled",
            isSmart: smart,
            estimatedAssetCount: collection.estimatedAssetCount == NSNotFound ? nil : collection.estimatedAssetCount,
            canAddContent: !smart && collection.canPerform(.addContent),
            canDelete: !smart && collection.assetCollectionType == .album && collection.canPerform(.delete)
        )
    }

    private static func fetchOptions(for criteria: PhotoSearchCriteria) -> PHFetchOptions {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var predicates: [NSPredicate] = []
        if let after = criteria.createdAfter {
            predicates.append(NSPredicate(format: "creationDate >= %@", after as NSDate))
        }
        if let before = criteria.createdBefore {
            predicates.append(NSPredicate(format: "creationDate < %@", before as NSDate))
        }
        switch criteria.mediaType {
        case "photo":
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue))
        case "video":
            predicates.append(NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue))
        default:
            break
        }
        if criteria.favoritesOnly {
            predicates.append(NSPredicate(format: "favorite == YES"))
        }
        opts.predicate = predicates.isEmpty ? nil : NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
        return opts
    }

    private static func assetInfo(_ asset: PHAsset, includeDetail: Bool) -> PhotoAssetInfo {
        let mediaType: String
        switch asset.mediaType {
        case .image: mediaType = "photo"
        case .video: mediaType = "video"
        case .audio: mediaType = "audio"
        default: mediaType = "unknown"
        }
        let filename = includeDetail ? PHAssetResource.assetResources(for: asset).first?.originalFilename : nil
        var albumIDs: [String] = []
        if includeDetail {
            for type in [PHAssetCollectionType.album, .smartAlbum] {
                PHAssetCollection.fetchAssetCollectionsContaining(asset, with: type, options: nil).enumerateObjects { c, _, _ in
                    albumIDs.append(c.localIdentifier)
                }
            }
        }
        return PhotoAssetInfo(
            id: asset.localIdentifier,
            mediaType: mediaType,
            creationDate: asset.creationDate,
            modificationDate: asset.modificationDate,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            isFavorite: asset.isFavorite,
            duration: asset.duration,
            location: asset.location.map { PhotoCoordinate(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) },
            isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot),
            isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
            isHidden: asset.isHidden,
            filename: filename,
            albumIDs: albumIDs
        )
    }
}

// MARK: - Provider

/// Photos via PhotoKit. Grant keys: `library` (every photo) or `album:<localIdentifier>`.
/// Location is withheld unless the user opts in (option `include_location`).
final class PhotosProvider: IntegrationProvider {
    static let shared = PhotosProvider()
    let integration = Integration.photos
    let privacySettingsURL = Providers.privacyURL("Privacy_Photos")
    static let includeLocationOption = "include_location"
    static let defaultImageSize = 1568

    private let backend: any PhotosBackend

    init(backend: any PhotosBackend = PhotoKitBackend()) {
        self.backend = backend
    }

    func permission() async -> PermissionState { await backend.permission() }
    func requestPermission() async -> PermissionState { await backend.requestPermission() }

    func resources() async throws -> [ResourceItem] {
        try await requirePermission()
        var items = [ResourceItem(id: "library", title: "Entire Photo Library", group: "Library")]
        for album in try await backend.albums() {
            items.append(ResourceItem(
                id: "album:\(album.id)",
                title: album.title,
                group: album.isSmart ? "Smart Albums" : "My Albums"
            ))
        }
        return items
    }

    // MARK: Grant helpers

    private func sharedAlbumIDs(_ grant: IntegrationGrant) -> Set<String> {
        Set(grant.selected.compactMap { $0.hasPrefix("album:") ? String($0.dropFirst(6)) : nil })
    }

    private func requireAlbum(_ id: String, _ grant: IntegrationGrant) async throws -> PhotoAlbumInfo {
        guard let album = try await backend.album(id: id) else {
            throw ToolError.stale("Album \(id)")
        }
        guard grant.selected.contains("library") || grant.selected.contains("album:\(id)") else {
            throw ToolError.notShared("That album", integration: .photos)
        }
        return album
    }

    private func isShared(_ asset: PhotoAssetInfo, _ grant: IntegrationGrant) -> Bool {
        if grant.selected.contains("library") { return true }
        return asset.albumIDs.contains { grant.selected.contains("album:\($0)") }
    }

    private func requireAsset(_ id: String, _ grant: IntegrationGrant) async throws -> PhotoAssetInfo {
        guard let asset = try await backend.assets(ids: [id]).first else {
            throw ToolError.stale("The photo")
        }
        guard isShared(asset, grant) else {
            throw ToolError.notShared("That photo", integration: .photos)
        }
        return asset
    }

    private func sharedAssets(
        _ grant: IntegrationGrant,
        albumID: String? = nil,
        criteria: PhotoSearchCriteria = PhotoSearchCriteria()
    ) async throws -> [PhotoAssetInfo] {
        if let albumID {
            _ = try await requireAlbum(albumID, grant)
            return try await backend.assets(in: albumID, criteria: criteria, sharedAlbumIDs: nil)
        }
        if grant.selected.contains("library") {
            return try await backend.assets(in: nil, criteria: criteria, sharedAlbumIDs: nil)
        }
        let sharedIDs = sharedAlbumIDs(grant)
        let existingAlbums = try await backend.albums().filter { sharedIDs.contains($0.id) }
        guard !existingAlbums.isEmpty else {
            throw ToolError(
                .notShared,
                "No photo albums are shared.",
                remedy: "Ask the user to choose albums in MacBridgeMCP Settings › Photos."
            )
        }
        return try await backend.assets(in: nil, criteria: criteria, sharedAlbumIDs: Set(existingAlbums.map(\.id)))
    }

    // MARK: JSON

    private func assetJSON(
        _ asset: PhotoAssetInfo,
        _ grant: IntegrationGrant,
        detail: Bool,
        albums: [(id: String, name: String)] = []
    ) -> JSONValue {
        var object: [String: JSONValue] = [
            "photo_id": .string(asset.id),
            "media_type": .string(asset.mediaType),
            "created": .from(asset.creationDate.map { DateCodec.iso($0, tz: .current) }),
            "width": .int(asset.pixelWidth),
            "height": .int(asset.pixelHeight),
            "favorite": .bool(asset.isFavorite),
        ]
        if asset.mediaType == "video" {
            object["duration_seconds"] = .int(Int(asset.duration))
        }
        if grant.has(Self.includeLocationOption), let loc = asset.location {
            object["location"] = [
                "latitude": .double((loc.latitude * 1000).rounded() / 1000),
                "longitude": .double((loc.longitude * 1000).rounded() / 1000),
            ]
        }
        if asset.isScreenshot { object["is_screenshot"] = true }
        if detail {
            object["filename"] = .from(asset.filename)
            object["modified"] = .from(asset.modificationDate.map { DateCodec.iso($0, tz: .current) })
            object["is_live_photo"] = .bool(asset.isLivePhoto)
            object["hidden"] = .bool(asset.isHidden)
            let visibleAlbums = albums.filter {
                grant.selected.contains("library") || grant.selected.contains("album:\($0.id)")
            }
            object["albums"] = .array(visibleAlbums.map {
                ["id": .string($0.id), "name": .string($0.name)]
            })
        }
        return .object(object)
    }

    // MARK: Scope

    static let scopeInput: [String: JSONValue] = [
        "photo_ids": Schema.stringArray("Specific photos to use"),
        "album_id": Schema.string("Or: every photo in this shared album"),
        "created_after": Schema.string("Date or date-time (with album_id or alone: the whole shared library)"),
        "created_before": Schema.string("Date or date-time; a date includes that day"),
        "time_zone": Schema.timeZone,
    ]

    struct Scope {
        var assets: [PhotoAssetInfo]
        var explicit = false
        var notFound: [String] = []
        var notImages: [String] = []

        var skippedJSON: [String: JSONValue] {
            [
                "not_found": notFound.isEmpty ? .null : .strings(notFound),
                "not_images": notImages.isEmpty ? .null : .strings(notImages),
            ]
        }
    }

    private func scopeAssets(_ args: Args, _ grant: IntegrationGrant) async throws -> Scope {
        if let ids = try args.stringArray("photo_ids") {
            guard !ids.isEmpty else {
                throw ToolError.invalid("photo_ids is empty. Pass at least one id, or omit it and use album_id or a date range.")
            }
            let fetched = try await backend.assets(ids: ids)
            let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
            var scope = Scope(assets: [], explicit: true)
            for id in ids {
                guard let asset = byID[id] else { scope.notFound.append(id); continue }
                guard isShared(asset, grant) else { throw ToolError.notShared("Photo \(id)", integration: .photos) }
                if asset.mediaType == "photo" { scope.assets.append(asset) } else { scope.notImages.append(id) }
            }
            return scope
        }
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        var criteria = PhotoSearchCriteria(mediaType: "photo")
        if let after = try args.string("created_after") {
            criteria.createdAfter = try DateCodec.instant(after, field: "created_after", tz: tz)
        }
        if let before = try args.string("created_before") {
            criteria.createdBefore = try DateCodec.exclusiveRangeEnd(before, field: "created_before", tz: tz)
        }
        return Scope(assets: try await sharedAssets(grant, albumID: try args.string("album_id"), criteria: criteria))
    }

    // MARK: Tools

    var tools: [ToolSpec] {
        let item = Schema.anyObject
        return [
            ToolSpec(
                name: "photos_list_albums",
                integration: .photos,
                access: .read,
                title: "List photo albums",
                description: "Lists the photo albums the user shared (or all albums if the whole library is shared).",
                input: Schema.object([:]),
                output: Schema.listOutput("albums", item: item, paged: false),
                handler: { [self] args, ctx in try await listAlbums(args, ctx) }
            ),
            ToolSpec(
                name: "photos_search",
                integration: .photos,
                access: .read,
                title: "Search photos",
                description: "Finds photos and videos by date, album, media type, favorites, screenshots, or location (if allowed). Returns metadata only, newest first. Use photos_analyze to judge content or quality.",
                input: Schema.object([
                    "album_id": Schema.string("Limit to one shared album"),
                    "created_after": Schema.string("Date or date-time"),
                    "created_before": Schema.string("Date or date-time; a date includes that day"),
                    "media_type": Schema.string("Default any", enum: ["any", "photo", "video"]),
                    "favorites_only": Schema.boolean("Only favorites"),
                    "near_latitude": Schema.number("Latitude for a location filter"),
                    "near_longitude": Schema.number("Longitude"),
                    "radius_km": Schema.number("Radius for the location filter (default 1)"),
                    "screenshots": Schema.string("Screenshot filter (default any)", enum: ["any", "only", "exclude"]),
                    "time_zone": Schema.timeZone,
                    "limit": Schema.limit,
                    "cursor": Schema.cursor,
                ]),
                output: Schema.listOutput("photos", item: item),
                handler: { [self] args, ctx in try await searchPhotos(args, ctx) }
            ),
            ToolSpec(
                name: "photos_get",
                integration: .photos,
                access: .read,
                title: "Get photo",
                description: "Returns a photo's metadata and, if include_image is true, the photo as a JPEG. image_size sets the longest edge; a value at or above the photo's dimensions returns full resolution.",
                input: Schema.object([
                    "photo_id": Schema.string("photo_id from photos_search"),
                    "include_image": Schema.boolean("Return the photo as a JPEG (default false)"),
                    "image_size": Schema.integer("Longest edge in pixels (default \(Self.defaultImageSize))", min: 64),
                ], required: ["photo_id"]),
                output: Schema.output(["photo": item], required: ["photo"]),
                handler: { [self] args, ctx in try await getPhoto(args, ctx) }
            ),
            ToolSpec(
                name: "photos_analyze",
                integration: .photos,
                access: .read,
                title: "Analyze photos",
                description: "Runs Apple Vision on the Mac, live and at full resolution, over the given photos (photo_ids) or every photo in a scope (album and/or date range), with the requests and options you choose: quality (score -1 to 1 and utility flag for receipts/documents/screenshots), labels, faces (capture quality), text (OCR), barcodes, saliency, horizon, animals, humans, document. Optional filters and sorting keep the output small. Takes time on large scopes; progress is reported.",
                input: Schema.object(Self.scopeInput.merging([
                    "requests": Schema.array(Schema.string("Vision request", enum: PhotoVision.Request.allCases.map(\.rawValue)), "Requests to run (default quality and labels)"),
                    "text_languages": Schema.stringArray("Languages for text recognition, e.g. [\"en-US\", \"ko-KR\"]; default auto-detect"),
                    "min_text_height": Schema.number("Ignore text smaller than this fraction of image height (0–1)"),
                    "label_min_confidence": Schema.number("Minimum label confidence, 0–1 (default 0.3)"),
                    "max_labels": Schema.integer("Labels per photo (default 8)", min: 1),
                    "min_quality": Schema.number("Only return photos with quality at least this (-1 to 1)"),
                    "max_quality": Schema.number("Only return photos with quality at most this (-1 to 1)"),
                    "utility": Schema.string("Utility shot filter (default any)", enum: ["any", "only", "exclude"]),
                    "label": Schema.string("Only return photos with a label containing this text"),
                    "text_contains": Schema.string("Only return photos whose recognized text contains this"),
                    "min_faces": Schema.integer("Only return photos with at least this many faces", min: 0),
                    "sort": Schema.string("Default newest", enum: ["newest", "oldest", "quality_low", "quality_high"]),
                    "limit": Schema.integer("Results to return after filtering (default 100)", min: 1),
                ]) { a, _ in a }),
                output: Schema.output([
                    "results": ["type": "array", "items": item],
                    "analyzed_count": ["type": "integer"],
                    "matched_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                    "not_found": ["type": "array", "items": ["type": "string"]],
                    "not_images": ["type": "array", "items": ["type": "string"]],
                ], required: ["results"]),
                handler: { [self] args, ctx in try await analyzePhotos(args, ctx) }
            ),
            ToolSpec(
                name: "photos_find_similar",
                integration: .photos,
                access: .read,
                title: "Find similar photos",
                description: "Groups near-duplicate photos using Apple Vision image fingerprints, computed live on the Mac. Scope with photo_ids (compares every pair in the set) or an album/date range (compares photos taken within time_window_seconds of each other). Distances run 0 (identical) to about 1.4; unrelated photos are rarely under 0.7. Each group lists its photos oldest first, with quality and face scores, favorite status, and dimensions, for you to choose from. Progress is reported.",
                input: Schema.object(Self.scopeInput.merging([
                    "threshold": Schema.number("Group photos closer than this distance (default 0.4; ~0.25 near-identical, ~0.55 same subject)"),
                    "time_window_seconds": Schema.integer("For album/date scopes, compare photos taken within this many seconds: 5, 10, 15, 20, 25, or 30 (default 10)", min: 5),
                    "include_screenshots": Schema.boolean("Include screenshots (default true)"),
                    "include_distances": Schema.boolean("Also return each grouped pair's distance (default false)"),
                    "limit": Schema.integer("Groups to return, newest first (default 50)", min: 1),
                ]) { a, _ in a }),
                output: Schema.output([
                    "groups": ["type": "array", "items": item],
                    "total_groups": ["type": "integer"],
                    "analyzed_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                    "not_found": ["type": "array", "items": ["type": "string"]],
                    "not_images": ["type": "array", "items": ["type": "string"]],
                ], required: ["groups"]),
                handler: { [self] args, ctx in try await findSimilar(args, ctx) }
            ),
            ToolSpec(
                name: "photos_delete",
                integration: .photos,
                access: .delete,
                title: "Delete photos",
                description: "Moves shared photos to Recently Deleted in Photos, where the user can recover them for 30 days. macOS asks the user to confirm each deletion.",
                input: Schema.object(["photo_ids": Schema.stringArray("photo_ids to delete", maxItems: 500)], required: ["photo_ids"]),
                output: Schema.output([
                    "deleted_count": ["type": "integer"],
                    "not_found": ["type": "array", "items": ["type": "string"]],
                ], required: ["deleted_count"]),
                handler: { [self] args, ctx in try await deletePhotos(args, ctx) }
            ),
            ToolSpec(
                name: "photos_create_album",
                integration: .photos,
                access: .write,
                title: "Create photo album",
                description: "Creates an album in Photos. It is shared automatically. Use idempotency_key to avoid duplicates.",
                input: Schema.object(["name": Schema.string("Album name"), "idempotency_key": Schema.idempotencyKey], required: ["name"]),
                output: Schema.output(["album": item], required: ["album"]),
                handler: { [self] args, ctx in try await createAlbum(args, ctx) }
            ),
            ToolSpec(
                name: "photos_add_to_album",
                integration: .photos,
                access: .write,
                title: "Add photos to album",
                description: "Adds shared photos to a shared album you can edit, in the given order. Photos already in the album are skipped. Use idempotency_key to resume a partial batch.",
                input: Schema.object([
                    "album_id": Schema.string("Shared, editable album id"),
                    "photo_ids": Schema.stringArray("photo_ids in order", maxItems: 500),
                    "idempotency_key": Schema.idempotencyKey,
                ], required: ["album_id", "photo_ids"]),
                output: Schema.output([
                    "added_count": ["type": "integer"],
                    "skipped_count": ["type": "integer"],
                    "failed_count": ["type": "integer"],
                ], required: ["added_count"]),
                handler: { [self] args, ctx in try await addToAlbum(args, ctx) }
            ),
            ToolSpec(
                name: "photos_delete_album",
                integration: .photos,
                access: .delete,
                title: "Delete photo album",
                description: "Deletes one of the user's own albums. The photos in it stay in the library. macOS may ask the user to confirm.",
                input: Schema.object(["album_id": Schema.string("Shared album id")], required: ["album_id"]),
                output: Schema.output(["deleted": ["type": "boolean"], "photos_kept": ["type": "integer"]]),
                handler: { [self] args, ctx in try await deleteAlbum(args, ctx) }
            ),
            ToolSpec(
                name: "photos_set_favorite",
                integration: .photos,
                access: .write,
                title: "Set favorite",
                description: "Sets a shared photo's favorite flag to the explicit value given. Repeating the call has no further effect.",
                input: Schema.object([
                    "photo_id": Schema.string("photo_id"),
                    "favorite": Schema.boolean("true to favorite, false to unfavorite"),
                ], required: ["photo_id", "favorite"]),
                output: Schema.output(["photo": item, "changed": ["type": "boolean"]], required: ["photo"]),
                idempotent: true,
                handler: { [self] args, ctx in try await setFavorite(args, ctx) }
            ),
        ]
    }

    // MARK: Handlers

    private func listAlbums(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .read)
        try await requirePermission()
        let all = try await backend.albums()
        let entireLibrary = grant.selected.contains("library")
        let visible = entireLibrary ? all : all.filter { grant.selected.contains("album:\($0.id)") }
        return ToolOutput([
            "albums": .array(visible.map { album in
                .compact([
                    "id": .string(album.id),
                    "name": .string(album.title),
                    "smart": .bool(album.isSmart),
                    "count": .from(album.estimatedAssetCount),
                    "can_add": .bool(album.canAddContent && grant.writesEnabled),
                ])
            }),
            "entire_library_shared": .bool(entireLibrary),
        ])
    }

    private func searchPhotos(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .read)
        try await requirePermission()
        let tz = try DateCodec.timeZone(args.string("time_zone"))
        var criteria = PhotoSearchCriteria()
        if let after = try args.string("created_after") {
            criteria.createdAfter = try DateCodec.instant(after, field: "created_after", tz: tz)
        }
        if let before = try args.string("created_before") {
            criteria.createdBefore = try DateCodec.exclusiveRangeEnd(before, field: "created_before", tz: tz)
        }
        let mediaType = try args.oneOf("media_type", ["any", "photo", "video"])
        if mediaType == "photo" || mediaType == "video" {
            criteria.mediaType = mediaType
        }
        criteria.favoritesOnly = try args.bool("favorites_only") == true

        var results = try await sharedAssets(grant, albumID: try args.string("album_id"), criteria: criteria)
        switch try args.oneOf("screenshots", ["any", "only", "exclude"]) {
        case "only": results = results.filter(\.isScreenshot)
        case "exclude": results = results.filter { !$0.isScreenshot }
        default: break
        }

        if args.has("near_latitude") || args.has("near_longitude") {
            guard grant.has(Self.includeLocationOption) else {
                throw ToolError(
                    .unsupported,
                    "Location search is off.",
                    remedy: "The user can allow photo locations in MacBridgeMCP Settings › Photos."
                )
            }
            let lat = try args.requiredDouble("near_latitude", min: -90, max: 90)
            let lon = try args.requiredDouble("near_longitude", min: -180, max: 180)
            let radiusMeters = try (args.double("radius_km", min: 0.01, max: 20_000) ?? 1) * 1000
            let center = CLLocation(latitude: lat, longitude: lon)
            results = results.filter { asset in
                guard let loc = asset.location else { return false }
                return CLLocation(latitude: loc.latitude, longitude: loc.longitude).distance(from: center) <= radiusMeters
            }
        }

        let page = try Paging.page(results, args: args, limit: args.limit())
        return ToolOutput(.compact([
            "photos": .array(page.items.map { assetJSON($0, grant, detail: false) }),
            "total": .int(results.count),
            "next_cursor": .from(page.next),
        ]))
    }

    private func getPhoto(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .read)
        try await requirePermission()
        let asset = try await requireAsset(args.requiredString("photo_id"), grant)
        var extra: [JSONValue] = []
        if try args.bool("include_image") == true {
            guard asset.mediaType == "photo" || asset.mediaType == "video" else {
                throw ToolError(.unsupported, "This item has no image.")
            }
            let maxPixels = try args.int("image_size", min: 64) ?? Self.defaultImageSize
            guard let jpeg = await backend.imageJPEG(assetID: asset.id, maxPixels: maxPixels) else {
                throw ToolError(
                    .appNotAvailable,
                    "Could not load this photo.",
                    remedy: "If it is stored only in iCloud, check the Mac is online and retry."
                )
            }
            extra.append(["type": "image", "data": .string(jpeg.base64EncodedString()), "mimeType": "image/jpeg"])
        }
        let albums = try await backend.assetAlbumSummaries(assetID: asset.id)
        return ToolOutput(["photo": assetJSON(asset, grant, detail: true, albums: albums)], extraContent: extra)
    }

    private func analyzePhotos(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .read)
        try await requirePermission()
        var options = PhotoVision.Options()
        if let requests = try args.stringArray("requests") {
            options.requests = Set(try requests.map { name in
                guard let req = PhotoVision.Request(rawValue: name) else {
                    throw ToolError.invalid("Unknown request “\(name)”.")
                }
                return req
            })
        }
        options.textLanguages = try args.stringArray("text_languages")
        options.minTextHeight = try args.double("min_text_height", min: 0, max: 1).map(Float.init)
        if let confidence = try args.double("label_min_confidence", min: 0, max: 1) {
            options.labelMinConfidence = Float(confidence)
        }
        if let maxLabels = try args.int("max_labels", min: 1) {
            options.maxLabels = maxLabels
        }
        let minQuality = try args.double("min_quality", min: -1, max: 1)
        let maxQuality = try args.double("max_quality", min: -1, max: 1)
        let utility = try args.oneOf("utility", ["any", "only", "exclude"]) ?? "any"
        let label = try args.string("label")?.lowercased()
        let textQuery = try args.string("text_contains")?.lowercased()
        let minFaces = try args.int("min_faces", min: 0)

        if minQuality != nil || maxQuality != nil || utility != "any" { options.requests.insert(.quality) }
        if label != nil { options.requests.insert(.labels) }
        if textQuery != nil { options.requests.insert(.text) }
        if minFaces != nil { options.requests.insert(.faces) }

        let scope = try await scopeAssets(args, grant)
        let assets = scope.assets
        let results = await backend.analyze(assetIDs: assets.map(\.id), options: options) { done, total in
            ctx.progress(done, total, "Analyzed \(done) of \(total) photos")
        }
        try Task.checkCancellation()

        var matched = assets.filter { asset in
            guard let result = results[asset.id], !result.failed else { return false }
            if let minQuality { guard let q = result.quality, Double(q) >= minQuality else { return false } }
            if let maxQuality { guard let q = result.quality, Double(q) <= maxQuality else { return false } }
            if utility == "only", result.isUtility != true { return false }
            if utility == "exclude", result.isUtility == true { return false }
            if let label, !result.labels.contains(where: { $0.0.lowercased().contains(label) }) { return false }
            if let textQuery, !(result.text?.lowercased().contains(textQuery) ?? false) { return false }
            if let minFaces, (result.json["faces"]?.arrayValue?.count ?? 0) < minFaces { return false }
            return true
        }
        switch try args.oneOf("sort", ["newest", "oldest", "quality_low", "quality_high"]) {
        case "oldest":
            matched.sort { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }
        case "quality_low":
            matched.sort { (results[$0.id]?.quality ?? 2) < (results[$1.id]?.quality ?? 2) }
        case "quality_high":
            matched.sort { (results[$0.id]?.quality ?? -2) > (results[$1.id]?.quality ?? -2) }
        default:
            matched.sort { ($0.creationDate ?? .distantPast) > ($1.creationDate ?? .distantPast) }
        }

        let limit = try args.int("limit", min: 1) ?? 100
        let outputItems: [JSONValue] = matched.prefix(limit).map { asset in
            var object = assetJSON(asset, grant, detail: false).objectValue ?? [:]
            object.merge(results[asset.id]?.json ?? [:]) { _, new in new }
            return .object(object)
        }
        let failed = results.values.filter(\.failed).count
        return ToolOutput(
            .compact([
                "results": .array(outputItems),
                "analyzed_count": .int(assets.count - failed),
                "matched_count": .int(matched.count),
                "failed_count": failed > 0 ? .int(failed) : .null,
            ].merging(scope.skippedJSON) { a, _ in a }),
            summary: "Analyzed \(assets.count - failed) photos; \(matched.count) matched."
        )
    }

    private func findSimilar(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .read)
        try await requirePermission()
        let scope = try await scopeAssets(args, grant)
        var assets = scope.assets
        if try args.bool("include_screenshots") == false {
            assets = assets.filter { !$0.isScreenshot }
        }
        assets.sort { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }

        let threshold = Float(try args.double("threshold", min: 0.001, max: 2.0) ?? 0.4)
        let windowSeconds = try args.int("time_window_seconds", min: 5) ?? 10
        guard windowSeconds <= 30, windowSeconds % 5 == 0 else {
            throw ToolError.invalid("time_window_seconds must be 5, 10, 15, 20, 25, or 30.")
        }
        let window: TimeInterval = scope.explicit ? 0 : TimeInterval(windowSeconds)

        var options = PhotoVision.Options()
        options.requests = [.quality, .faces]
        options.fingerprint = true
        let results = await backend.analyze(assetIDs: assets.map(\.id), options: options) { done, total in
            ctx.progress(done, total, "Fingerprinted \(done) of \(total) photos")
        }
        try Task.checkCancellation()

        let items = assets.compactMap { asset -> (asset: PhotoAssetInfo, fingerprint: [Float])? in
            guard let fp = results[asset.id]?.fingerprint, !fp.isEmpty else { return nil }
            return (asset, fp)
        }

        var parent = Array(items.indices)
        func find(_ node: Int) -> Int {
            var current = node
            while parent[current] != current {
                parent[current] = parent[parent[current]]
                current = parent[current]
            }
            return current
        }
        var pairs: [(Int, Int, Float)] = []
        for i in items.indices {
            if i % 256 == 0 { try Task.checkCancellation() }
            let ti = items[i].asset.creationDate ?? .distantPast
            var j = i + 1
            while j < items.count {
                if window > 0, (items[j].asset.creationDate ?? .distantPast).timeIntervalSince(ti) > window { break }
                let dist = PhotoVision.distance(items[i].fingerprint, items[j].fingerprint)
                if dist < threshold {
                    pairs.append((i, j, dist))
                    let rootA = find(i)
                    let rootB = find(j)
                    if rootA != rootB { parent[rootB] = rootA }
                }
                j += 1
            }
        }

        var clusters: [Int: [Int]] = [:]
        for i in items.indices { clusters[find(i), default: []].append(i) }
        let groups = clusters.values
            .filter { $0.count > 1 }
            .sorted {
                ($0.compactMap { items[$0].asset.creationDate }.max() ?? .distantPast)
                    > ($1.compactMap { items[$0].asset.creationDate }.max() ?? .distantPast)
            }

        let withDistances = try args.bool("include_distances") ?? false
        let limit = try args.int("limit", min: 1) ?? 50
        let outputGroups: [JSONValue] = groups.prefix(limit).map { group in
            var object: [String: JSONValue] = [
                "photos": .array(group.map { index in
                    var photo = assetJSON(items[index].asset, grant, detail: false).objectValue ?? [:]
                    let result = results[items[index].asset.id]
                    photo["quality_score"] = result?.json["quality_score"] ?? .null
                    if let bestFace = result?.bestFace {
                        photo["best_face_quality"] = .double((Double(bestFace) * 100).rounded() / 100)
                    }
                    return .object(photo)
                }),
            ]
            if withDistances {
                let members = Set(group)
                object["distances"] = .array(pairs.filter { members.contains($0.0) && members.contains($0.1) }.map {
                    [
                        "a": .string(items[$0.0].asset.id),
                        "b": .string(items[$0.1].asset.id),
                        "distance": .double((Double($0.2) * 1000).rounded() / 1000),
                    ]
                })
            }
            return .object(object)
        }
        let failed = assets.count - items.count
        return ToolOutput(
            .compact([
                "groups": .array(outputGroups),
                "total_groups": .int(groups.count),
                "analyzed_count": .int(items.count),
                "failed_count": failed > 0 ? .int(failed) : .null,
            ].merging(scope.skippedJSON) { a, _ in a }),
            summary: "\(groups.count) group\(groups.count == 1 ? "" : "s") of similar photos among \(items.count) analyzed."
        )
    }

    private func deletePhotos(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .delete)
        try await requirePermission()
        let ids = try args.stringArray("photo_ids") ?? []
        guard !ids.isEmpty, ids.count <= 500 else {
            throw ToolError.invalid("Provide 1–500 photo_ids.")
        }
        let assets = try await backend.assets(ids: ids)
        for asset in assets where !isShared(asset, grant) {
            throw ToolError.notShared("Photo \(asset.id)", integration: .photos)
        }
        let missing = Set(ids).subtracting(assets.map(\.id))
        guard !assets.isEmpty else {
            return ToolOutput(["deleted_count": 0, "not_found": .strings(Array(missing))])
        }
        switch await backend.deleteAssets(ids: assets.map(\.id), timeout: .seconds(120)) {
        case .succeeded:
            break
        case .failed(let message):
            throw ToolError(
                .conflict,
                "The photos were not deleted: \(message)",
                remedy: "The user may have declined macOS's confirmation."
            )
        case .timedOut:
            throw ToolError(
                .conflict,
                "macOS is waiting for the user to confirm deleting the photos.",
                remedy: "Ask the user to respond to the confirmation on screen, then check with photos_search."
            )
        }
        return ToolOutput(
            .compact([
                "deleted_count": .int(assets.count),
                "not_found": missing.isEmpty ? .null : .strings(Array(missing)),
            ]),
            summary: "Moved \(assets.count) photo\(assets.count == 1 ? "" : "s") to Recently Deleted."
        )
    }

    private func createAlbum(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        _ = try ctx.require(.photos, .write)
        try await requirePermission()
        let name = try args.requiredString("name")
        return try await Idempotent.run(tool: "photos_create_album", args: args, context: ctx) { _ in
            let created = try await backend.createAlbum(name: name)
            ctx.grantStore.update(.photos) { $0.selected.insert("album:\(created.id)") }
            return ToolOutput(["album": ["id": .string(created.id), "name": .string(created.title)]])
        }
    }

    private func addToAlbum(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .write)
        try await requirePermission()
        let target = try await requireAlbum(args.requiredString("album_id"), grant)
        guard !target.isSmart, target.canAddContent else {
            throw ToolError(.unsupported, "Photos can only be added to your own regular albums, not smart or shared albums.")
        }
        let ids = try args.stringArray("photo_ids") ?? []
        guard !ids.isEmpty, ids.count <= 500 else {
            throw ToolError.invalid("Provide 1–500 photo_ids.")
        }
        // Batch-fetch all requested assets and validate every one is shared.
        let fetched = try await backend.assets(ids: ids)
        let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        let orderedAssets: [PhotoAssetInfo] = try ids.map { id in
            guard let asset = byID[id] else { throw ToolError.stale("The photo") }
            guard isShared(asset, grant) else { throw ToolError.notShared("That photo", integration: .photos) }
            return asset
        }
        var existing = try await backend.albumAssetIDs(albumID: target.id)

        return try await Idempotent.run(tool: "photos_add_to_album", args: args, context: ctx) { journal in
            var added = 0
            var skipped = 0
            var failed = 0
            var failure: JSONValue = .null

            for (batchIndex, start) in stride(from: 0, to: orderedAssets.count, by: 100).enumerated() {
                let batch = Array(orderedAssets[start..<min(orderedAssets.count, start + 100)])
                if let done = journal.completed("batch:\(batchIndex)") {
                    let count = done["count"]?.intValue ?? 0
                    added += count
                    skipped += batch.count - count
                    for asset in batch { existing.insert(asset.id) }
                    continue
                }
                var missing: [PhotoAssetInfo] = []
                for asset in batch where !existing.contains(asset.id) {
                    missing.append(asset)
                    existing.insert(asset.id)
                }
                do {
                    if !missing.isEmpty {
                        try await backend.addAssets(ids: missing.map(\.id), toAlbum: target.id)
                    }
                    await journal.record("batch:\(batchIndex)", ["count": .int(missing.count)])
                    added += missing.count
                    skipped += batch.count - missing.count
                } catch {
                    for asset in missing { existing.remove(asset.id) }
                    failed = orderedAssets[start...].filter { !existing.contains($0.id) }.count
                    failure = ["batch_start_index": .int(start), "message": .string(error.localizedDescription)]
                    break
                }
            }
            return ToolOutput(.compact([
                "added_count": .int(added),
                "skipped_count": .int(skipped),
                "failed_count": .int(failed),
                "failure": failure,
            ]))
        }
    }

    private func deleteAlbum(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .delete)
        try await requirePermission()
        let target = try await requireAlbum(args.requiredString("album_id"), grant)
        guard !target.isSmart, target.canDelete else {
            throw ToolError(.unsupported, "Only your own regular albums can be deleted, not smart or shared albums.")
        }
        let kept = try await backend.albumAssetCount(albumID: target.id)
        let albumID = target.id
        let grantStore = ctx.grantStore
        let outcome = await backend.deleteAlbum(id: albumID, timeout: .seconds(60)) {
            grantStore.update(.photos) { $0.selected.remove("album:\(albumID)") }
        }
        switch outcome {
        case .succeeded:
            break
        case .failed(let message):
            throw ToolError(
                .conflict,
                "The album was not deleted: \(message)",
                remedy: "The user may have declined macOS's confirmation."
            )
        case .timedOut:
            throw ToolError(
                .conflict,
                "macOS is waiting for the user to confirm deleting the album.",
                remedy: "Ask the user to respond to the confirmation on screen. If they approve, the album is deleted; check with photos_list_albums."
            )
        }
        return ToolOutput(["deleted": true, "photos_kept": .int(kept)])
    }

    private func setFavorite(_ args: Args, _ ctx: ToolContext) async throws -> ToolOutput {
        let grant = try ctx.require(.photos, .write)
        try await requirePermission()
        let asset = try await requireAsset(args.requiredString("photo_id"), grant)
        let target = try args.requiredBool("favorite")
        let changed = asset.isFavorite != target
        let updated = changed ? try await backend.setFavorite(assetID: asset.id, favorite: target) : asset
        return ToolOutput(["photo": assetJSON(updated, grant, detail: false), "changed": .bool(changed)])
    }
}
