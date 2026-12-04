import Foundation

/// Background streams: chunks with a `stream id u32 BE · offset u64 BE` header, the control
/// messages that open them and grant credit, and the receiver that puts them back together.
public enum BusStream {
    public static let headerSize = 12
    public static let initialCredit = 256 * 1024

    /// `data` as chunks of `chunkSize` payload bytes (clamped to 16...64 KiB); the last carries `.last`.
    public static func chunks(stream: UInt32, lane: BusLane, data: Data, chunkSize: Int = 64 * 1024) -> [BusFrame] {
        let step = min(max(chunkSize, 16 * 1024), BusFrame.maxPayload) - headerSize
        var frames: [BusFrame] = []
        var offset = 0
        repeat {
            let end = min(offset + step, data.count)
            let start = data.startIndex
            let payload = Data(bigEndian: stream) + Data(bigEndian: UInt64(offset)) + data[(start + offset)..<(start + end)]
            frames.append(BusFrame(lane: lane, flags: end == data.count ? .last : [], payload: payload))
            offset = end
        } while offset < data.count
        return frames
    }

    /// The stream id of a background chunk.
    public static func id(of frame: BusFrame) -> UInt32? {
        frame.payload.count >= headerSize ? frame.payload.readBigEndian(at: 0, as: UInt32.self) : nil
    }

    /// `{"stream":{…}}` on `control`, sent before the stream's first chunk.
    public static func openMessage(id: UInt32, lane: BusLane, type: String, size: Int? = nil, name: String? = nil) -> Data {
        var stream: [String: Any] = ["id": id, "lane": "\(lane)", "type": type]
        stream["size"] = size
        stream["name"] = name
        return try! JSONSerialization.data(withJSONObject: ["stream": stream], options: .sortedKeys)
    }

    /// `{"credit":{…}}` on `control`: the receiver consumed `bytes` of `stream` and lets that many more come.
    public static func creditMessage(stream: UInt32, bytes: Int) -> Data {
        try! JSONSerialization.data(withJSONObject: ["credit": ["stream": stream, "bytes": bytes]], options: .sortedKeys)
    }

    /// Puts chunks back together; a stream is handed over whole or not at all.
    public struct Assembler {
        private var partial: [UInt32: Data] = [:]

        public init() {}

        /// The whole stream once its last chunk arrives. A chunk out of order drops its stream.
        public mutating func receive(_ frame: BusFrame) -> (stream: UInt32, data: Data)? {
            guard !frame.lane.isInteractive, let id = BusStream.id(of: frame) else { return nil }
            let offset = frame.payload.readBigEndian(at: 4, as: UInt64.self)
            var data = partial.removeValue(forKey: id) ?? Data()
            guard offset == UInt64(data.count) else { return nil }
            data.append(frame.payload.dropFirst(headerSize))
            if frame.flags.contains(.last) { return (id, data) }
            partial[id] = data
            return nil
        }

        /// The line dropped: everything half-received is gone.
        public mutating func abandon() { partial = [:] }

        public var pending: Int { partial.count }
    }
}

/// Picks the next frame to write: a ready interactive frame first, lower lane first; background
/// chunks only within their stream's credit and while the interactive round trip stays low.
public struct BusScheduler {
    private var queues: [BusLane: [BusFrame]] = [:]
    private var credit: [UInt32: Int] = [:]
    private var minRTT: Double?
    private var lastRTT: Double?
    /// Bytes a second the receiver consumed, from its credit grants (smoothed).
    private var bandwidth: Double?
    private var lastGrant: Double?

    public init() {}

    /// A chunk takes about 10 ms of the measured bandwidth, within 16...64 KiB: on a slow link a key
    /// never waits long behind one.
    public static func chunkSize(bytesPerSecond: Double?) -> Int {
        guard let rate = bytesPerSecond else { return 16 * 1024 }
        return min(max(Int(rate * 0.01), 16 * 1024), BusFrame.maxPayload)
    }

    /// The receiver granted `bytes` more at `now` (seconds, any monotonic clock).
    public mutating func noteGranted(_ bytes: Int, at now: Double) {
        if let lastGrant {
            let rate = Double(bytes) / max(now - lastGrant, 0.001)
            bandwidth = bandwidth.map { $0 * 0.75 + rate * 0.25 } ?? rate
        }
        lastGrant = now
    }

    /// The payload size for the next background stream's chunks.
    public var chunkSize: Int { Self.chunkSize(bytesPerSecond: bandwidth) }

    public mutating func enqueue(_ frame: BusFrame) { queues[frame.lane, default: []].append(frame) }

    /// A `{"credit":…}` arrived for `stream`.
    public mutating func grant(stream: UInt32, bytes: Int) { credit[stream, default: BusStream.initialCredit] += bytes }

    /// Credit left for `stream`: how many more chunk bytes may be in flight.
    public func credit(for stream: UInt32) -> Int { credit[stream] ?? BusStream.initialCredit }

    /// The stream is finished or cancelled: forget its credit.
    public mutating func close(stream: UInt32) { credit[stream] = nil }

    /// shortcut: the minimum is over the line's whole life, not a recent window; decay it if routes change mid-line.
    public mutating func noteRTT(_ seconds: Double) {
        minRTT = min(minRTT ?? seconds, seconds)
        lastRTT = seconds
    }

    /// True while background traffic waits for the interactive round trip to fall back.
    public var yielding: Bool {
        guard let minRTT, let lastRTT else { return false }
        return lastRTT > minRTT + 0.025
    }

    public var isEmpty: Bool { queues.values.allSatisfy(\.isEmpty) }

    public mutating func next() -> BusFrame? {
        let lanes = BusLane.allCases.sorted { $0.rawValue < $1.rawValue }
        for lane in lanes where lane.isInteractive {
            if queues[lane]?.isEmpty == false { return queues[lane]!.removeFirst() }
        }
        guard !yielding else { return nil }
        for lane in lanes where !lane.isInteractive {
            var blocked = Set<UInt32>()
            for (index, frame) in (queues[lane] ?? []).enumerated() {
                let id = BusStream.id(of: frame) ?? 0
                guard !blocked.contains(id) else { continue }
                let cost = max(frame.payload.count - BusStream.headerSize, 0)
                guard cost <= credit(for: id) else { blocked.insert(id); continue }
                credit[id] = credit(for: id) - cost
                return queues[lane]!.remove(at: index)
            }
        }
        return nil
    }
}
