import CoreGraphics
import Foundation
import Testing
@testable import Orchestration

@Test func aBlurHashRoundTripsToItsSizeAndColor() throws {
    // 8×6 of one orange: 4×3 components give 4 + 2·12 characters, and the DC-only blur keeps the color.
    let pixels = [UInt8]((0..<48).flatMap { _ in [255, 128, 0, 255] as [UInt8] })
    let hash = try #require(BlurHash.encode(pixels: pixels, width: 8, height: 6, x: 4, y: 3))
    #expect(hash.count == 28)
    #expect(BlurHash.decode("not a hash") == nil)
    let image = try #require(BlurHash.decode(hash, width: 16, height: 12))
    #expect(image.width == 16 && image.height == 12)
    // Standard BlurHash's cosine basis isn't zero-mean over the pixels, so a flat 8×6 picture still gets AC
    // components (0.25 here) and its 4×3 blur shades across the card; with only the DC component it decodes exact.
    let dcHash = try #require(BlurHash.encode(pixels: pixels, width: 8, height: 6, x: 1, y: 1))
    let flat = try #require(BlurHash.decode(dcHash, width: 4, height: 3))
    let data: CFData = try #require(flat.dataProvider?.data)
    let bytes = [UInt8](data as Data)
    #expect(bytes == (0..<12).flatMap { _ in [255, 128, 0, 255] as [UInt8] })
}

@Test func aBlurHashKeepsWhereTheColorsAre() throws {
    // Red on the left half, blue on the right: the AC components carry the split through the decode.
    let pixels = [UInt8]((0..<48).flatMap { index in index % 8 < 4 ? [255, 0, 0, 255] : [0, 0, 255, 255] as [UInt8] })
    let hash = try #require(BlurHash.encode(pixels: pixels, width: 8, height: 6, x: 4, y: 3))
    let image = try #require(BlurHash.decode(hash, width: 16, height: 12))
    let data: CFData = try #require(image.dataProvider?.data)
    let bytes = [UInt8](data as Data), row = image.bytesPerRow, middle = 6 * row
    let left = Array(bytes[(middle + 4)..<(middle + 8)]), right = Array(bytes[(middle + 14 * 4)..<(middle + 15 * 4)])
    #expect(Int(left[0]) - Int(right[0]) > 100 && Int(right[2]) - Int(left[2]) > 100, "left \(left), right \(right)")
}
