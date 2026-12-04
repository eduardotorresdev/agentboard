import Foundation

/// A lane of the bus (docs/bus.md "Lines and lanes"). Within a class a lower number goes first.
public enum BusLane: UInt8, CaseIterable, Sendable {
    case terminal = 0x01, status = 0x02, control = 0x03
    case tunnel = 0x11, bulk = 0x12, sync = 0x13

    public var isInteractive: Bool { rawValue < 0x10 }
}

/// One framed message: `lane u8 · flags u8 · LEB128 payload length · payload`.
public struct BusFrame: Equatable, Sendable {
    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let compressed = Flags(rawValue: 1 << 0)
        public static let last = Flags(rawValue: 1 << 1)
        public static let sequenced = Flags(rawValue: 1 << 2)
        static let known: Flags = [.compressed, .last, .sequenced]
    }

    public enum Failure: Error { case tooLarge, badLength }

    /// Largest payload a line accepts; interactive messages and background chunks both stay under it.
    public static let maxPayload = 64 * 1024

    public var lane: BusLane
    public var flags: Flags
    public var payload: Data

    public init(lane: BusLane, flags: Flags = [], payload: Data) {
        self.lane = lane
        self.flags = flags
        self.payload = payload
    }

    /// A frame whose payload starts with `sequence` as u64 big-endian (events on `control`).
    public init(lane: BusLane, sequence: UInt64, body: Data, flags: Flags = []) {
        self.init(lane: lane, flags: flags.union(.sequenced), payload: Data(bigEndian: sequence) + body)
    }

    /// The sequence number and the rest of the payload, when the frame carries one.
    public var sequenced: (sequence: UInt64, body: Data)? {
        guard flags.contains(.sequenced), payload.count >= 8 else { return nil }
        return (payload.readBigEndian(at: 0, as: UInt64.self), payload.dropFirst(8))
    }

    public func encoded() -> Data {
        var out = Data([lane.rawValue, flags.rawValue])
        var length = UInt64(payload.count)
        repeat {
            let byte = UInt8(length & 0x7F)
            length >>= 7
            out.append(length == 0 ? byte : byte | 0x80)
        } while length != 0
        return out + payload
    }

    /// Takes the next whole frame off the front of `buffer`; nil until one has arrived. Frames with
    /// an unknown lane or flag bit are consumed and dropped. Throws when the line must close.
    public static func next(in buffer: inout Data) throws -> BusFrame? {
        while true {
            let bytes = [UInt8](buffer.prefix(12))
            guard bytes.count >= 3 else { return nil }
            var length: UInt64 = 0, index = 2, shift: UInt64 = 0
            while true {
                guard index < bytes.count else {
                    if bytes.count >= 12 { throw Failure.badLength }
                    return nil
                }
                let byte = bytes[index]
                index += 1
                guard shift < 63 else { throw Failure.badLength }
                length |= UInt64(byte & 0x7F) << shift
                shift += 7
                if byte & 0x80 == 0 { break }
            }
            guard length <= UInt64(maxPayload) else { throw Failure.tooLarge }
            guard buffer.count >= index + Int(length) else { return nil }
            let start = buffer.startIndex
            let payload = Data(buffer[(start + index)..<(start + index + Int(length))])
            buffer = Data(buffer[(start + index + Int(length))...])
            let flags = Flags(rawValue: bytes[1])
            guard let lane = BusLane(rawValue: bytes[0]), Flags.known.isSuperset(of: flags) else { continue }
            return BusFrame(lane: lane, flags: flags, payload: payload)
        }
    }
}

extension Data {
    init<T: FixedWidthInteger>(bigEndian value: T) {
        self = Swift.withUnsafeBytes(of: value.bigEndian) { Data($0) }
    }

    func readBigEndian<T: FixedWidthInteger>(at offset: Int, as: T.Type) -> T {
        prefix(offset + MemoryLayout<T>.size).suffix(MemoryLayout<T>.size).reduce(T(0)) { $0 << 8 | T($1) }
    }
}
