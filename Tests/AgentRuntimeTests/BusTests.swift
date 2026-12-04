import CryptoKit
import Foundation
import Testing
@testable import AgentRuntime

struct BusTests {
    private static func bytes(_ count: Int, seed: UInt8 = 7) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ Int(seed) &+ $0 / 251) })
    }

    @Test func framingRoundTrips() throws {
        let frames = [
            BusFrame(lane: .terminal, payload: Data("ls\r".utf8)),
            BusFrame(lane: .control, payload: Data(repeating: 0x61, count: 300)),
            BusFrame(lane: .control, sequence: 42, body: Data("{}".utf8)),
            BusFrame(lane: .bulk, flags: .last, payload: Self.bytes(BusFrame.maxPayload)),
            BusFrame(lane: .status, payload: Data()),
        ]
        var wire = frames.map { $0.encoded() }.reduce(Data(), +)
        #expect(frames[1].encoded().prefix(4) == Data([0x03, 0x00, 0xAC, 0x02]))
        // Bytes arrive one at a time: nothing comes out until a frame is whole.
        var buffer = Data(), out: [BusFrame] = []
        while !wire.isEmpty {
            buffer.append(wire.removeFirst())
            while let frame = try BusFrame.next(in: &buffer) { out.append(frame) }
        }
        #expect(out == frames)
        #expect(out[2].sequenced?.sequence == 42)
        #expect(out[2].sequenced?.body == Data("{}".utf8))
    }

    @Test func dropsUnknownLanesAndFlagsAndRefusesHugeLengths() throws {
        let keep = BusFrame(lane: .terminal, payload: Data("k".utf8))
        var buffer = Data([0x7F, 0x00, 0x01, 0xAA, 0x01, 0x08, 0x01, 0xBB]) + keep.encoded()
        #expect(try BusFrame.next(in: &buffer) == keep)
        #expect(buffer.isEmpty)
        var huge = Data([0x01, 0x00, 0x81, 0x80, 0x04])
        #expect(throws: BusFrame.Failure.tooLarge) { try BusFrame.next(in: &huge) }
    }

    @Test func aKeyGoesBeforeQueuedBulkChunks() {
        var scheduler = BusScheduler()
        BusStream.chunks(stream: 1, lane: .bulk, data: Self.bytes(200_000), chunkSize: 16 * 1024).forEach { scheduler.enqueue($0) }
        _ = scheduler.next()
        scheduler.enqueue(BusFrame(lane: .control, payload: Data("{}".utf8)))
        scheduler.enqueue(BusFrame(lane: .terminal, payload: Data("a".utf8)))
        #expect(scheduler.next()?.lane == .terminal)
        #expect(scheduler.next()?.lane == .control)
        #expect(scheduler.next()?.lane == .bulk)
        // A tunnel chunk outranks bulk; a rising round trip holds the background class.
        scheduler.enqueue(BusStream.chunks(stream: 2, lane: .tunnel, data: Data("x".utf8))[0])
        #expect(scheduler.next()?.lane == .tunnel)
        scheduler.noteRTT(0.010)
        scheduler.noteRTT(0.040)
        #expect(scheduler.yielding)
        #expect(scheduler.next() == nil)
        scheduler.enqueue(BusFrame(lane: .status, payload: Data()))
        #expect(scheduler.next()?.lane == .status)
        scheduler.noteRTT(0.020)
        #expect(scheduler.next()?.lane == .bulk)
    }

    @Test func neverMoreInFlightThanGranted() {
        var scheduler = BusScheduler()
        let data = Self.bytes(1_000_000)
        BusStream.chunks(stream: 9, lane: .bulk, data: data).forEach { scheduler.enqueue($0) }
        BusStream.chunks(stream: 10, lane: .bulk, data: Self.bytes(1000)).forEach { scheduler.enqueue($0) }
        var inFlight = 0, granted = BusStream.initialCredit, delivered = 0, otherDone = false
        while delivered < data.count {
            while let frame = scheduler.next() {
                if BusStream.id(of: frame) == 10 { otherDone = true; continue }
                inFlight += frame.payload.count - BusStream.headerSize
                #expect(inFlight <= granted)
            }
            // The receiver consumes what arrived and grants that much again.
            delivered += inFlight
            granted += inFlight
            scheduler.grant(stream: 9, bytes: inFlight)
            inFlight = 0
        }
        #expect(delivered == data.count)
        #expect(otherDone, "a stream out of credit must not hold another stream back")
    }

    @Test func chunkSizeFollowsMeasuredBandwidth() {
        #expect(BusScheduler.chunkSize(bytesPerSecond: nil) == 16 * 1024)
        #expect(BusScheduler.chunkSize(bytesPerSecond: 100_000) == 16 * 1024)
        #expect(BusScheduler.chunkSize(bytesPerSecond: 3_000_000) == 30_000)
        #expect(BusScheduler.chunkSize(bytesPerSecond: 1e9) == BusFrame.maxPayload)
        var scheduler = BusScheduler()
        scheduler.noteGranted(1, at: 100)
        scheduler.noteGranted(40_000, at: 100.01)
        #expect(abs(scheduler.chunkSize - 40_000) <= 1)
    }

    @Test func chunkedTransferArrivesWholeOrNotAtAll() throws {
        let data = Self.bytes(150_000)
        let zstd = BusZstd()
        let wire = BusStream.chunks(stream: 3, lane: .bulk, data: data, chunkSize: 16 * 1024).map { zstd.compress($0).encoded() }.reduce(Data(), +)
        #expect(BusStream.chunks(stream: 3, lane: .bulk, data: data, chunkSize: 16 * 1024).allSatisfy { $0.payload.count <= 16 * 1024 })
        var buffer = wire, assembler = BusStream.Assembler(), whole: [(UInt32, Data)] = []
        while let frame = try BusFrame.next(in: &buffer) {
            if let done = assembler.receive(try zstd.decompress(frame)) { whole.append(done) }
            #expect(whole.isEmpty || frame.flags.contains(.last))
        }
        #expect(whole.count == 1 && whole[0].0 == 3 && whole[0].1 == data)

        // A missing chunk drops the stream; a line drop drops what was half received.
        let chunks = BusStream.chunks(stream: 4, lane: .bulk, data: data, chunkSize: 16 * 1024)
        var gap = BusStream.Assembler()
        #expect(chunks.enumerated().compactMap { $0.offset == 2 ? nil : gap.receive($0.element) }.isEmpty)
        var dropped = BusStream.Assembler()
        chunks.dropLast().forEach { _ = dropped.receive($0) }
        dropped.abandon()
        #expect(dropped.receive(chunks.last!) == nil)
        #expect(dropped.pending == 0)
    }

    @Test func compressesOnlyWhenWorthIt() throws {
        let zstd = BusZstd()
        let small = BusFrame(lane: .control, payload: Data(repeating: 0x20, count: 512))
        #expect(zstd.compress(small) == small)
        let noisy = BusFrame(lane: .bulk, payload: Data(SHA512.hash(data: Data()).map { $0 } + (0..<1000).map { _ in UInt8.random(in: 0...255) }))
        #expect(zstd.compress(noisy) == noisy)
        let text = BusFrame(lane: .control, payload: Data(String(repeating: "{\"card\":\"x\"},", count: 200).utf8))
        #expect(zstd.compress(text, allowed: false) == text)
        let packed = zstd.compress(text)
        #expect(packed.flags.contains(.compressed) && packed.payload.count < text.payload.count)
        #expect(try zstd.decompress(packed) == text)
        #expect(!BusZstd.compressible(type: "image/png") && !BusZstd.compressible(type: "application/zip") && BusZstd.compressible(type: "text/plain"))
        #expect(throws: BusZstd.Failure.self) { try zstd.decompress(BusFrame(lane: .control, flags: .compressed, payload: Data("nope".utf8))) }
    }

    @Test func sessionJoinProof() {
        let session = "6F1C2B9A-0D3E-4F5A-8B7C-9D0E1F2A3B4C"
        let key = BusSession.key(channelKey: SymmetricKey(data: Data(repeating: 0x42, count: 32)))
        let proof = BusSession.proof(sessionKey: key, session: session)
        #expect(BusSession.verify(proof: proof, sessionKey: key, session: session))
        #expect(!BusSession.verify(proof: proof, sessionKey: key, session: session.lowercased()))
        #expect(!BusSession.verify(proof: proof, sessionKey: SymmetricKey(size: .bits256), session: session))
        #expect(!BusSession.verify(proof: "%%", sessionKey: key, session: session))
    }

    /// Writes `core/fixtures/bus/<name>.bin` (the bytes on a line) and `<name>.json` (what a
    /// reader must get from them), which the Rust core's tests decode and compare.
    @Test func writesFixtures() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/fixtures/bus")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        func describe(_ frame: BusFrame) -> [String: Any] {
            ["lane": Int(frame.lane.rawValue), "flags": Int(frame.flags.rawValue), "payload_hex": hex(frame.payload)]
        }
        func write(_ name: String, _ wire: Data, _ json: [String: Any]) throws {
            try wire.write(to: folder.appendingPathComponent(name + ".bin"))
            try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted])
                .write(to: folder.appendingPathComponent(name + ".json"))
        }
        func plain(_ name: String, _ description: String, _ frames: [BusFrame], wire: Data? = nil) throws {
            var json: [String: Any] = ["description": description, "frames": frames.map(describe)]
            if let seq = frames.first?.sequenced { json["sequence"] = seq.sequence }
            try write(name, wire ?? frames.map { $0.encoded() }.reduce(Data(), +), json)
        }

        try plain("frame_terminal", "One terminal frame, one-byte length.", [BusFrame(lane: .terminal, payload: Data("ls\r".utf8))])
        try plain("frame_length_300", "A control frame whose LEB128 length takes two bytes (ac 02).",
                  [BusFrame(lane: .control, payload: Data(repeating: 0x61, count: 300))])
        try plain("frame_sequenced", "A control event with flag bit 2: u64 BE sequence 42, then JSON.",
                  [BusFrame(lane: .control, sequence: 42, body: Data("{\"event\":\"x\"}".utf8))])
        try plain("frame_empty", "A status frame with an empty payload.", [BusFrame(lane: .status, payload: Data())])
        let keep = BusFrame(lane: .terminal, payload: Data("k".utf8))
        try plain("frame_unknown_dropped", "An unknown lane (0x7f) and an unknown flag bit (0x08) are dropped; the line keeps the terminal frame after them.",
                  [keep], wire: Data([0x7F, 0x00, 0x01, 0xAA, 0x01, 0x08, 0x01, 0xBB]) + keep.encoded())

        let text = BusFrame(lane: .control, payload: Data(String(repeating: "{\"card\":\"x\"},", count: 200).utf8))
        let packed = BusZstd().compress(text)
        #expect(packed.flags.contains(.compressed))
        var json: [String: Any] = ["description": "A zstd-compressed control frame (flag bit 0); frames hold the payload after decompressing, flags without bit 0.",
                                   "frames": [describe(text)]]
        try write("frame_compressed", packed.encoded(), json)

        let data = Self.bytes(40_000)
        let chunks = BusStream.chunks(stream: 7, lane: .bulk, data: data, chunkSize: 16 * 1024)
        json = ["description": "A bulk stream (id 7) in 16 KiB chunks: header u32 BE stream id, u64 BE offset; the last chunk has flag bit 1.",
                "frames": chunks.map(describe),
                "stream": ["id": 7, "size": data.count, "data_hex": hex(data),
                           "open": String(decoding: BusStream.openMessage(id: 7, lane: .bulk, type: "application/octet-stream", size: data.count, name: "blob"), as: UTF8.self)]]
        try write("stream_bulk", chunks.map { $0.encoded() }.reduce(Data(), +), json)

        let channelKey = Data((0..<32).map { UInt8($0) })
        let session = "6F1C2B9A-0D3E-4F5A-8B7C-9D0E1F2A3B4C"
        let sessionKey = BusSession.key(channelKey: SymmetricKey(data: channelKey))
        let join = BusSession.joinMessage(sessionKey: sessionKey, session: session)
        try write("session", BusFrame(lane: .control, payload: join).encoded(), [
            "description": "Session key = HKDF-SHA256(channel key, no salt, info \"agentboard bus session\", 32 bytes); proof = base64 HMAC-SHA256(session key, UTF-8 session id). The .bin is the join message on control.",
            "channel_key_hex": hex(channelKey), "session": session,
            "session_key_hex": sessionKey.withUnsafeBytes { hex(Data($0)) },
            "proof": BusSession.proof(sessionKey: sessionKey, session: session),
            "frames": [describe(BusFrame(lane: .control, payload: join))],
        ])
    }

    /// Both lines carry messages whole: interactive split across frames on their lanes, background as
    /// `bulk` streams larger than the first credit (so credit has to come back for them to finish).
    @Test(arguments: [false, true]) func coreSocketsCarryMessagesOverBusLines(background: Bool) throws {
        var fds: [Int32] = [0, 0]
        #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let queue = DispatchQueue(label: "bus-test")
        let (left, right) = (CoreSocket(fd: fds[0], queue: queue), CoreSocket(fd: fds[1], queue: queue))
        left.upgrade(background: background)
        right.upgrade(background: background)
        let lock = NSLock()
        var got: [(FrameKind, [UInt8])] = []
        right.onFrame = { kind, payload in lock.withLock { got.append((kind, Array(payload))) } }
        left.start()
        right.start()
        let big = Array(Self.bytes(700_000))
        left.send(.control, Array("{}".utf8))
        left.send(.snapshot, big)
        left.send(.data, Array("tail".utf8))
        let deadline = Date().addingTimeInterval(5)
        while lock.withLock({ got.count }) < 3, Date() < deadline { usleep(10_000) }
        var received = lock.withLock { got }
        try #require(received.count == 3)
        // Background streams finish in any order (a small one passes a large one); interactive keeps the order sent.
        if background { received.sort { $0.1 == Array("{}".utf8) ? true : $1.1 == Array("{}".utf8) ? false : $0.0 == .snapshot } }
        #expect(received[0].0 == .control && received[0].1 == Array("{}".utf8))
        #expect(received[1].0 == .snapshot && received[1].1 == big)
        #expect(received[2].0 == .data && received[2].1 == Array("tail".utf8))
        left.close()
        right.close()
    }
}
