import CoreGraphics
import Foundation
import MacBridgeIntegrations
@testable import MacBridgeLive
import Testing

/// Runs Vision on generated images only; never on the user's photos.
@Suite("Vision analyzer")
struct VisionAnalyzerTests {
    static func image(red: CGFloat, size: Int = 256) -> CGImage {
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: red, green: 0.4, blue: 1 - red, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fillEllipse(in: CGRect(x: size / 4, y: size / 4, width: size / 2, height: size / 2))
        return context.makeImage()!
    }

    @Test func fingerprintsSeparateDifferentImages() async throws {
        var options = VisionOptions()
        options.requests = [.labels]
        options.fingerprint = true
        let a = await VisionAnalyzer.analyze(UncheckedBox(Self.image(red: 0.9)), options: options)
        let b = await VisionAnalyzer.analyze(UncheckedBox(Self.image(red: 0.9)), options: options)
        let c = await VisionAnalyzer.analyze(UncheckedBox(Self.image(red: 0.1, size: 300)), options: options)
        #expect(!a.failed)
        try #require(!a.fingerprint.isEmpty)
        #expect(a.fingerprint.count == b.fingerprint.count)
        let same = zip(a.fingerprint, b.fingerprint).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
        let different = zip(a.fingerprint, c.fingerprint).map { ($0 - $1) * ($0 - $1) }.reduce(0, +).squareRoot()
        #expect(same < 0.01)
        #expect(different > same)
        #expect(a.fields["labels"] != nil)
    }

    @Test func floatsCopiesUnalignedData() {
        var data = Data([0])
        withUnsafeBytes(of: Float(1.5)) { data.append(contentsOf: $0) }
        #expect(VisionAnalyzer.floats(data.dropFirst(), count: 1) == [1.5])
        #expect(VisionAnalyzer.floats(Data([1, 2]), count: 1).isEmpty)
    }
}
