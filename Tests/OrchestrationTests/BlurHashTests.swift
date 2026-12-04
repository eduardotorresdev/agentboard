import CoreGraphics
import Testing
@testable import Orchestration

@Test func aBlurHashRoundTripsToItsSizeAndColor() throws {
    // 8×6 of one orange: 4×3 components give 4 + 2·12 characters, and the blur keeps the color.
    let pixels = [UInt8]((0..<48).flatMap { _ in [255, 128, 0, 255] as [UInt8] })
    let hash = try #require(BlurHash.encode(pixels: pixels, width: 8, height: 6, x: 4, y: 3))
    #expect(hash.count == 28)
    #expect(BlurHash.decode("not a hash") == nil)
    let image = try #require(BlurHash.decode(hash, width: 16, height: 12))
    #expect(image.width == 16 && image.height == 12)
    var out = [UInt8](repeating: 0, count: 4)
    let context = try #require(CGContext(data: &out, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    #expect(abs(Int(out[0]) - 255) < 6 && abs(Int(out[1]) - 128) < 6 && out[2] < 6, "\(out)")
}
