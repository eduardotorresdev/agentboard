import Foundation

// Liveness and resuming (docs/bus.md, "Session, liveness and resuming"), for board and core
// alike, from protocol 12. Plain values with the time passed in, so tests drive the clock.

/// Where a board picks its line up again: the session the core gave it and the last event it applied.
public struct CoreResume: Codable, Equatable, Sendable {
    public var session: UUID
    public var seq: UInt64
}

/// Each side pings after `quiet` seconds without hearing the other, and calls the line dead
/// after `dead` seconds of it.
struct Liveness {
    static let quiet = 10.0
    static let dead = 25.0

    enum Action { case none, ping, dead }

    private var heard: Double
    private var pinged: Double

    init(now: Double) {
        heard = now
        pinged = now
    }

    mutating func hear(_ now: Double) { heard = now }

    mutating func tick(_ now: Double) -> Action {
        if now - heard >= Self.dead { return .dead }
        guard now - heard >= Self.quiet, now - pinged >= Self.quiet else { return .none }
        pinged = now
        return .ping
    }

    /// A `status` frame's payload: `{"ping":ms}` or `{"pong":ms}`.
    static func message(_ kind: String, _ ms: Int64) -> [UInt8] { Array(#"{"\#(kind)":\#(ms)}"#.utf8) }

    /// The ms of a ping, to send back in its pong.
    static func ping(in payload: ArraySlice<UInt8>) -> Int64? {
        ((try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any])?["ping"].flatMap { ($0 as? NSNumber)?.int64Value }
    }

    /// The ms a pong echoes: when its ping was sent.
    static func pong(in payload: ArraySlice<UInt8>) -> Int64? {
        ((try? JSONSerialization.jsonObject(with: Data(payload))) as? [String: Any])?["pong"].flatMap { ($0 as? NSNumber)?.int64Value }
    }
}

/// The events a core sent a board, kept for when it reconnects: the last `capacity`, none older
/// than `age` seconds.
struct Journal {
    static let capacity = 4096
    static let age = 300.0

    private var entries: [(seq: UInt64, time: Double, kind: FrameKind, payload: [UInt8])] = []
    private var start = 0
    private(set) var last: UInt64 = 0

    /// Keeps an event; returns its sequence number.
    mutating func append(_ kind: FrameKind, _ payload: [UInt8], now: Double) -> UInt64 {
        last += 1
        entries.append((last, now, kind, payload))
        prune(now)
        return last
    }

    /// The events after `seq`, or nil when some of them are no longer kept.
    mutating func since(_ seq: UInt64, now: Double) -> [(seq: UInt64, kind: FrameKind, payload: [UInt8])]? {
        prune(now)
        guard seq <= last else { return nil }
        let first = start < entries.count ? entries[start].seq : last + 1
        guard seq + 1 >= first else { return nil }
        return entries[start...].filter { $0.seq > seq }.map { ($0.seq, $0.kind, $0.payload) }
    }

    private mutating func prune(_ now: Double) {
        while start < entries.count, entries.count - start > Self.capacity || now - entries[start].time > Self.age { start += 1 }
        if start > 1024 {
            entries.removeFirst(start)
            start = 0
        }
    }

    /// A `sequenced` frame's payload: the sequence number (8 bytes, big-endian), the frame's kind, its payload.
    static func wrap(_ seq: UInt64, _ kind: FrameKind, _ payload: [UInt8]) -> [UInt8] {
        withUnsafeBytes(of: seq.bigEndian) { Array($0) } + [kind.rawValue] + payload
    }

    static func unwrap(_ payload: ArraySlice<UInt8>) -> (seq: UInt64, kind: FrameKind, payload: ArraySlice<UInt8>)? {
        guard payload.count >= 9, let kind = FrameKind(rawValue: payload[payload.startIndex + 8]) else { return nil }
        let seq = payload.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        return (seq, kind, payload.dropFirst(9))
    }
}

/// A session's latest output, by byte offset since it started on this core, for a board that
/// resumes its terminal.
struct OutputTail {
    static let capacity = 256 * 1024

    private var bytes: [UInt8] = []
    /// The offset just past the last byte.
    private(set) var end: UInt64 = 0

    mutating func append(_ chunk: UnsafeRawBufferPointer) {
        end += UInt64(chunk.count)
        bytes.append(contentsOf: chunk)
        if bytes.count > Self.capacity * 2 { bytes.removeFirst(bytes.count - Self.capacity) }
    }

    /// What came after `offset`, or nil when it is no longer kept.
    func since(_ offset: UInt64) -> [UInt8]? {
        guard offset <= end, end - offset <= UInt64(bytes.count) else { return nil }
        return Array(bytes.suffix(Int(end - offset)))
    }
}

/// The answers to the last `capacity` requests, by request id, so a request sent again is
/// answered again without being done twice.
public struct Answers<Answer> {
    static var capacity: Int { 1024 }

    public enum Seen { case new, running, answered(Answer) }

    private var answers: [UUID: Answer?] = [:]
    private var order: [UUID] = []

    public init() {}

    /// Notes request `id`: whether it is new (do it), still running, or answered (send that again).
    public mutating func begin(_ id: UUID) -> Seen {
        if let known = answers[id] { return known.map { .answered($0) } ?? .running }
        answers[id] = .some(nil)
        order.append(id)
        if order.count > Self.capacity { answers[order.removeFirst()] = nil }
        return .new
    }

    public mutating func finish(_ id: UUID, _ answer: Answer) {
        if answers[id] != nil { answers[id] = .some(answer) }
    }
}
