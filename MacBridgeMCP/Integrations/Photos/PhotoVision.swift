import Accelerate
import AppKit
import Foundation
import os
import Photos
import Vision

/// Live, on-device Vision analysis. Nothing is precomputed or cached: every call
/// analyzes the requested photos with the requests and options the agent chose.
enum PhotoVision {
    enum Request: String, CaseIterable, Sendable {
        case quality, labels, faces, text, barcodes, saliency, horizon, animals, humans, document
    }

    struct Options: Sendable {
        var requests: Set<Request> = [.quality, .labels]
        var fingerprint = false
        var textLanguages: [String]?
        var minTextHeight: Float?
        var labelMinConfidence: Float = 0.3
        var maxLabels = 8
    }

    struct Result: Sendable {
        var json: [String: JSONValue] = [:]
        var fingerprint: [Float] = []
        var quality: Float?
        var isUtility: Bool?
        var bestFace: Float?
        var labels: [(String, Float)] = []
        var text: String?
        var failed = false
    }

    // MARK: Running

    /// Analyzes `assets` concurrently, reporting progress after each photo.
    static func analyze(
        _ assets: [PHAsset],
        _ options: Options,
        progress: @escaping @Sendable (Int, Int) -> Void
    ) async -> [String: Result] {
        let total = assets.count
        // Tell macOS this is user-requested work so App Nap doesn't throttle a
        // window-less background app mid-analysis.
        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated],
            reason: "Analyzing photos for an assistant"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }

        var out: [String: Result] = [:]
        var done = 0
        var lastReport = ContinuousClock.now - .seconds(1)
        await withTaskGroup(of: (String, Result).self) { group in
            var next = 0
            let width = min(4, max(1, total))
            func add() {
                guard next < total, !Task.isCancelled else { return }
                let asset = assets[next]
                next += 1
                group.addTask { (asset.localIdentifier, await analyze(asset, options)) }
            }
            for _ in 0..<width { add() }
            while let (id, result) = await group.next() {
                out[id] = result
                done += 1
                let now = ContinuousClock.now
                if done == total || now - lastReport >= .milliseconds(200) {
                    lastReport = now
                    progress(done, total)
                }
                add()
            }
        }
        return out
    }

    /// Vision's `perform` blocks its thread until the requests finish. A dedicated queue
    /// keeps blocking Vision calls off Swift's cooperative thread pool and caps concurrency app-wide.
    private static let visionQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "\(MacBridgeIPC.appBundleIdentifier).Vision"
        queue.maxConcurrentOperationCount = 4
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static func perform(_ handler: VNImageRequestHandler, _ requests: [VNRequest]) async -> Bool {
        await withCheckedContinuation { continuation in
            visionQueue.addOperation {
                if (try? handler.perform(requests)) != nil {
                    continuation.resume(returning: true)
                    return
                }
                // If a combined batch fails (e.g. one unsupported request on an unusual image),
                // retry requests individually so unaffected requests still produce results.
                guard requests.count > 1 else {
                    continuation.resume(returning: false)
                    return
                }
                var anySucceeded = false
                for request in requests {
                    if (try? handler.perform([request])) != nil {
                        anySucceeded = true
                    }
                }
                continuation.resume(returning: anySucceeded)
            }
        }
    }

    static func analyze(_ asset: PHAsset, _ options: Options) async -> Result {
        var result = Result()
        guard let handler = await handler(for: asset) else {
            result.failed = true
            return result
        }

        let fp = options.fingerprint ? VNGenerateImageFeaturePrintRequest() : nil
        let classify = options.requests.contains(.labels) ? VNClassifyImageRequest() : nil
        let faces = options.requests.contains(.faces) ? VNDetectFaceCaptureQualityRequest() : nil
        let barcodes = options.requests.contains(.barcodes) ? VNDetectBarcodesRequest() : nil
        let saliency = options.requests.contains(.saliency) ? VNGenerateAttentionBasedSaliencyImageRequest() : nil
        let horizon = options.requests.contains(.horizon) ? VNDetectHorizonRequest() : nil
        let animals = options.requests.contains(.animals) ? VNRecognizeAnimalsRequest() : nil
        let humans = options.requests.contains(.humans) ? VNDetectHumanRectanglesRequest() : nil
        let document = options.requests.contains(.document) ? VNDetectDocumentSegmentationRequest() : nil
        var text: VNRecognizeTextRequest?
        if options.requests.contains(.text) {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            if let langs = options.textLanguages, !langs.isEmpty {
                req.recognitionLanguages = langs
            } else {
                req.automaticallyDetectsLanguage = true
            }
            if let minHeight = options.minTextHeight {
                req.minimumTextHeight = minHeight
            }
            text = req
        }
        var quality: VNRequest?
        if options.requests.contains(.quality), #available(macOS 15.0, *) {
            quality = VNCalculateImageAestheticsScoresRequest()
        }

        let requests: [VNRequest] = [fp, classify, faces, barcodes, saliency, horizon, animals, humans, document, text, quality]
            .compactMap { $0 }
        guard !requests.isEmpty else { return result }
        guard await perform(handler, requests) else {
            result.failed = true
            return result
        }

        func round2(_ value: Float) -> JSONValue { .double((Double(value) * 100).rounded() / 100) }
        func box(_ rect: CGRect) -> JSONValue {
            [
                "x": .double((rect.minX * 1000).rounded() / 1000),
                "y": .double((rect.minY * 1000).rounded() / 1000),
                "w": .double((rect.width * 1000).rounded() / 1000),
                "h": .double((rect.height * 1000).rounded() / 1000),
            ]
        }

        if let obs = fp?.results?.first, obs.elementType == .float, obs.elementCount > 0 {
            let byteCount = obs.elementCount * MemoryLayout<Float>.stride
            if obs.data.count >= byteCount {
                // Copy into an aligned Float buffer to avoid unaligned bindMemory traps.
                var vector = [Float](repeating: 0, count: obs.elementCount)
                vector.withUnsafeMutableBytes { dest in
                    _ = obs.data.copyBytes(to: dest, count: byteCount)
                }
                result.fingerprint = vector
            }
        }
        if options.requests.contains(.quality) {
            if #available(macOS 15.0, *),
               let req = quality as? VNCalculateImageAestheticsScoresRequest,
               let obs = req.results?.first {
                result.quality = obs.overallScore
                result.isUtility = obs.isUtility
                result.json["quality_score"] = round2(obs.overallScore)
                result.json["is_utility"] = .bool(obs.isUtility)
            } else {
                result.json["quality_score"] = .null
            }
        }
        if let classify {
            result.labels = (classify.results ?? [])
                .filter { $0.confidence >= options.labelMinConfidence }
                .prefix(options.maxLabels)
                .map { ($0.identifier, $0.confidence) }
            result.json["labels"] = .array(result.labels.map {
                ["label": .string($0.0), "confidence": round2($0.1)]
            })
        }
        if let faces {
            let qualities = (faces.results ?? []).compactMap(\.faceCaptureQuality)
            result.bestFace = qualities.max()
            result.json["faces"] = .array((faces.results ?? []).map { face in
                .compact([
                    "quality": face.faceCaptureQuality.map(round2) ?? .null,
                    "box": box(face.boundingBox),
                ])
            })
        }
        if let text {
            let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            result.text = lines.isEmpty ? nil : lines.joined(separator: "\n")
            result.json["text"] = .from(result.text)
        }
        if let barcodes {
            result.json["barcodes"] = .array((barcodes.results ?? []).map { barcode in
                .compact([
                    "payload": .from(barcode.payloadStringValue),
                    "symbology": .string(barcode.symbology.rawValue),
                ])
            })
        }
        if let saliency, let obs = saliency.results?.first {
            result.json["salient_regions"] = .array((obs.salientObjects ?? []).map { box($0.boundingBox) })
        }
        if let horizon {
            result.json["horizon_degrees"] = horizon.results?.first.map {
                .double((Double($0.angle) * 180 / .pi * 10).rounded() / 10)
            } ?? .null
        }
        if let animals {
            result.json["animals"] = .array((animals.results ?? []).flatMap { obs in
                obs.labels.prefix(1).map {
                    ["label": .string($0.identifier), "confidence": round2($0.confidence), "box": box(obs.boundingBox)] as JSONValue
                }
            })
        }
        if let humans {
            result.json["people_count"] = .int(humans.results?.count ?? 0)
        }
        if let document {
            result.json["document"] = document.results?.first.map {
                ["confidence": round2($0.confidence), "box": box($0.boundingBox)]
            } ?? .null
        }
        return result
    }

    /// Hands Vision the full-resolution image as it appears in Photos, including edits.
    /// Supports task cancellation cleanly by cancelling the underlying PhotoKit request.
    private static func handler(for asset: PHAsset) async -> VNImageRequestHandler? {
        let options = PHImageRequestOptions()
        options.version = .current
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true

        let requestIDBox = OSAllocatedUnfairLock<PHImageRequestID>(initialState: PHInvalidImageRequestID)
        let once = OnceFlag()

        let original: (Data, CGImagePropertyOrientation)? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let requestID = PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, orientation, _ in
                    guard once.claim() else { return }
                    continuation.resume(returning: data.map { ($0, orientation) })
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
        return original.map { VNImageRequestHandler(data: $0.0, orientation: $0.1, options: [:]) }
    }

    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return .greatestFiniteMagnitude }
        var squaredDistance: Float = 0
        vDSP_distancesq(a, 1, b, 1, &squaredDistance, vDSP_Length(a.count))
        return squaredDistance.squareRoot()
    }
}
