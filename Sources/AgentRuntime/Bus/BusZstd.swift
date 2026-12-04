import Foundation
import libzstd

/// zstd for one connection: a reused context per lane per direction. Each payload is its own zstd
/// frame (no history across payloads), so skipping one that would not shrink never desyncs the peer.
/// Not thread-safe: keep it on the connection's writer/reader.
public final class BusZstd {
    public enum Failure: Error { case corrupt, tooLarge }

    /// Payloads at or below this size go as they are.
    public static let threshold = 512
    /// Largest payload a compressed frame may expand to.
    public static let maxDecompressed = 8 * 1024 * 1024

    private var compressors: [BusLane: OpaquePointer] = [:]
    private var decompressors: [BusLane: OpaquePointer] = [:]

    public init() {}

    deinit {
        compressors.values.forEach { ZSTD_freeCCtx($0) }
        decompressors.values.forEach { ZSTD_freeDCtx($0) }
    }

    /// Bulk content of these types is already compressed: never spend time on it.
    public static func compressible(type: String) -> Bool {
        !(type.hasPrefix("image/") || type.hasPrefix("video/") || ["application/zip", "application/gzip", "application/zstd"].contains(type))
    }

    /// `frame` with its payload compressed when it is over the threshold and comes out smaller.
    public func compress(_ frame: BusFrame, allowed: Bool = true) -> BusFrame {
        guard allowed, !frame.flags.contains(.compressed), frame.payload.count > Self.threshold else { return frame }
        if compressors[frame.lane] == nil { compressors[frame.lane] = ZSTD_createCCtx() }
        guard let context = compressors[frame.lane] else { return frame }
        var out = Data(count: ZSTD_compressBound(frame.payload.count))
        let written = out.withUnsafeMutableBytes { dst in
            frame.payload.withUnsafeBytes { src in
                ZSTD_compressCCtx(context, dst.baseAddress, dst.count, src.baseAddress, src.count, 3)
            }
        }
        guard ZSTD_isError(written) == 0, written < frame.payload.count else { return frame }
        out.count = written
        var result = frame
        result.payload = out
        result.flags.insert(.compressed)
        return result
    }

    /// `frame` with its payload as it was before `compress`.
    public func decompress(_ frame: BusFrame) throws -> BusFrame {
        guard frame.flags.contains(.compressed) else { return frame }
        if decompressors[frame.lane] == nil { decompressors[frame.lane] = ZSTD_createDCtx() }
        guard let context = decompressors[frame.lane] else { throw Failure.corrupt }
        let size = frame.payload.withUnsafeBytes { ZSTD_getFrameContentSize($0.baseAddress, $0.count) }
        guard size < UInt64.max - 1 else { throw Failure.corrupt } // unknown size or not zstd
        guard size <= UInt64(Self.maxDecompressed) else { throw Failure.tooLarge }
        var out = Data(count: Int(size))
        let written = out.withUnsafeMutableBytes { dst in
            frame.payload.withUnsafeBytes { src in
                ZSTD_decompressDCtx(context, dst.baseAddress, dst.count, src.baseAddress, src.count)
            }
        }
        guard ZSTD_isError(written) == 0, written == Int(size) else { throw Failure.corrupt }
        var result = frame
        result.payload = out
        result.flags.remove(.compressed)
        return result
    }
}
