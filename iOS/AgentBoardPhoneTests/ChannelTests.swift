import UIKit
import TerminalRenderer
import Metal
import CryptoKit
import Foundation
import TerminalCore
import XCTest
@testable import AgentBoardPhone
@testable import AgentRuntime

/// The phone's side of "The channel" and "Board identity" (docs/hosts.md) against a fake relay
/// that plays the host's side, written from the doc, not from HostChannel.swift.
final class ChannelTests: XCTestCase {
    func testTrustedBoardGetsAStreamToTheCore() throws {
        let board = Curve25519.Signing.PrivateKey()
        let host = try FakeHost(trusting: [board.publicKey.rawRepresentation])
        let opened = host.open(hostKey: host.identity.publicKey.rawRepresentation,
                                      board: .init(key: board, name: "Phone"))
        guard case .channel(let fd) = opened else { return XCTFail("\(opened)") }
        defer { close(fd) }
        XCTAssertEqual(write(fd, "ping", 4), 4)
        var buffer = [UInt8](repeating: 0, count: 16)
        XCTAssertEqual(read(fd, &buffer, 16), 4)
        XCTAssertEqual(Array(buffer.prefix(4)), Array("ping".utf8))
        XCTAssertEqual(host.carried, "core")
        XCTAssertEqual(host.name, "Phone")
    }

    func testUnknownBoardIsPending() throws {
        let host = try FakeHost(trusting: [Curve25519.Signing.PrivateKey().publicKey.rawRepresentation])
        let opened = host.open(hostKey: host.identity.publicKey.rawRepresentation,
                                      board: .init(key: Curve25519.Signing.PrivateKey(), name: "Phone"))
        XCTAssertEqual(opened, .pending(trusted: 1))
    }

    func testAHostThatIsNotWhoItsKeySaysGetsNothing() throws {
        let board = Curve25519.Signing.PrivateKey()
        let host = try FakeHost(trusting: [board.publicKey.rawRepresentation])
        let opened = host.open(hostKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                                      board: .init(key: board, name: "Phone"))
        XCTAssertEqual(opened, .failed)
        XCTAssertNil(host.name, "no proof goes to a host that didn't prove itself")
    }

    /// A host no transport can reach says why, in the transport's own words; one that answers nothing, its `unreachable`.
    @MainActor func testAnUnreachableHostShowsTheTransportsReason() throws {
        struct Fake: HostTransport {
            let ready: Bool
            var id: String { "fake" }
            var title: String { "Fake" }
            func availability() -> TransportAvailability { ready ? .ready : .unavailable(reason: "Fake isn't connected on this device.") }
            func dial(_ record: HostRecord, timeout: Double) -> HostChannel.Line? { nil }
        }
        let id = UUID()
        let link = HostLink(host: Host(id: id.uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        XCTAssertEqual(link.whyUnreachable, "The host didn't answer.")
        func open(ready: Bool) -> HostChannel.Opened {
            HostChannel.open(host: HostRecord(id: id), hostKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation,
                             board: .init(key: Curve25519.Signing.PrivateKey(), name: "Phone"), carrying: .core,
                             transports: [Fake(ready: ready)], timeout: 2, took: nil) { Data(repeating: 1, count: 32) }
        }
        XCTAssertEqual(open(ready: false), .failed)
        XCTAssertEqual(link.whyUnreachable, "Fake isn't connected on this device.")
        XCTAssertEqual(open(ready: true), .failed)
        XCTAssertEqual(link.whyUnreachable, "Not reachable over Fake.")
        HostChannel.failures.set(id, nil)
        XCTAssertEqual(link.whyUnreachable, "The host didn't answer.")
    }

    func testBoardIdentityFixture() throws {
        let fixture = try JSONSerialization.jsonObject(with: Data(contentsOf: Self.repo.appendingPathComponent("core/fixtures/board-identity.json"))) as! [String: String]
        func hex(_ key: String) -> Data { Data(stride(from: 0, to: fixture[key]!.count, by: 2).map { UInt8(fixture[key]!.dropFirst($0).prefix(2), radix: 16)! }) }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: hex("board_identity_seed"))
        XCTAssertEqual(key.publicKey.rawRepresentation, hex("board_identity_key"))
        XCTAssertEqual(HostChannel.signed(boardEphemeral: hex("board_ephemeral_key"), hostEphemeral: hex("host_ephemeral_key"),
                                          hostIdentity: hex("host_identity_key")), hex("signed"))
        XCTAssertEqual(HostChannel.fingerprint(of: hex("board_identity_key")), fixture["fingerprint"])
        let proof = HostChannel.proof(.init(key: key, name: fixture["name"]!), boardEphemeral: hex("board_ephemeral_key"),
                                      hostEphemeral: hex("host_ephemeral_key"), hostIdentity: hex("host_identity_key"))!
        XCTAssertEqual(proof.prefix(32), hex("proof").prefix(32))
        XCTAssertEqual(proof.dropFirst(96), hex("proof").dropFirst(96))
        XCTAssertTrue(key.publicKey.isValidSignature(proof.dropFirst(32).prefix(64), for: hex("signed")))
    }

    /// A snapshot as the core sends it restores to the same screen, byte for byte.
    func testRestoresCoreSnapshotFixtures() throws {
        let folder = Self.repo.appendingPathComponent("core/fixtures/terminal")
        let names = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".snapshot") }
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let bytes = try [UInt8](Data(contentsOf: folder.appendingPathComponent(name)))
            let terminal = Terminal(cols: 10, rows: 5)
            XCTAssertTrue(terminal.restore(bytes), name)
            XCTAssertEqual(terminal.snapshot(), bytes, name)
        }
    }

    /// What the card draws: a mirrored session fed the core's snapshot, then output, through
    /// the same calls `CoreClient` makes, rendered by the same Metal layer the card uses.
    @MainActor func testMirroredSessionShowsSnapshotAndOutput() throws {
        let bytes = try [UInt8](Data(contentsOf: Self.repo.appendingPathComponent("core/fixtures/terminal/agent_fullscreen.snapshot")))
        let expected = Terminal(cols: 10, rows: 5)
        XCTAssertTrue(expected.restore(bytes))
        XCTAssertFalse(expected.screenText().allSatisfy(\.isEmpty))
        let session = AgentSession(cols: 80, rows: 24)
        session.isObserved = true
        var changes = 0
        session.onChange = { changes += 1 }
        session.coreSnapshot(bytes)
        XCTAssertEqual(session.withTerminal { $0.screenText() }, expected.screenText())
        Array("\r\nphone-ok".utf8).withUnsafeBytes { session.coreReceived($0) }
        XCTAssertTrue(session.withTerminal { $0.screenText() }.contains { $0.contains("phone-ok") })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertGreaterThan(changes, 0, "the card is told to redraw")
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let glyphs = try XCTUnwrap(GlyphCache(device: device, font: UIFont.monospacedSystemFont(ofSize: 36, weight: .regular) as CTFont), "the glyph atlas the card uses at 3x")
        let layer = TerminalLayer(device: device)
        session.withTerminalForDisplay { _ = layer.update(from: $0, theme: .light, glyphs: glyphs) }
        XCTAssertEqual(layer.cols, expected.cols)
        XCTAssertEqual(layer.rows, expected.rows)
    }

    static let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
}

/// The host as docs/hosts.md writes it: answers the board over an in-memory transport (a
/// socket pair, no network), then echoes the stream.
final class FakeHost: @unchecked Sendable {
    let identity = Curve25519.Signing.PrivateKey()
    private let trusted: [Data]
    private let lock = NSLock()
    private var _carried: String?
    private var _name: String?
    var carried: String? { lock.withLock { _carried } }
    var name: String? { lock.withLock { _name } }

    init(trusting trusted: [Data]) throws { self.trusted = trusted }

    /// What `HostChannel.open` does over a transport that leads here, with a ticket from nowhere.
    func open(hostKey: Data, board: HostChannel.Board) -> HostChannel.Opened {
        HostChannel.open(host: HostRecord(id: UUID()), hostKey: hostKey, board: board, carrying: .core,
                         transports: [Pipe(host: self)], timeout: 5, took: nil) { Data(repeating: 7, count: 32) }
    }

    private struct Pipe: HostTransport {
        let host: FakeHost
        var id: String { "fake" }
        var title: String { "Fake" }
        func availability() -> TransportAvailability { .ready }
        func dial(_ record: HostRecord, timeout: Double) -> HostChannel.Line? { host.line() }
    }

    private func line() -> HostChannel.Line {
        var pair: [Int32] = [0, 0]
        precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        var one: Int32 = 1
        for fd in pair { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }
        let fd = pair[1]
        Thread.detachNewThread { self.serve(Messages(fd: fd)) }
        return HostChannel.framed(pair[0])
    }

    private func serve(_ line: Messages) {
        let info = Data("agentboard channel v1".utf8)
        guard let boardEphemeral = line.receive(), boardEphemeral.count == 32,
              let theirs = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: boardEphemeral) else { return line.close() }
        let mine = Curve25519.KeyAgreement.PrivateKey()
        let hostEphemeral = mine.publicKey.rawRepresentation
        let salt = boardEphemeral + hostEphemeral
        line.send(hostEphemeral + (try! identity.signature(for: info + salt)))
        let keys = try! mine.sharedSecretFromKeyAgreement(with: theirs)
            .hkdfDerivedSymmetricKey(using: SHA256.self, salt: salt, sharedInfo: info, outputByteCount: 64).withUnsafeBytes { Data($0) }
        let (fromBoard, toBoard) = (SymmetricKey(data: keys.prefix(32)), SymmetricKey(data: keys.suffix(32)))
        var heard: UInt64 = 0, said: UInt64 = 0
        func open() -> Data? {
            guard let message = line.receive(), message.count >= 16,
                  let box = try? ChaChaPoly.SealedBox(nonce: HostChannel.nonce(heard), ciphertext: message.dropLast(16), tag: message.suffix(16)),
                  let plain = try? ChaChaPoly.open(box, using: fromBoard) else { return nil }
            heard += 1
            return plain
        }
        func seal(_ plain: Data) {
            let box = try! ChaChaPoly.seal(plain, using: toBoard, nonce: HostChannel.nonce(said))
            said += 1
            line.send(box.ciphertext + box.tag)
        }
        // The ticket comes first, then the proof: key, signature over the two ephemeral keys and
        // this host's identity, name.
        guard open() != nil, let proof = open(), proof.count >= 96, proof.count <= 160,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: proof.prefix(32)),
              key.isValidSignature(proof.dropFirst(32).prefix(64),
                                   for: Data("agentboard board v1".utf8) + boardEphemeral + hostEphemeral + identity.publicKey.rawRepresentation)
        else { return line.close() }
        lock.withLock { _name = String(decoding: proof.dropFirst(96), as: UTF8.self) }
        guard trusted.contains(proof.prefix(32)) else {
            seal(Data("pending \(trusted.count)".utf8))
            return line.close()
        }
        seal(Data("trusted".utf8))
        guard let kind = open() else { return line.close() }
        lock.withLock { _carried = String(decoding: kind, as: UTF8.self) }
        while let chunk = open() { seal(chunk) }
        line.close()
    }

    /// Blocking messages over one socket, each behind its length (4 bytes, big-endian).
    final class Messages: @unchecked Sendable {
        let fd: Int32
        init(fd: Int32) { self.fd = fd }

        func receive() -> Data? {
            var time = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &time, socklen_t(MemoryLayout<timeval>.size))
            func fill(_ count: Int) -> Data? {
                var data = Data(count: count), filled = 0
                while filled < count {
                    let got = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + filled, count - filled) }
                    guard got > 0 else { return nil }
                    filled += got
                }
                return data
            }
            guard let length = fill(4) else { return nil }
            return fill(Int(length.reduce(0) { $0 << 8 | UInt32($1) }))
        }

        func send(_ data: Data) {
            let frame = withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) } + data
            _ = frame.withUnsafeBytes { write(fd, $0.baseAddress!, frame.count) }
        }

        func close() { Darwin.close(fd) }
    }
}

/// How a host link lives through trips to other apps, without sockets.
final class LinkLifecycleTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    private func connected() -> LinkLifecycle {
        var lifecycle = LinkLifecycle()
        lifecycle.opened()
        return lifecycle
    }

    func testAChannelThatSurvivedTheTripIsKept() {
        var lifecycle = connected()
        XCTAssertEqual(lifecycle.background(), .keep)
        XCTAssertEqual(lifecycle.foreground(alive: true, at: start), .keep)
        XCTAssertTrue(lifecycle.shown)
        XCTAssertNil(lifecycle.downSince)
    }

    func testOnlyAnExpiredBackgroundTaskClosesTheChannel() {
        var lifecycle = connected()
        XCTAssertEqual(lifecycle.expired(), .keep)
        _ = lifecycle.background()
        XCTAssertEqual(lifecycle.expired(), .close)
    }

    func testADropWhileAsleepWaitsForTheReturnAndReconnectsQuietly() {
        var lifecycle = connected()
        _ = lifecycle.background()
        XCTAssertEqual(lifecycle.dropped(at: start), .keep)
        XCTAssertTrue(lifecycle.shown)
        // Minutes later: the grace counts from the return.
        let back = start.addingTimeInterval(300)
        XCTAssertEqual(lifecycle.foreground(alive: false, at: back), .reconnect)
        XCTAssertTrue(lifecycle.shown)
        XCTAssertEqual(lifecycle.check(at: back.addingTimeInterval(LinkLifecycle.grace - 1)), .reconnect)
        lifecycle.opened()
        XCTAssertTrue(lifecycle.shown)
        XCTAssertNil(lifecycle.downSince)
    }

    func testAReconnectThatOutlastsTheGraceShowsTheFailure() {
        var lifecycle = connected()
        XCTAssertEqual(lifecycle.dropped(at: start), .reconnect)
        XCTAssertEqual(lifecycle.dropped(at: start.addingTimeInterval(3)), .reconnect)
        XCTAssertEqual(lifecycle.dropped(at: start.addingTimeInterval(LinkLifecycle.grace)), .showFailure)
        XCTAssertFalse(lifecycle.shown)
        // From then on, drops show as they are.
        XCTAssertEqual(lifecycle.dropped(at: start.addingTimeInterval(20)), .showFailure)
    }

    func testALinkNeverConnectedShowsItsFailureAtOnce() {
        var lifecycle = LinkLifecycle()
        XCTAssertEqual(lifecycle.dropped(at: start), .showFailure)
        XCTAssertEqual(lifecycle.foreground(alive: false, at: start), .reconnect)
        XCTAssertNil(lifecycle.downSince)
    }

    func testTrustWithdrawnShowsAtOnce() {
        var lifecycle = connected()
        lifecycle.lost()
        XCTAssertEqual(lifecycle.dropped(at: start), .showFailure)
    }
}
