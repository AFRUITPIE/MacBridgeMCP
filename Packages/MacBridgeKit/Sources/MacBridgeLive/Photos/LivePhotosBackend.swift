public import Foundation
import AppKit
import ImageIO
import MacBridgeCore
public import MacBridgeIntegrations
import Photos
import Synchronization
import UniformTypeIdentifiers

/// Photos over PhotoKit. Hidden photos are never returned.
public struct LivePhotosBackend: PhotosBackend {
    public init() {}

    public func permission() async -> PermissionState { Self.map(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }
    public func requestPermission() async -> PermissionState { Self.map(await PHPhotoLibrary.requestAuthorization(for: .readWrite)) }

    private static func map(_ status: PHAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .authorized
        case .limited: .limited
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .denied
        }
    }

    public func albums() async throws -> [PhotoAlbum] {
        try await PhotoKitQueue.run {
            var albums: [PhotoAlbum] = []
            for type in [PHAssetCollectionType.album, .smartAlbum] {
                PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil).enumerateObjects { collection, _, _ in
                    albums.append(PhotoKitMapping.album(collection))
                }
            }
            return albums
        }
    }

    public func assets(_ query: PhotoQuery) async throws -> [PhotoAsset] {
        try await PhotoKitQueue.run {
            let options = PhotoKitMapping.fetchOptions(query)
            guard let albumIDs = query.albumIDs else {
                var assets: [PhotoAsset] = []
                PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in assets.append(PhotoKitMapping.asset(asset)) }
                return assets
            }
            // Album-scoped: record which of the queried albums each asset came from, for share checks.
            var byID: [String: PhotoAsset] = [:]
            let collections = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: albumIDs.sorted(), options: nil)
            collections.enumerateObjects { collection, _, _ in
                PHAsset.fetchAssets(in: collection, options: options).enumerateObjects { asset, _, _ in
                    byID[asset.localIdentifier, default: PhotoKitMapping.asset(asset)].albumIDs.append(collection.localIdentifier)
                }
            }
            return byID.values.sorted { ($0.created ?? .distantPast, $0.id) > ($1.created ?? .distantPast, $1.id) }
        }
    }

    public func assets(ids: [String]) async throws -> [PhotoAsset] {
        try await PhotoKitQueue.run {
            var assets: [PhotoAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
                var item = PhotoKitMapping.asset(asset)
                item.filename = PHAssetResource.assetResources(for: asset).first?.originalFilename
                for type in [PHAssetCollectionType.album, .smartAlbum] {
                    PHAssetCollection.fetchAssetCollectionsContaining(asset, with: type, options: nil).enumerateObjects { collection, _, _ in
                        item.albumIDs.append(collection.localIdentifier)
                    }
                }
                assets.append(item)
            }
            return assets
        }
    }

    public func jpeg(assetID: String, maxPixels: Int?) async throws -> Data? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
              let image = await PhotoKitImages.cgImage(asset, maxPixels: maxPixels)
        else { return nil }
        return PhotoKitImages.jpeg(image)
    }

    public func analyze(assetIDs: [String], options: VisionOptions, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> [String: MacBridgeIntegrations.VisionResult] {
        let assets = PhotoKitQueue.fetch(assetIDs)
        return try await VisionAnalyzer.analyze(assets, options: options, progress: progress)
    }

    public func createAlbum(name: String) async throws -> PhotoAlbum {
        let id = Mutex<String?>(nil)
        try await PhotoKitQueue.change {
            let placeholder = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name).placeholderForCreatedAssetCollection
            id.withLock { $0 = placeholder.localIdentifier }
        }
        guard let created = id.withLock({ $0 }) else { throw ToolError(.internalError, "Photos didn't return the new album.") }
        return PhotoAlbum(id: created, title: name, kind: .user, assetCount: 0)
    }

    public func add(assetIDs: [String], toAlbum albumID: String) async throws {
        try await PhotoKitQueue.change {
            guard let collection = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [albumID], options: nil).firstObject,
                  let request = PHAssetCollectionChangeRequest(for: collection)
            else { return }
            request.addAssets(PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil))
        }
    }

    public func delete(assetIDs: [String]) async throws {
        try await PhotoKitQueue.change {
            PHAssetChangeRequest.deleteAssets(PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil))
        }
    }

    public func deleteAlbum(id: String) async throws {
        try await PhotoKitQueue.change {
            PHAssetCollectionChangeRequest.deleteAssetCollections(PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil))
        }
    }

    public func setFavorite(assetID: String, _ favorite: Bool) async throws {
        try await PhotoKitQueue.change {
            guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else { return }
            PHAssetChangeRequest(for: asset).isFavorite = favorite
        }
    }
}

/// Runs blocking PhotoKit fetches off the cooperative pool and maps change errors.
enum PhotoKitQueue {
    private static let queue = BlockingQueue(label: "com.haydenhong.MacBridgeMCP.photokit")

    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await queue.run(work)
    }

    static func fetch(_ ids: [String]) -> [UncheckedBox<PHAsset>] {
        var assets: [UncheckedBox<PHAsset>] = []
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in assets.append(UncheckedBox(asset)) }
        return assets
    }

    static func change(_ body: @escaping @Sendable () -> Void) async throws {
        do {
            try await PHPhotoLibrary.shared().performChanges(body)
        } catch let error as PHPhotosError where error.code == .userCancelled {
            throw ToolError(.conflict, "The user declined the change in the Photos confirmation.", remedy: "Don't retry unless the user asks.")
        } catch let error as PHPhotosError where error.code == .accessUserDenied || error.code == .accessRestricted {
            throw ToolError(.permissionDenied, "macOS denied the change.", remedy: "Ask the user to allow Full Access in System Settings › Privacy & Security › Photos.")
        }
    }
}

/// Conversions from PhotoKit. Internal for tests.
enum PhotoKitMapping {
    static func album(_ collection: PHAssetCollection) -> PhotoAlbum {
        let kind: PhotoAlbum.Kind = switch (collection.assetCollectionType, collection.assetCollectionSubtype) {
        case (.smartAlbum, _): .smart
        case (_, .albumCloudShared): .shared
        case (_, .albumRegular): .user
        default: .smart
        }
        let count = collection.estimatedAssetCount
        return PhotoAlbum(id: collection.localIdentifier, title: collection.localizedTitle ?? "", kind: kind, assetCount: count == NSNotFound ? nil : count)
    }

    static func fetchOptions(_ query: PhotoQuery) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        var predicates: [NSPredicate] = []
        if let after = query.createdAfter { predicates.append(NSPredicate(format: "creationDate >= %@", after as NSDate)) }
        if let before = query.createdBefore { predicates.append(NSPredicate(format: "creationDate < %@", before as NSDate)) }
        if let type = query.mediaType {
            let value: PHAssetMediaType = switch type {
            case .photo: .image
            case .video: .video
            case .audio: .audio
            case .unknown: .unknown
            }
            predicates.append(NSPredicate(format: "mediaType == %d", value.rawValue))
        }
        if query.favoritesOnly { predicates.append(NSPredicate(format: "favorite == YES")) }
        if !predicates.isEmpty { options.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates) }
        return options
    }

    static func asset(_ asset: PHAsset) -> PhotoAsset {
        let mediaType: PhotoMediaType = switch asset.mediaType {
        case .image: .photo
        case .video: .video
        case .audio: .audio
        default: .unknown
        }
        return PhotoAsset(
            id: asset.localIdentifier, mediaType: mediaType, created: asset.creationDate, modified: asset.modificationDate,
            pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, isFavorite: asset.isFavorite,
            isScreenshot: asset.mediaSubtypes.contains(.photoScreenshot), isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
            isHidden: asset.isHidden, duration: asset.duration,
            location: asset.location.map { PhotoLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude) }
        )
    }
}

/// Loads images as they appear in Photos, including edits, downloading from iCloud if needed.
enum PhotoKitImages {
    static func cgImage(_ asset: PHAsset, maxPixels: Int?) async -> CGImage? {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        options.isNetworkAccessAllowed = true
        let size = maxPixels.map { CGSize(width: $0, height: $0) } ?? PHImageManagerMaximumSize
        let box = UncheckedBox(asset)
        let requestID = Mutex(PHInvalidImageRequestID)
        let image: UncheckedBox<CGImage?> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumed = Mutex(false)
                let id = PHImageManager.default().requestImage(for: box.value, targetSize: size, contentMode: .aspectFit, options: options) { image, info in
                    // With highQualityFormat the handler runs once, unless the request fails or is cancelled.
                    guard resumed.withLock({ done in defer { done = true }; return !done }) else { return }
                    var rect = CGRect.zero
                    continuation.resume(returning: UncheckedBox(image?.cgImage(forProposedRect: &rect, context: nil, hints: nil)))
                }
                requestID.withLock { $0 = id }
            }
        } onCancel: {
            PHImageManager.default().cancelImageRequest(requestID.withLock { $0 })
        }
        return image.value
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
