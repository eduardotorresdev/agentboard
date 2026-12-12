import AVFoundation
import Connections
import CoreGraphics
import Foundation
import Testing
@testable import Orchestration

/// `frames` frames at 10 fps, each a different gray, and a single keyframe at the start: the
/// long GOP of a screen recording.
private func longGOPVideo(at url: URL, frames: Int) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48,
        AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalKey: 100_000, AVVideoAllowFrameReorderingKey: false],
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: 64,
        kCVPixelBufferHeightKey as String: 48,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    for frame in 0..<frames {
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 255 / max(1, frames - 1)), CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 10))
    }
    input.markAsFinished()
    if frames == 1 { writer.endSession(atSourceTime: CMTime(value: 1, timescale: 10)) }
    await writer.finishWriting()
    #expect(writer.status == .completed, "\(String(describing: writer.error))")
}

/// The mean gray of a JPEG frame, 0…255.
private func gray(_ jpeg: Data) throws -> Int {
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.interpolationQuality = .medium
    context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return Int(context.data!.load(as: UInt8.self))
}

private func temporaryFolder() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abvideo-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite(.serialized)
struct VideoToolTests {
    /// The frames come from the asked times, not the keyframe before them, labeled with the time they show.
    @Test func framesAreExactOnALongGOP() async throws {
        let dir = try temporaryFolder()
        let clip = dir.appendingPathComponent("long.mp4")
        try await longGOPVideo(at: clip, frames: 40)
        let stored = try await ImageFiles.storeMedia(contentsOf: clip, in: dir)
        let frames = try #require(await ImageFiles.readingVideo(stored.file, in: dir))
        #expect(frames.count == ImageFiles.readFrames)
        for (frame, asked) in zip(frames, ImageFiles.sampleTimes(duration: stored.duration ?? 0)) {
            #expect(abs(frame.second - asked) <= 0.1, "asked \(asked), got \(frame.second)")
        }
        let grays = try frames.map { try gray($0.jpeg) }
        #expect(grays == grays.sorted() && Set(grays).count == frames.count, "\(grays)")
    }

    @Test func aOneFrameVideoGivesOneFrame() async throws {
        let dir = try temporaryFolder()
        let clip = dir.appendingPathComponent("still.mp4")
        try await longGOPVideo(at: clip, frames: 1)
        let stored = try await ImageFiles.storeMedia(contentsOf: clip, in: dir)
        #expect(try #require(await ImageFiles.readingVideo(stored.file, in: dir)).count == 1)
    }

}
