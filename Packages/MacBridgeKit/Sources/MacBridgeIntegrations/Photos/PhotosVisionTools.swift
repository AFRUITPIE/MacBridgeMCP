import Foundation
import MacBridgeCore

/// Near-duplicate grouping over image fingerprints. Pure, so it's tested directly.
enum SimilarityGrouper {
    struct Pair: Equatable { var a: Int; var b: Int; var distance: Float }

    /// Euclidean distance, as Vision's feature prints use.
    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var sum: Float = 0
        for index in a.indices {
            let delta = a[index] - b[index]
            sum += delta * delta
        }
        return sum.squareRoot()
    }

    /// Groups items (sorted oldest first) whose fingerprints are closer than `threshold`.
    /// With a `window`, only items taken within that many seconds are compared.
    static func group(fingerprints: [[Float]], dates: [Date], threshold: Float, window: TimeInterval?) -> (groups: [[Int]], pairs: [Pair]) {
        var parent = Array(fingerprints.indices)
        func root(_ node: Int) -> Int {
            var current = node
            while parent[current] != current {
                parent[current] = parent[parent[current]]
                current = parent[current]
            }
            return current
        }
        var pairs: [Pair] = []
        for i in fingerprints.indices {
            for j in (i + 1)..<fingerprints.count {
                if let window, dates[j].timeIntervalSince(dates[i]) > window { break }
                let distance = distance(fingerprints[i], fingerprints[j])
                if distance < threshold {
                    pairs.append(Pair(a: i, b: j, distance: distance))
                    let (ra, rb) = (root(i), root(j))
                    if ra != rb { parent[rb] = ra }
                }
            }
        }
        var clusters: [Int: [Int]] = [:]
        for index in fingerprints.indices { clusters[root(index), default: []].append(index) }
        let groups = clusters.values.filter { $0.count > 1 }.map { $0.sorted() }
            .sorted { (dates[$0.last!], $0[0]) > (dates[$1.last!], $1[0]) }
        return (groups, pairs)
    }
}

extension PhotosService {
    /// Which photos an analysis covers: explicit IDs, or an album and/or date range.
    struct ScopeInput: Decodable, Sendable {
        var photoIds: [String]?
        var albumId: String?
        var createdAfter: DateInput?
        var createdBefore: DateInput?
        var timeZone: String?
    }

    static let scopeProperties: KeyValuePairs<String, Schema> = [
        "photo_ids": .array(of: .string(), "Specific photos to use.", minItems: 1, maxItems: maxScope),
        "album_id": .string("Or: every photo in this shared album."),
        "created_after": .string("Date or date-time. With album_id, or alone for every shared photo."),
        "created_before": .string("Date or date-time; a date includes that whole day."),
        "time_zone": .timeZone,
    ]

    struct Scope {
        var assets: [PhotoAsset]
        var explicit: Bool
        var notFound: [String]
        var notImages: [String]

        var skipped: [String: JSONValue] {
            var json: [String: JSONValue] = [:]
            if !notFound.isEmpty { json["not_found"] = .array(notFound.map(JSONValue.string)) }
            if !notImages.isEmpty { json["skipped_not_photos"] = .array(notImages.map(JSONValue.string)) }
            return json
        }
    }

    func scope(_ input: ScopeInput, _ grant: IntegrationGrant, zone: TimeZone) async throws -> Scope {
        if let ids = input.photoIds {
            guard input.albumId == nil, input.createdAfter == nil, input.createdBefore == nil else {
                throw ToolError.invalidArgument("Pass “photo_ids” or an album/date scope, not both.")
            }
            let (assets, missing) = try await sharedAssets(ids: ids, grant)
            let photos = assets.filter { $0.mediaType == .photo }
            return Scope(assets: photos, explicit: true, notFound: missing, notImages: assets.filter { $0.mediaType != .photo }.map(\.id))
        }
        guard input.albumId != nil || input.createdAfter != nil || input.createdBefore != nil else {
            throw ToolError.invalidArgument("Pass “photo_ids”, “album_id”, or a date range to choose which photos to analyze.")
        }
        let query = PhotoQuery(createdAfter: input.createdAfter?.instant(in: zone), createdBefore: input.createdBefore?.exclusiveEnd(in: zone), mediaType: .photo)
        let assets = try await sharedAssets(grant, albumID: input.albumId, query: query)
        guard assets.count <= Self.maxScope else {
            throw ToolError.invalidArgument("That scope has \(assets.count) photos; the limit is \(Self.maxScope).", remedy: "Narrow the date range or pick a smaller album.")
        }
        return Scope(assets: assets, explicit: false, notFound: [], notImages: [])
    }

    enum Sort: String, Decodable, CaseIterable {
        case newest, oldest
        case qualityLow = "quality_low"
        case qualityHigh = "quality_high"
    }

    struct AnalyzeInput: ToolInput {
        var photoIds: [String]?
        var albumId: String?
        var createdAfter: DateInput?
        var createdBefore: DateInput?
        var timeZone: String?
        var requests: [VisionRequest]?
        var textLanguages: [String]?
        var minTextHeight: Double?
        var labelMinConfidence: Double?
        var maxLabels: Int?
        var minQuality: Double?
        var maxQuality: Double?
        var utility: Tristate?
        var label: String?
        var textContains: String?
        var minFaces: Int?
        var sort: Sort?
        var limit: Int?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case photoIds = "photo_ids"
            case albumId = "album_id"
            case createdAfter = "created_after"
            case createdBefore = "created_before"
            case timeZone = "time_zone"
            case requests
            case textLanguages = "text_languages"
            case minTextHeight = "min_text_height"
            case labelMinConfidence = "label_min_confidence"
            case maxLabels = "max_labels"
            case minQuality = "min_quality"
            case maxQuality = "max_quality"
            case utility, label
            case textContains = "text_contains"
            case minFaces = "min_faces"
            case sort, limit
        }

        var scope: ScopeInput { ScopeInput(photoIds: photoIds, albumId: albumId, createdAfter: createdAfter, createdBefore: createdBefore, timeZone: timeZone) }

        static let schema: Schema = {
            var properties = PhotosService.scopeProperties.map { ($0.key, $0.value) }
            properties += [
                ("requests", .array(of: .string(nil, oneOf: VisionRequest.allCases.map(\.rawValue)), "Vision requests to run (default quality and labels).", minItems: 1)),
                ("text_languages", .array(of: .string(), "Languages for text recognition, such as [\"en-US\", \"ko-KR\"]. Default: detect automatically.", maxItems: 10)),
                ("min_text_height", .number("Ignore text smaller than this fraction of the image height (0–1).", min: 0, max: 1)),
                ("label_min_confidence", .number("Minimum label confidence, 0–1 (default 0.3).", min: 0, max: 1)),
                ("max_labels", .integer("Labels per photo (default 8).", min: 1, max: 50)),
                ("min_quality", .number("Only photos with a quality score at least this (-1 to 1).", min: -1, max: 1)),
                ("max_quality", .number("Only photos with a quality score at most this.", min: -1, max: 1)),
                ("utility", .string("Utility shots (receipts, documents, screenshots): any (default), only or exclude.", oneOf: Tristate.allCases.map(\.rawValue))),
                ("label", .string("Only photos with a label containing this text, such as “dog”.", maxLength: 100)),
                ("text_contains", .string("Only photos whose recognized text contains this.", maxLength: 200)),
                ("min_faces", .integer("Only photos with at least this many faces.", min: 0, max: 100)),
                ("sort", .string("newest (default), oldest, quality_low or quality_high.", oneOf: Sort.allCases.map(\.rawValue))),
                ("limit", .integer("Results to return after filtering (default 100).", min: 1, max: 1000)),
            ]
            return .object(properties: properties, required: [], description: nil)
        }()
    }

    var analyze: ToolDefinition {
        ToolDefinition(
            "photos_analyze",
            title: "Analyze photos",
            description: "Runs Apple Vision on the Mac, live and at full resolution, over the given photos (photo_ids) or every photo in a scope (album and/or date range): quality (score -1 to 1 and a utility flag for receipts, documents and screenshots), labels, faces, text (OCR), barcodes, saliency, horizon, animals, humans and documents. Filters and sorting keep the output small. Large scopes take time; progress is reported.",
            integration: .photos,
            access: .read,
            input: AnalyzeInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            var options = VisionOptions()
            if let requests = input.requests { options.requests = Set(requests) }
            options.textLanguages = input.textLanguages
            options.minTextHeight = input.minTextHeight
            options.labelMinConfidence = input.labelMinConfidence ?? options.labelMinConfidence
            options.maxLabels = input.maxLabels ?? options.maxLabels
            let label = input.label?.nonEmpty
            let text = input.textContains?.nonEmpty
            // Filters imply the requests they need.
            if input.minQuality != nil || input.maxQuality != nil || (input.utility ?? .any) != .any || input.sort == .qualityLow || input.sort == .qualityHigh {
                options.requests.insert(.quality)
            }
            if label != nil { options.requests.insert(.labels) }
            if text != nil { options.requests.insert(.text) }
            if input.minFaces != nil { options.requests.insert(.faces) }

            let scope = try await scope(input.scope, grant, zone: zone)
            let results = try await backend.analyze(assetIDs: scope.assets.map(\.id), options: options) { done, total in
                context.progress(done, total, "Analyzed \(done) of \(total) photos")
            }
            try Task.checkCancellation()

            var matched = scope.assets.filter { asset in
                guard let result = results[asset.id], !result.failed else { return false }
                if let min = input.minQuality, (result.quality ?? -2) < min { return false }
                if let max = input.maxQuality, (result.quality ?? 2) > max { return false }
                switch input.utility ?? .any {
                case .any: break
                case .only: if result.isUtility != true { return false }
                case .exclude: if result.isUtility == true { return false }
                }
                if let label, !result.labels.contains(where: { $0.matches(label) }) { return false }
                if let text, !result.text.matches(text) { return false }
                if let minFaces = input.minFaces, (result.faceCount ?? 0) < minFaces { return false }
                return true
            }
            let date = { (asset: PhotoAsset) in asset.created ?? .distantPast }
            switch input.sort ?? .newest {
            case .newest: matched.sort { date($0) > date($1) }
            case .oldest: matched.sort { date($0) < date($1) }
            case .qualityLow: matched.sort { (results[$0.id]?.quality ?? 2) < (results[$1.id]?.quality ?? 2) }
            case .qualityHigh: matched.sort { (results[$0.id]?.quality ?? -2) > (results[$1.id]?.quality ?? -2) }
            }
            let items: [JSONValue] = matched.prefix(input.limit ?? 100).map { asset in
                var object = PhotoJSON(asset, grant: grant, zone: zone).json.objectValue ?? [:]
                object.merge(results[asset.id]?.fields ?? [:]) { _, new in new }
                return .object(object)
            }
            let failed = scope.assets.filter { results[$0.id]?.failed ?? true }.count
            var structured: [String: JSONValue] = [
                "results": .array(items),
                "analyzed_count": .int(scope.assets.count - failed),
                "matched_count": .int(matched.count),
            ]
            if failed > 0 { structured["failed_count"] = .int(failed) }
            structured.merge(scope.skipped) { first, _ in first }
            return ToolResult(structured: .object(structured), summary: "Analyzed \(plural(scope.assets.count - failed, "photo")); \(matched.count) matched.")
        }
    }

    struct SimilarInput: ToolInput {
        var photoIds: [String]?
        var albumId: String?
        var createdAfter: DateInput?
        var createdBefore: DateInput?
        var timeZone: String?
        var threshold: Double?
        var timeWindowSeconds: Int?
        var includeScreenshots: Bool?
        var includeDistances: Bool?
        var limit: Int?

        enum CodingKeys: String, CodingKey, CaseIterable {
            case photoIds = "photo_ids"
            case albumId = "album_id"
            case createdAfter = "created_after"
            case createdBefore = "created_before"
            case timeZone = "time_zone"
            case threshold
            case timeWindowSeconds = "time_window_seconds"
            case includeScreenshots = "include_screenshots"
            case includeDistances = "include_distances"
            case limit
        }

        var scope: ScopeInput { ScopeInput(photoIds: photoIds, albumId: albumId, createdAfter: createdAfter, createdBefore: createdBefore, timeZone: timeZone) }

        static let schema: Schema = {
            var properties = PhotosService.scopeProperties.map { ($0.key, $0.value) }
            properties += [
                ("threshold", .number("Group photos closer than this distance (default 0.4; about 0.25 is near-identical, 0.55 the same subject).", min: 0.001, max: 2)),
                ("time_window_seconds", .integer("For album or date scopes, compare photos taken within this many seconds (default 10).", min: 5, max: 300)),
                ("include_screenshots", .boolean("Include screenshots (default true).")),
                ("include_distances", .boolean("Also return each grouped pair's distance (default false).")),
                ("limit", .integer("Groups to return, newest first (default 50).", min: 1, max: 500)),
            ]
            return .object(properties: properties, required: [], description: nil)
        }()
    }

    var findSimilar: ToolDefinition {
        ToolDefinition(
            "photos_find_similar",
            title: "Find similar photos",
            description: "Groups near-duplicate photos using Apple Vision image fingerprints, computed live on the Mac. Scope with photo_ids (compares every pair) or an album/date range (compares photos taken within time_window_seconds of each other). Distances run from 0 (identical) to about 1.4; unrelated photos are rarely under 0.7. Each group lists its photos oldest first with quality and face scores, favorite status and dimensions. Progress is reported.",
            integration: .photos,
            access: .read,
            input: SimilarInput.self
        ) { input, context in
            let grant = try await ready(context, .read)
            let zone = try context.timeZone(input.timeZone)
            let scope = try await scope(input.scope, grant, zone: zone)
            var assets = scope.assets
            if input.includeScreenshots == false { assets.removeAll(where: \.isScreenshot) }
            assets.sort { ($0.created ?? .distantPast, $0.id) < ($1.created ?? .distantPast, $1.id) }

            var options = VisionOptions()
            options.requests = [.quality, .faces]
            options.fingerprint = true
            let results = try await backend.analyze(assetIDs: assets.map(\.id), options: options) { done, total in
                context.progress(done, total, "Fingerprinted \(done) of \(total) photos")
            }
            try Task.checkCancellation()

            let items = assets.filter { !(results[$0.id]?.fingerprint.isEmpty ?? true) }
            let (groups, pairs) = SimilarityGrouper.group(
                fingerprints: items.map { results[$0.id]!.fingerprint },
                dates: items.map { $0.created ?? .distantPast },
                threshold: Float(input.threshold ?? 0.4),
                window: scope.explicit ? nil : TimeInterval(input.timeWindowSeconds ?? 10)
            )
            let output: [JSONValue] = groups.prefix(input.limit ?? 50).map { group in
                var object: [String: JSONValue] = [
                    "photos": .array(group.map { index in
                        var photo = PhotoJSON(items[index], grant: grant, zone: zone).json.objectValue ?? [:]
                        let result = results[items[index].id]
                        if let quality = result?.quality { photo["quality_score"] = .double((quality * 100).rounded() / 100) }
                        if let face = result?.bestFaceQuality { photo["best_face_quality"] = .double((face * 100).rounded() / 100) }
                        return .object(photo)
                    }),
                ]
                if input.includeDistances == true {
                    let members = Set(group)
                    object["distances"] = .array(pairs.filter { members.contains($0.a) && members.contains($0.b) }.map {
                        ["a": .string(items[$0.a].id), "b": .string(items[$0.b].id), "distance": .double((Double($0.distance) * 1000).rounded() / 1000)]
                    })
                }
                return .object(object)
            }
            var structured: [String: JSONValue] = [
                "groups": .array(output),
                "total_groups": .int(groups.count),
                "analyzed_count": .int(items.count),
            ]
            if assets.count > items.count { structured["failed_count"] = .int(assets.count - items.count) }
            structured.merge(scope.skipped) { first, _ in first }
            return ToolResult(structured: .object(structured), summary: "\(plural(groups.count, "group")) of similar photos among \(items.count) analyzed.")
        }
    }
}
