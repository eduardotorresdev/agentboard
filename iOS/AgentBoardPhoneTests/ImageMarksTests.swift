import ComposerKit
import XCTest
@testable import AgentBoardPhone

/// Marks on a picture: the geometry between screen and picture pixels, the marker, what is kept and what the agent is sent.
@MainActor final class ImageMarksTests: XCTestCase {
    private let layout = ImageMarksLayout(picture: CGSize(width: 400, height: 200), pixelSize: CGSize(width: 1600, height: 800))

    private func defaults() -> UserDefaults {
        let name = "ImageMarksTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    // MARK: Geometry

    func testPixelsAndScreenPointsConvertBothWays() {
        XCTAssertEqual(layout.scale, 0.25)
        let mark = ImageMark(area: CGRect(x: 400, y: 200, width: 800, height: 400))
        XCTAssertEqual(layout.rect(of: mark), CGRect(x: 100, y: 50, width: 200, height: 100))
        XCTAssertEqual(layout.area(of: CGRect(x: 100, y: 50, width: 200, height: 100)), mark.area)
        XCTAssertEqual(layout.area(of: CGRect(x: 300, y: 150, width: -200, height: -100)), mark.area, "dragged up and left")
        XCTAssertEqual(layout.area(of: CGRect(x: 380, y: 180, width: 100, height: 100)), CGRect(x: 1520, y: 720, width: 80, height: 80), "kept inside the picture")
        XCTAssertEqual(layout.area(of: CGRect(x: 500, y: 500, width: 10, height: 10)), .zero, "outside is nothing")
    }

    func testTheNibGrowsWithThePicture() {
        XCTAssertEqual(layout.nib, 10)
        XCTAssertEqual(ImageMarksLayout(picture: CGSize(width: 100, height: 50), pixelSize: CGSize(width: 100, height: 50)).nib, 8, "never under 8")
        XCTAssertEqual(layout.area(ofStroke: [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100)]), CGRect(x: 380, y: 380, width: 440, height: 40), "the box and half a nib around")
        XCTAssertEqual(layout.area(ofStroke: []), .zero)
    }

    func testATouchPicksTheMarkOnTopByAreaOrTab() {
        let under = ImageMark(area: CGRect(x: 0, y: 0, width: 800, height: 400))
        let over = ImageMark(area: CGRect(x: 400, y: 0, width: 400, height: 400))
        XCTAssertEqual(layout.mark(at: CGPoint(x: 150, y: 50), in: [under, over])?.id, over.id)
        XCTAssertEqual(layout.mark(at: CGPoint(x: 20, y: 50), in: [under, over])?.id, under.id)
        XCTAssertEqual(layout.mark(at: CGPoint(x: 10, y: 110), in: [under, over])?.id, under.id, "its numbered tab under the area")
        XCTAssertNil(layout.mark(at: CGPoint(x: 390, y: 190), in: [under, over]))
    }

    func testAMarkWithoutAPathShowsAsBackAndForthOverItsArea() {
        let path = ImageMark(area: CGRect(x: 0, y: 0, width: 100, height: 100)).path(nib: 20)
        XCTAssertGreaterThan(path.count, 2)
        XCTAssertTrue(path.allSatisfy { CGRect(x: 0, y: 0, width: 100, height: 100).contains($0) })
        let drawn = ImageMark(area: .zero, stroke: [CGPoint(x: 1, y: 2)])
        XCTAssertEqual(drawn.path(nib: 20), [CGPoint(x: 1, y: 2)])
    }

    // MARK: The marker

    func testTheInkTrailsTheFingerAndAShortTouchDrawsNothing() {
        var stroke = MarkerStroke(start: CGPoint(x: 10, y: 10))
        stroke.move(to: CGPoint(x: 11, y: 10), layout)
        XCTAssertFalse(stroke.isDrawing, "under 3 points is a tap")
        stroke.move(to: CGPoint(x: 50, y: 10), layout)
        XCTAssertEqual(stroke.points, [CGPoint(x: 10, y: 10), CGPoint(x: 30, y: 10)], "half the way to the finger")
        stroke.move(to: CGPoint(x: 700, y: -40), layout)
        XCTAssertEqual(stroke.points?.last, CGPoint(x: 215, y: 5), "the finger is kept inside the picture")
    }

    func testALiftedStrokeBecomesAMarkInPicturePixels() throws {
        var stroke = MarkerStroke(start: CGPoint(x: 100, y: 100))
        for x in stride(from: 110, through: 300, by: 10) { stroke.move(to: CGPoint(x: x, y: 100), layout) }
        let mark = try XCTUnwrap(stroke.finished(at: CGPoint(x: 300, y: 100), layout, size: .medium))
        XCTAssertEqual(mark.nib, 40, "the nib in pixels, whatever the size on screen")
        XCTAssertGreaterThan(mark.area.width, 600)
        XCTAssertEqual(mark.area.height, 40, accuracy: 0.001)
        XCTAssertEqual(mark.stroke?.first, CGPoint(x: 400, y: 400))
        XCTAssertTrue(mark.text.isEmpty)
        var slip = MarkerStroke(start: CGPoint(x: 100, y: 100))
        slip.move(to: CGPoint(x: 104, y: 100), layout)
        XCTAssertNil(slip.finished(at: CGPoint(x: 104, y: 100), layout, size: .thin), "a slip of the hand is no area")
        XCTAssertNil(MarkerStroke(start: .zero).finished(at: .zero, layout, size: .medium), "a tap draws no mark")
    }

    func testAThickerNibCoversMore() throws {
        func area(_ size: MarkerSize) throws -> CGRect {
            var stroke = MarkerStroke(start: CGPoint(x: 100, y: 100))
            for x in stride(from: 110, through: 300, by: 10) { stroke.move(to: CGPoint(x: x, y: 100), layout) }
            return try XCTUnwrap(stroke.finished(at: CGPoint(x: 300, y: 100), layout, size: size)).area
        }
        XCTAssertLessThan(try area(.thin).height, try area(.medium).height)
        XCTAssertLessThan(try area(.medium).height, try area(.thick).height)
    }

    // MARK: Kept marks

    func testOnlyMarksWithARemarkAreKeptAndTheyOutliveTheState() throws {
        let store = defaults(), image = UUID()
        let marks = ImageMarks(file: "a.png", image: image, defaults: store)
        marks.marks = [ImageMark(area: CGRect(x: 1, y: 2, width: 3, height: 4), text: "Make it bigger"), ImageMark(area: CGRect(x: 5, y: 6, width: 7, height: 8))]
        XCTAssertEqual(marks.kept.count, 1)
        let again = ImageMarks(file: "a.png", image: image, defaults: store)
        XCTAssertEqual(again.marks.map(\.text), ["Make it bigger"], "the one without a remark is not kept")
        XCTAssertTrue(ImageMarks(file: "b.png", image: image, defaults: store).marks.isEmpty, "a replaced picture starts over")
        again.marks = []
        XCTAssertNil(store.data(forKey: "imageMarks." + image.uuidString), "none left clears the entry")
        marks.marks = [ImageMark(area: .zero, text: "x")]
        ImageMarks.forget(image, in: store)
        XCTAssertTrue(ImageMarks(file: "a.png", image: image, defaults: store).marks.isEmpty)
    }

    func testATabStaysInsideThePictureAndCanBeTouched() {
        let bottom = ImageMark(area: CGRect(x: 0, y: 700, width: 400, height: 100))
        let tab = layout.tab(of: bottom)
        XCTAssertEqual(tab.maxY, 200, "inside the picture, as in the copy sent")
        XCTAssertEqual(layout.mark(at: CGPoint(x: tab.midX, y: tab.midY), in: [bottom])?.id, bottom.id)
    }

    func testOnlyANameWeMakeIsWrittenToTheHostAndNotALargePicture() async {
        let png = Data([1, 2, 3])
        XCTAssertTrue(ImageMarks.isMarkedName(ImageMarks.fileName(for: png)))
        for bad in ["a.png", "../" + ImageMarks.fileName(for: png), ImageMarks.fileName(for: png) + "x", ImageMarks.fileName(for: png) + "\n", String(repeating: "A", count: 64) + ".png",
                    ImageMarks.fileName(for: png).replacingOccurrences(of: ".png", with: ".jpg"), ""] {
            XCTAssertFalse(ImageMarks.isMarkedName(bad), bad)
        }
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let stored = await link.storePicture(Data(count: ImageMarks.maximumBytes + 1), as: ImageMarks.fileName(for: png))
        XCTAssertFalse(stored, "over the limit is refused before anything is sent")
        let unnamed = await link.storePicture(png, as: "../x.png")
        XCTAssertFalse(unnamed)
    }

    func testAReopenedPictureHasTheSameMarksState() {
        let link = HostLink(host: Host(id: UUID().uuidString, name: "h", platform: nil, public_key: "", online: true, paths: nil))
        let item = Media(id: UUID(), worktree: "/w", name: "n", frame: .zero, file: "a.png")
        XCTAssertTrue(link.marks(of: item) === link.marks(of: item))
        var replaced = item
        replaced.file = "b.png"
        XCTAssertEqual(link.marks(of: replaced).file, "b.png", "a replaced picture starts over")
    }

    func testPickingAMarkDropsOnesLeftWithoutARemark() {
        let marks = ImageMarks(file: "a.png", defaults: defaults())
        let kept = ImageMark(area: .zero, text: "x"), blank = ImageMark(area: .zero), other = ImageMark(area: .zero)
        marks.marks = [kept, blank, other]
        marks.select(other.id)
        XCTAssertEqual(marks.marks.map(\.id), [kept.id, other.id])
        XCTAssertEqual(marks.selected, other.id)
        marks.select(nil)
        XCTAssertNil(marks.selected)
    }

    // MARK: Who gets them, and what

    func testTheAgentSendGoesToUnlessAnotherIsPicked() {
        let a = UUID(), b = UUID(), c = UUID()
        XCTAssertEqual(ImageMarks.recommended(connected: [a, b], last: b, all: [a, b, c]), b)
        XCTAssertEqual(ImageMarks.recommended(connected: [a, b], last: c, all: [a, b, c]), a)
        XCTAssertEqual(ImageMarks.recommended(connected: [], last: c, all: [a, b, c]), c)
        XCTAssertEqual(ImageMarks.recommended(connected: [], last: UUID(), all: [a, b]), a)
        XCTAssertNil(ImageMarks.recommended(connected: [], last: nil, all: []))
    }

    func testTheMessageIsTheMacsAndTheDeliverIsWhatTheCoreTakes() throws {
        let image = BoardMention(name: "Checkout", type: "image", id: UUID(uuidString: "00000005-ABCD-4EF0-8A1B-000000000005")!)
        let text = ImageMarks.message(for: [ImageMark(area: CGRect(x: 48.4, y: 486, width: 408, height: 131.6), text: "Say Pay\nnow")], on: image,
                                      pixelSize: CGSize(width: 1440, height: 900), marked: "abc.png")
        XCTAssertTrue(text.hasPrefix("Annotations from the user on the image @[Checkout](image:00000005-ABCD-4EF0-8A1B-000000000005): 1 mark on a 1440×900 pixel picture.\n"))
        XCTAssertTrue(text.contains("\n1. Area 48, 486, 409, 132\n   Say Pay\n   now\n"), "integral areas, remark lines indented")
        XCTAssertTrue(text.contains("image_read with image \"00000005-ABCD-4EF0-8A1B-000000000005\" and marks \"abc.png\"."))
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/fixtures/orchestration")
        for (name, to) in [("request_deliver_to_one", UUID(uuidString: "00000001-ABCD-4EF0-8A1B-000000000001")), ("request_deliver", nil)] {
            let expected = try JSONSerialization.jsonObject(with: Data(contentsOf: fixture.appendingPathComponent(name + ".json"))) as? NSDictionary
            let body = try XCTUnwrap(expected?["deliver"] as? NSDictionary)
            let sent = BoardSay.deliver(from: UUID(uuidString: body["from"] as! String)!, text: body["text"] as! String, to: to)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? NSDictionary, expected, name)
        }
    }

    func testTheMarkedCopyIsThePictureWithTheAreasOnIt() throws {
        let size = CGSize(width: 200, height: 100)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let blank = try XCTUnwrap(UIGraphicsImageRenderer(size: size, format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }.cgImage)
        // The picture's own pixels are twice what was decoded.
        let png = try XCTUnwrap(ImageMarks.render(blank, marks: [ImageMark(area: CGRect(x: 40, y: 20, width: 200, height: 100), text: "x")], pixelSize: CGSize(width: 400, height: 200)))
        let marked = try XCTUnwrap(UIImage(data: png))
        XCTAssertEqual(marked.size, size)
        let pixel = { (x: Int, y: Int) -> [UInt8] in
            var rgba = [UInt8](repeating: 0, count: 4)
            let context = CGContext(data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(marked.cgImage!, in: CGRect(x: -x, y: -(Int(size.height) - 1 - y), width: Int(size.width), height: Int(size.height)))
            return rgba
        }
        XCTAssertGreaterThan(pixel(60, 40)[2], 10, "inside the area (picture x 40...140 of 200 → 20...120) it is tinted blue")
        XCTAssertEqual(pixel(180, 10), [0, 0, 0, 255], "outside it is untouched")
        XCTAssertEqual(ImageMarks.fileName(for: png), ImageMarks.fileName(for: png))
        XCTAssertTrue(ImageMarks.fileName(for: png).hasSuffix(".png"))
        XCTAssertEqual(ImageMarks.fileName(for: png).count, 64 + 4, "named by its content, as the core names a stored picture")
    }
}
