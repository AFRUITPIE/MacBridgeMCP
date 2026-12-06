import CoreGraphics
import Foundation
import MacBridgeCore
import MacBridgeIntegrations
import Photos
import Vision

typealias VisionResult = MacBridgeIntegrations.VisionResult
typealias VisionRequest = MacBridgeIntegrations.VisionRequest

/// On-device Vision analysis, computed live for each call. Nothing is cached or stored.
enum VisionAnalyzer {
    /// How many photos are decoded and analyzed at once.
    static let width = 4

    static func analyze(
        _ assets: [UncheckedBox<PHAsset>], options: VisionOptions, progress: @escaping @Sendable (Int, Int) -> Void
    ) async throws -> [String: VisionResult] {
        // User-requested work in a window-less app: keep App Nap from throttling it.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Analyzing photos for an assistant")
        defer { ProcessInfo.processInfo.endActivity(activity) }

        let total = assets.count
        var results: [String: VisionResult] = [:]
        try await withThrowingTaskGroup(of: (String, VisionResult).self) { group in
            var next = 0
            func enqueue() {
                guard next < total else { return }
                let asset = assets[next]
                next += 1
                group.addTask { (asset.value.localIdentifier, await analyze(asset, options: options)) }
            }
            for _ in 0..<min(width, total) { enqueue() }
            var lastReport = ContinuousClock.now - .seconds(1)
            while let (id, result) = try await group.next() {
                try Task.checkCancellation()
                results[id] = result
                let now = ContinuousClock.now
                if results.count == total || now - lastReport >= .milliseconds(200) {
                    lastReport = now
                    progress(results.count, total)
                }
                enqueue()
            }
        }
        return results
    }

    static func analyze(_ asset: UncheckedBox<PHAsset>, options: VisionOptions) async -> VisionResult {
        // Text needs detail; everything else is resampled smaller by Vision anyway.
        let size = options.requests.contains(.text) || options.requests.contains(.barcodes) ? 2048 : 1024
        guard let image = await PhotoKitImages.cgImage(asset.value, maxPixels: size) else { return VisionResult(failed: true) }
        return await analyze(UncheckedBox(image), options: options)
    }

    /// Runs the requested analyses on one image. A failing request leaves its field out
    /// instead of failing the photo.
    static func analyze(_ boxed: UncheckedBox<CGImage>, options: VisionOptions) async -> VisionResult {
        let image = boxed.value
        var result = VisionResult()
        var anySucceeded = false
        var anyFailed = false
        func attempt(_ body: () async throws -> Void) async {
            do {
                try await body()
                anySucceeded = true
            } catch {
                anyFailed = true
            }
        }

        if options.fingerprint {
            await attempt {
                let print = try await GenerateImageFeaturePrintRequest().perform(on: image)
                if print.elementType == .float {
                    result.fingerprint = floats(print.data, count: print.elementCount)
                }
            }
        }
        for request in VisionRequest.allCases where options.requests.contains(request) {
            await attempt {
                switch request {
                case .quality:
                    let scores = try await CalculateImageAestheticsScoresRequest().perform(on: image)
                    result.quality = Double(scores.overallScore)
                    result.isUtility = scores.isUtility
                    result.fields["quality_score"] = round2(scores.overallScore)
                    result.fields["is_utility"] = .bool(scores.isUtility)
                case .labels:
                    let labels = try await ClassifyImageRequest().perform(on: image)
                        .filter { Double($0.confidence) >= options.labelMinConfidence }
                        .sorted { $0.confidence > $1.confidence }
                        .prefix(options.maxLabels)
                    result.labels = labels.map(\.identifier)
                    result.fields["labels"] = .array(labels.map { ["label": .string($0.identifier), "confidence": round2($0.confidence)] })
                case .faces:
                    let faces = try await DetectFaceCaptureQualityRequest().perform(on: image)
                    result.faceCount = faces.count
                    result.bestFaceQuality = faces.compactMap { $0.captureQuality.map { Double($0.score) } }.max()
                    result.fields["faces"] = .array(faces.map { face in
                        var item: [String: JSONValue] = ["box": box(face.boundingBox.cgRect)]
                        if let quality = face.captureQuality { item["quality"] = round2(quality.score) }
                        return .object(item)
                    })
                case .text:
                    var text = RecognizeTextRequest()
                    text.recognitionLevel = .accurate
                    if let languages = options.textLanguages, !languages.isEmpty {
                        text.recognitionLanguages = languages.map { Locale.Language(identifier: $0) }
                    } else {
                        text.automaticallyDetectsLanguage = true
                    }
                    if let height = options.minTextHeight { text.minimumTextHeightFraction = Float(height) }
                    let lines = try await text.perform(on: image).compactMap { $0.topCandidates(1).first?.string }
                    result.text = lines.isEmpty ? nil : lines.joined(separator: "\n")
                    result.fields["text"] = result.text.map(JSONValue.string) ?? .null
                case .barcodes:
                    let codes = try await DetectBarcodesRequest().perform(on: image)
                    result.fields["barcodes"] = .array(codes.map { code in
                        var item: [String: JSONValue] = ["symbology": .string(String(describing: code.symbology))]
                        if let payload = code.payloadString { item["payload"] = .string(payload) }
                        return .object(item)
                    })
                case .saliency:
                    let map = try await GenerateAttentionBasedSaliencyImageRequest().perform(on: image)
                    result.fields["salient_regions"] = .array(map.salientObjects.map { box($0.boundingBox.cgRect) })
                case .horizon:
                    let horizon = try await DetectHorizonRequest().perform(on: image)
                    result.fields["horizon_degrees"] = horizon.map { .double(($0.angle.converted(to: .degrees).value * 10).rounded() / 10) } ?? .null
                case .animals:
                    let animals = try await RecognizeAnimalsRequest().perform(on: image)
                    result.fields["animals"] = .array(animals.compactMap { animal in
                        animal.labels.first.map { ["label": .string($0.identifier), "confidence": round2($0.confidence), "box": box(animal.boundingBox.cgRect)] }
                    })
                case .humans:
                    result.fields["people_count"] = .int(try await DetectHumanRectanglesRequest().perform(on: image).count)
                case .document:
                    let document = try await DetectDocumentSegmentationRequest().perform(on: image)
                    result.fields["document"] = document.map { ["confidence": round2($0.confidence), "box": box($0.boundingBox.cgRect)] } ?? .null
                }
            }
        }
        result.failed = anyFailed && !anySucceeded
        return result
    }

    static func floats(_ data: Data, count: Int) -> [Float] {
        let bytes = count * MemoryLayout<Float>.stride
        guard data.count >= bytes else { return [] }
        // Copy into an aligned buffer; the data may not be Float-aligned.
        var vector = [Float](repeating: 0, count: count)
        vector.withUnsafeMutableBytes { _ = data.copyBytes(to: $0, count: bytes) }
        return vector
    }

    static func round2(_ value: Float) -> JSONValue { .double((Double(value) * 100).rounded() / 100) }

    /// Normalized, origin at the bottom left (Vision's convention).
    static func box(_ rect: CGRect) -> JSONValue {
        func r(_ value: CGFloat) -> JSONValue { .double((Double(value) * 1000).rounded() / 1000) }
        return ["x": r(rect.minX), "y": r(rect.minY), "w": r(rect.width), "h": r(rect.height)]
    }
}
