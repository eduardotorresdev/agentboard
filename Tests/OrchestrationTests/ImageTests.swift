import AgentRuntime
import Connections
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Orchestration

/// A picture `width`×`height` encoded as `type`.
func picture(_ width: Int, _ height: Int, as type: UTType = .png) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(CGColor(red: 0.5, green: 0.2, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

private func write(_ data: Data, _ name: String, in folder: URL) throws -> URL {
    let url = folder.appendingPathComponent(name)
    try data.write(to: url)
    return url
}

private func pixelSize(of data: Data) -> CGSize? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return CGSize(width: width, height: height)
}

/// An image record whose file a board stored.
private func boardImage(_ name: String, _ data: Data, in folder: URL) throws -> ImageRecord {
    let stored = try ImageFiles.store(data, in: folder)
    return ImageRecord(id: UUID(), worktree: folder.path, name: name, frame: CGRect(origin: .zero, size: ImageRecord.cardSize(for: stored.pixelSize)),
                       file: stored.file, pixelSize: stored.pixelSize)
}

@Suite(.serialized)
struct ImageTests {

    /// Case 13.
    @Test func cardSizes() {
        let title = ImageRecord.titleHeight
        #expect(ImageRecord.cardSize(for: CGSize(width: 4000, height: 2000)) == CGSize(width: 480, height: 240 + title))
        #expect(ImageRecord.cardSize(for: CGSize(width: 100, height: 50)) == CGSize(width: 160, height: 80 + title))
        #expect(ImageRecord.cardSize(for: CGSize(width: 1000, height: 3000)) == CGSize(width: 160, height: 480 + title))
        #expect(ImageRecord.cardSize(width: 20, for: CGSize(width: 100, height: 100)) == CGSize(width: 160, height: 160 + title))
    }

    /// Case 15.
    @Test func storingFiles() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abtest-\(UUID().uuidString.prefix(8))")
        for (type, ext) in [(UTType.png, "png"), (.jpeg, "jpeg"), (.gif, "gif")] {
            let source = try write(picture(30, 20, as: type), "x", in: try { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true); return folder }())
            let stored = try ImageFiles.store(contentsOf: source, in: folder)
            #expect(stored.pixelSize == CGSize(width: 30, height: 20))
            #expect(stored.file.hasSuffix("." + ext), "\(stored.file)")
            #expect(try Data(contentsOf: ImageFiles.url(of: stored.file, in: folder)) == Data(contentsOf: source))
        }
        // Through a symlink, the file it points at.
        let target = try write(picture(12, 8), "target.png", in: folder)
        let link = folder.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(try ImageFiles.store(contentsOf: link, in: folder).pixelSize == CGSize(width: 12, height: 8))
        let pasted = try ImageFiles.store(picture(7, 9), in: folder)
        #expect(pasted.pixelSize == CGSize(width: 7, height: 9))
        #expect(throws: ImageFiles.Failure.notAnImage) { try ImageFiles.store(Data("hello".utf8), in: folder) }
        #expect(throws: ImageFiles.Failure.tooLarge) { try ImageFiles.store(Data(count: ImageFiles.maximumBytes + 1), in: folder) }
        #expect(throws: ImageFiles.Failure.missing) { try ImageFiles.store(contentsOf: folder.appendingPathComponent("none"), in: folder) }
    }
}

/// A gallery from the core: its stack decodes, the top picture first among its pictures.
@Test func aGalleryDecodesItsStack() throws {
    let json = """
    {"id": "00000006-ABCD-4EF0-8A1B-000000000006", "worktree": "/w", "name": "Flow", "frame": [[0, 0], [480, 302]],
     "file": "a.png", "pixelSize": [1280, 720], "stack": [{"file": "b.png", "pixelSize": [390, 844]}]}
    """
    let record = try JSONDecoder().decode(ImageRecord.self, from: Data(json.utf8))
    #expect(record.pictures == [ImageRecord.Picture(file: "a.png", pixelSize: CGSize(width: 1280, height: 720)),
                                ImageRecord.Picture(file: "b.png", pixelSize: CGSize(width: 390, height: 844))])
    let plain = ImageRecord(id: record.id, worktree: "/w", name: "One", frame: record.frame, file: "a.png", pixelSize: record.pixelSize)
    #expect(try !String(decoding: JSONEncoder().encode(plain), as: UTF8.self).contains("stack"))
}
