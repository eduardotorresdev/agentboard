import Connections
import Foundation
import XCTest
@testable import AgentBoardPhone

/// Moving, naming and removing board elements, and lines, as the core's shared fixtures have them.
final class EditingTests: XCTestCase {
    private static let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../core/fixtures/orchestration")

    private func fixture(_ name: String) throws -> Data { try Data(contentsOf: Self.fixtures.appendingPathComponent(name + ".json")) }

    private func object(_ data: Data) throws -> NSDictionary { try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary) }

    /// The `_0` record of a request fixture, decoded as the phone's mirror.
    private func record<T: Decodable>(_ name: String, as type: T.Type) throws -> T {
        let body = try XCTUnwrap((try object(fixture(name)).allValues.first as? [String: Any])?["_0"])
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: body))
    }

    private func id(_ n: Int) throws -> UUID { try XCTUnwrap(UUID(uuidString: String(format: "%08X-ABCD-4EF0-8A1B-%012X", n, n))) }

    func testEditRequestsAsSwiftEncodesThem() throws {
        let raw = try XCTUnwrap((try object(fixture("request_updateCard"))["updateCard"] as? [String: Any])?["_0"] as? [String: Any])
        let sent: [(String, Data)] = [
            ("request_updatePostIt", BoardSay.updatePostIt(try record("request_updatePostIt", as: PostIt.self))),
            ("request_updateImage", BoardSay.updateImage(try record("request_updateImage", as: Media.self))),
            ("request_updateCard", BoardSay.updateCard(raw)),
            ("request_connect", BoardSay.connect(Line(id: try id(8), a: try id(1), b: try id(2), aSide: .init(rawValue: 1), bSide: .init(rawValue: 3)))),
            ("request_removePostIt", BoardSay.removePostIt(try id(4))),
            ("request_removeImage", BoardSay.removeImage(try id(6))),
            ("request_disconnect", BoardSay.disconnect(try id(8))),
            ("request_setTie", BoardSay.setTie(CableTie(id: try id(7), at: CGPoint(x: 640, y: -20)), lines: [try id(8), try id(9)])),
        ]
        for (name, data) in sent { XCTAssertEqual(try object(data), try object(fixture(name)), name) }
    }

    /// A picture cached before the phone kept its pixel size still makes a request the core reads.
    func testAnImageWithoutItsPixelSizeSendsItsFrameSize() throws {
        var item = try record("request_updateImage", as: Media.self)
        item.pixelSize = nil
        let sent = try object(BoardSay.updateImage(item))
        XCTAssertEqual((sent["updateImage"] as? [String: Any])?["_0"].flatMap { ($0 as? [String: Any])?["pixelSize"] as? [Double] }, [480, 302])
    }

    @MainActor func testAMessagePulsesOnItsLine() throws {
        let message = try XCTUnwrap(BoardHeard.message(try fixture("event_message")))
        XCTAssertEqual([message.from, message.to, message.id], [try id(1), try id(3), try id(9)])
        XCTAssertEqual(message.text, "Run the tests")
        XCTAssertTrue(LinePulses.shared.heard(try fixture("event_message")))
        XCTAssertTrue(LinePulses.shared.live.contains { $0.id == message.id })
        XCTAssertFalse(LinePulses.shared.heard(try fixture("event_connections")))
    }

    /// Changes show at once: the core tells only the other boards.
    @MainActor func testEditsShowOnThePhoneAtOnce() throws {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        link.serviced(try fixture("event_cardUpdated"))
        link.serviced(try fixture("event_postItAdded"))
        let card = try XCTUnwrap(link.cards.first), note = try XCTUnwrap(link.postIts.first)
        // The card keeps what the phone doesn't know, as the core replaces the whole record.
        let before = try XCTUnwrap(link.rawCard(card.id))
        link.rename(card.id, to: "  Reviewer ")
        link.setOrchestrator(card.id, false)
        XCTAssertEqual(link.cards.first?.name, "Reviewer")
        XCTAssertEqual(link.cards.first?.orchestrates, false)
        XCTAssertEqual(Set(try XCTUnwrap(link.rawCard(card.id)).keys), Set(before.keys))
        link.rename(card.id, to: " ")
        XCTAssertEqual(link.cards.first?.name, "Reviewer")

        let moved = CGRect(x: 1, y: 2, width: 340, height: 320)
        link.place(note.id, at: moved)
        link.rename(note.id, to: "Ideas")
        XCTAssertEqual(link.postIts.first.map { [$0.frame, $0.name, $0.text] as [AnyHashable] }, [moved, "Ideas", note.text])
        link.remove(note.id)
        XCTAssertTrue(link.postIts.isEmpty)
    }
}
