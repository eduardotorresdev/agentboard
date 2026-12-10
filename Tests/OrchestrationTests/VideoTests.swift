import AVFoundation
import Connections
import CoreGraphics
import CryptoKit
import Foundation
import SQLite3
import Testing
@testable import Orchestration

/// A `seconds`-long H.264 clip, `width`×`height`, at `url`.
func makeVideo(at url: URL, width: Int = 64, height: Int = 48, seconds: Int = 1) async throws {
    let writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension == "mov" ? .mov : .mp4)
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    ])
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32ARGB, kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
    ])
    writer.add(input)
    writer.startWriting()
    writer.startSession(atSourceTime: .zero)
    let fps = 10
    for frame in 0..<(seconds * fps) {
        while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
        let pixels = try #require(buffer)
        CVPixelBufferLockBaseAddress(pixels, [])
        memset(CVPixelBufferGetBaseAddress(pixels), Int32(frame * 20 % 255), CVPixelBufferGetDataSize(pixels))
        CVPixelBufferUnlockBaseAddress(pixels, [])
        adaptor.append(pixels, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: CMTimeScale(fps)))
    }
    input.markAsFinished()
    await writer.finishWriting()
    #expect(writer.status == .completed, "\(String(describing: writer.error))")
}

private func folder() throws -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("abvideo-\(UUID().uuidString.prefix(8))")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

@Suite(.serialized)
struct VideoTests {
    @Test func videosAreValidatedAndStored() async throws {
        let dir = try folder()
        let clip = dir.appendingPathComponent("clip.mp4")
        try await makeVideo(at: clip, width: 64, height: 48, seconds: 2)
        #expect(ImageFiles.isVideoFile(clip))

        let stored = try await ImageFiles.storeMedia(contentsOf: clip, in: dir)
        #expect(stored.pixelSize == CGSize(width: 64, height: 48))
        #expect(abs((stored.duration ?? 0) - 2) < 0.2)
        #expect(stored.file.hasSuffix(".mp4"))

        // A container AVFoundation doesn't open natively, and bytes that aren't a video.
        let avi = dir.appendingPathComponent("clip.avi")
        try FileManager.default.copyItem(at: clip, to: avi)
        await #expect(throws: ImageFiles.Failure.notPlayable) { try await ImageFiles.storeMedia(contentsOf: avi, in: dir) }
        let fake = dir.appendingPathComponent("fake.mov")
        try Data("not a video".utf8).write(to: fake)
        await #expect(throws: ImageFiles.Failure.notPlayable) { try await ImageFiles.storeMedia(contentsOf: fake, in: dir) }

        // Larger than the video limit (sparse, so nothing is really written).
        let large = dir.appendingPathComponent("large.mp4")
        try FileManager.default.copyItem(at: clip, to: large)
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: UInt64(ImageFiles.maximumVideoBytes + 1))
        try handle.close()
        await #expect(throws: ImageFiles.Failure.tooLarge) { try await ImageFiles.storeMedia(contentsOf: large, in: dir) }

        let frames = try #require(await ImageFiles.readingVideo(stored.file, in: dir))
        #expect(frames.count == ImageFiles.readFrames)
        #expect(frames.map(\.second) == frames.map(\.second).sorted())
    }

    /// A video is named by its SHA-256: the same clip stored twice, from two places, is one file
    /// and no `.part` is left behind.
    @Test func videosAreDedupedByHash() async throws {
        let dir = try folder()
        let clip = dir.appendingPathComponent("clip.mp4"), again = dir.appendingPathComponent("again.mp4")
        try await makeVideo(at: clip, seconds: 1)
        try FileManager.default.copyItem(at: clip, to: again)

        let first = try await ImageFiles.storeMedia(contentsOf: clip, in: dir)
        let second = try await ImageFiles.storeMedia(contentsOf: again, in: dir)
        let hash = SHA256.hash(data: try Data(contentsOf: clip)).map { String(format: "%02x", $0) }.joined()
        #expect(first.file == hash + ".mp4")
        #expect(second.file == first.file)
        let stored = try FileManager.default.contentsOfDirectory(atPath: ImageFiles.folder(in: dir).path)
        #expect(stored == [first.file])
    }

    /// An images table from before videos (no duration column) keeps its pictures.
    @Test func oldImagesSurviveTheMigration() throws {
        let dir = try folder()
        let url = dir.appendingPathComponent("agentboard.sqlite")
        var db: OpaquePointer?
        #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
        let id = UUID()
        let sql = """
            CREATE TABLE images (id TEXT PRIMARY KEY, worktree TEXT NOT NULL, name TEXT NOT NULL,
                x REAL NOT NULL, y REAL NOT NULL, width REAL NOT NULL, height REAL NOT NULL, file TEXT NOT NULL,
                pixel_width REAL NOT NULL, pixel_height REAL NOT NULL, organization TEXT);
            INSERT INTO images VALUES ('\(id.uuidString)', '/w', 'Shot', 1, 2, 300, 232, 'a.png', 600, 400, NULL);
            """
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)

        let database = try CardDatabase(url: url)
        let images = try database.images()
        #expect(images == [ImageRecord(id: id, worktree: "/w", name: "Shot", frame: CGRect(x: 1, y: 2, width: 300, height: 232),
                                       file: "a.png", pixelSize: CGSize(width: 600, height: 400))])
        #expect(images.first?.isVideo == false)

        let video = ImageRecord(id: UUID(), worktree: "/w", name: "Clip", frame: .zero, file: "b.mp4",
                                pixelSize: CGSize(width: 64, height: 48), duration: 2.5)
        try database.saveImage(video)
        #expect(try CardDatabase(url: url).images().map(\.duration) == [nil, 2.5])
    }

    /// A board or core from before videos sends records without `duration`: they decode as pictures.
    @Test func recordsWithoutDurationDecodeAsPictures() throws {
        let record = ImageRecord(id: UUID(), worktree: "/w", name: "Shot", frame: .zero, file: "a.png", pixelSize: CGSize(width: 2, height: 2))
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json["duration"] = nil
        let decoded = try JSONDecoder().decode(ImageRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(decoded == record && !decoded.isVideo)
    }

}
