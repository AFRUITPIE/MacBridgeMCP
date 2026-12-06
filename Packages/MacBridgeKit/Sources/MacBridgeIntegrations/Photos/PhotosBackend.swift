public import Foundation
public import MacBridgeCore

/// Access to the Photos library. The live implementation wraps PhotoKit and Vision.
public protocol PhotosBackend: Sendable {
    func permission() async -> PermissionState
    func requestPermission() async -> PermissionState
    func albums() async throws -> [PhotoAlbum]
    /// Assets matching `query`, newest first.
    func assets(_ query: PhotoQuery) async throws -> [PhotoAsset]
    /// The assets that still exist, in no particular order.
    func assets(ids: [String]) async throws -> [PhotoAsset]
    /// A JPEG whose longest edge is at most `maxPixels` (`nil` for full size), or `nil` if it can't be loaded.
    func jpeg(assetID: String, maxPixels: Int?) async throws -> Data?
    /// Runs Vision on each asset. Reports progress as `(completed, total)`.
    func analyze(assetIDs: [String], options: VisionOptions, progress: @escaping @Sendable (Int, Int) -> Void) async throws -> [String: VisionResult]
    func createAlbum(name: String) async throws -> PhotoAlbum
    func add(assetIDs: [String], toAlbum albumID: String) async throws
    /// Moves assets to Recently Deleted. macOS asks the user to confirm; a refusal throws.
    func delete(assetIDs: [String]) async throws
    func deleteAlbum(id: String) async throws
    func setFavorite(assetID: String, _ favorite: Bool) async throws
}

public struct PhotoAlbum: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Codable {
        case user, smart, shared
    }

    public var id: String
    public var title: String
    public var kind: Kind
    public var assetCount: Int?

    public init(id: String, title: String, kind: Kind = .user, assetCount: Int? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.assetCount = assetCount
    }

    /// Only the user's own albums accept changes.
    public var isEditable: Bool { kind == .user }
}

public enum PhotoMediaType: String, Sendable, Codable {
    case photo, video, audio, unknown
}

public struct PhotoLocation: Sendable, Equatable {
    public var latitude: Double
    public var longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    /// Great-circle distance in meters.
    func distance(to other: PhotoLocation) -> Double {
        let radius = 6_371_000.0
        let lat1 = latitude * .pi / 180, lat2 = other.latitude * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (other.longitude - longitude) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2) + cos(lat1) * cos(lat2) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * radius * asin(min(1, sqrt(a)))
    }
}

public struct PhotoAsset: Sendable, Equatable, Identifiable {
    public var id: String
    public var mediaType: PhotoMediaType
    public var created: Date?
    public var modified: Date?
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var isFavorite: Bool
    public var isScreenshot: Bool
    public var isLivePhoto: Bool
    public var isHidden: Bool
    public var duration: TimeInterval
    public var location: PhotoLocation?
    public var filename: String?
    /// Albums the asset belongs to, for share checks.
    public var albumIDs: [String]

    public init(
        id: String, mediaType: PhotoMediaType = .photo, created: Date? = nil, modified: Date? = nil, pixelWidth: Int = 4032, pixelHeight: Int = 3024,
        isFavorite: Bool = false, isScreenshot: Bool = false, isLivePhoto: Bool = false, isHidden: Bool = false, duration: TimeInterval = 0,
        location: PhotoLocation? = nil, filename: String? = nil, albumIDs: [String] = []
    ) {
        self.id = id
        self.mediaType = mediaType
        self.created = created
        self.modified = modified
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isFavorite = isFavorite
        self.isScreenshot = isScreenshot
        self.isLivePhoto = isLivePhoto
        self.isHidden = isHidden
        self.duration = duration
        self.location = location
        self.filename = filename
        self.albumIDs = albumIDs
    }
}

public struct PhotoQuery: Sendable, Equatable {
    /// `nil` searches the whole library.
    public var albumIDs: Set<String>?
    public var createdAfter: Date?
    public var createdBefore: Date?
    public var mediaType: PhotoMediaType?
    public var favoritesOnly = false

    public init(albumIDs: Set<String>? = nil, createdAfter: Date? = nil, createdBefore: Date? = nil, mediaType: PhotoMediaType? = nil, favoritesOnly: Bool = false) {
        self.albumIDs = albumIDs
        self.createdAfter = createdAfter
        self.createdBefore = createdBefore
        self.mediaType = mediaType
        self.favoritesOnly = favoritesOnly
    }
}

public enum VisionRequest: String, Sendable, CaseIterable, Codable {
    case quality, labels, faces, text, barcodes, saliency, horizon, animals, humans, document
}

public struct VisionOptions: Sendable, Equatable {
    public var requests: Set<VisionRequest> = [.quality, .labels]
    /// Also compute an image fingerprint for similarity.
    public var fingerprint = false
    public var textLanguages: [String]?
    public var minTextHeight: Double?
    public var labelMinConfidence = 0.3
    public var maxLabels = 8

    public init() {}
}

/// Vision output for one asset. `fields` is what the assistant sees; the typed
/// properties drive filtering and sorting.
public struct VisionResult: Sendable, Equatable {
    public var fields: [String: JSONValue]
    /// Aesthetic score, -1 (poor) to 1 (excellent).
    public var quality: Double?
    /// Receipts, documents, screenshots and similar non-memorable shots.
    public var isUtility: Bool?
    public var labels: [String]
    public var faceCount: Int?
    public var bestFaceQuality: Double?
    public var text: String?
    public var fingerprint: [Float]
    public var failed: Bool

    public init(
        fields: [String: JSONValue] = [:], quality: Double? = nil, isUtility: Bool? = nil, labels: [String] = [], faceCount: Int? = nil,
        bestFaceQuality: Double? = nil, text: String? = nil, fingerprint: [Float] = [], failed: Bool = false
    ) {
        self.fields = fields
        self.quality = quality
        self.isUtility = isUtility
        self.labels = labels
        self.faceCount = faceCount
        self.bestFaceQuality = bestFaceQuality
        self.text = text
        self.fingerprint = fingerprint
        self.failed = failed
    }
}
