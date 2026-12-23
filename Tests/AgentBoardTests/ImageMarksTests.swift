@testable import ComposerKit
@testable import AgentBoard
import AppKit
import Testing

@MainActor
struct ImageMarksTests {

    /// Connected beats last sent to beats first on the board; among several connected, the last sent to.
    @Test func recommendsAnAgent() {
        let a = UUID(), b = UUID(), c = UUID()
        #expect(ImageMarks.recommended(connected: [b, c], last: c, all: [a, b, c]) == c)
        #expect(ImageMarks.recommended(connected: [b, c], last: a, all: [a, b, c]) == b)
        #expect(ImageMarks.recommended(connected: [], last: c, all: [a, b, c]) == c)
        #expect(ImageMarks.recommended(connected: [], last: UUID(), all: [a, b]) == a)
        #expect(ImageMarks.recommended(connected: [], last: nil, all: []) == nil)
        // A one-off send to c connects it after b but isn't remembered: b stays recommended.
        #expect(ImageMarks.recommended(connected: [b, c], last: nil, all: [a, b, c]) == b)
        #expect(ImageMarks.recommended(connected: [b, c], last: b, all: [a, b, c]) == b)
        // No connection before: the one-off c is connected now but the board's pick (a) stays.
        #expect(ImageMarks.recommended(connected: [c], last: nil, all: [a, b, c], oneOff: [c]) == a)
    }

    @Test func writesTheMessage() {
        let id = UUID(uuidString: "8F2C41D0-0000-4000-8000-000000000000")!
        var first = ImageMark(area: CGRect(x: 48.4, y: 486, width: 408, height: 132))
        first.text = "The button should say “Pay”.\nNot “Submit”."
        var second = ImageMark(area: CGRect(x: 0, y: 0, width: 10, height: 20))
        second.text = "Too small."
        let text = ImageMarks.message(for: [first, second], on: BoardMention(name: "checkout.png", type: "image", id: id),
                                      pixelSize: CGSize(width: 1440, height: 900), marked: "A7.png")
        #expect(text == """
        Annotations from the user on the image @[checkout.png](image:\(id.uuidString)): 2 marks on a 1440×900 pixel picture.
        Each area is x, y, width, height in the picture's pixels, from the top left corner.

        1. Area 48, 486, 409, 132
           The button should say “Pay”.
           Not “Submit”.

        2. Area 0, 0, 10, 20
           Too small.

        See the picture with the numbered marks drawn on it: image_read with image "\(id.uuidString)" and marks "A7.png".
        See it without marks: image_read with image "\(id.uuidString)".
        """)
    }

    /// Marks on a chat's pictures answer the agent in the chat: by picture, the marked copies attached in order.
    @Test func writesTheChatMessage() {
        var mark = ImageMark(area: CGRect(x: 10, y: 20, width: 30, height: 40))
        mark.text = "Bigger."
        let slide = ImageMarks.Slide(number: 2, marks: [mark], pixelSize: CGSize(width: 800, height: 600), marked: "B2.png")
        #expect(ImageMarks.chatMessage(for: [slide], pictures: 3) == """
        Annotations on the pictures you sent: 1 mark on 1 of the 3 pictures.
        Each area is x, y, width, height in the picture's pixels, from the top left corner. \
        The attached files are the marked pictures, with the numbered marks drawn on them, in this order.

        Picture 2, 800×600 pixels:
        1. Area 10, 20, 30, 40
           Bigger.

        """)
        #expect(ImageMarks.chatMessage(for: [slide], pictures: 1).hasPrefix("Annotations on the picture you sent: 1 mark.\n"))
    }

    /// Areas go to picture pixels and back whatever the card's size; clicks outside the chrome pass through.
    @Test func laysOutAndCatchesClicks() {
        let layout = ImageMarksLayout(card: CGSize(width: 720, height: 450 + 32), pixelSize: CGSize(width: 1440, height: 900))
        let mark = ImageMark(area: layout.area(of: CGRect(x: 100, y: 50, width: 200, height: 80)))
        #expect(mark.area == CGRect(x: 200, y: 100, width: 400, height: 160))
        #expect(layout.rect(of: mark) == CGRect(x: 100, y: 50, width: 200, height: 80))
        #expect(layout.area(of: CGRect(x: 700, y: 440, width: 100, height: 100)) == CGRect(x: 1400, y: 880, width: 40, height: 20))

        let state = ImageMarks(file: "a.png")
        #expect(!layout.catches(CGPoint(x: 20, y: 470), state))  // no pen until the pointer is over the picture
        state.hovered = true
        #expect(layout.catches(CGPoint(x: 20, y: 470), state))  // the pen, under the picture and apart from it
        #expect(!layout.catches(CGPoint(x: 20, y: 454), state))  // the gap between them
        #expect(!layout.catches(CGPoint(x: 20, y: 430), state))  // the picture
        #expect(!layout.catches(CGPoint(x: 300, y: 470), state))  // only the pen until there is something to send
        state.hovered = false
        state.marks = [mark]
        state.select(mark.id)
        #expect(layout.catches(CGPoint(x: 150, y: 60), state) && layout.catches(CGPoint(x: 320, y: 60), state))  // the mark, its balloon
        state.select(nil)
        #expect(state.marks.isEmpty)  // left without a remark
        state.marks = [mark]
        state.marks[0].text = "kept"
        state.select(nil)
        #expect(state.footerOpen && layout.catches(CGPoint(x: 300, y: 500), state) && !layout.catches(CGPoint(x: 320, y: 60), state))  // marks to send keep the bar
        state.marking = true
        #expect(layout.catches(CGPoint(x: 600, y: 300), state))
        #expect(state.escape() && !state.marking && !state.escape())
    }

    /// The pen's path covers a box (with its nib) that is the area the agent gets; marks from before the pen go back and forth inside theirs.
    @Test func turnsTheMarkerPathIntoAnArea() throws {
        let layout = ImageMarksLayout(card: CGSize(width: 720, height: 450 + 32), pixelSize: CGSize(width: 1440, height: 900))
        #expect(layout.nib == 18)
        #expect(layout.area(ofStroke: [CGPoint(x: 100, y: 50), CGPoint(x: 300, y: 60), CGPoint(x: 200, y: 40)]) == CGRect(x: 182, y: 62, width: 436, height: 76))
        #expect(layout.area(ofStroke: [CGPoint(x: 2, y: 2), CGPoint(x: 50, y: 2)]).origin == .zero)  // kept inside the picture

        // The marker's ink: one stroke, as wide as the nib, inside the box it is drawn in.
        let drawing = MarkerInk.drawing([CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10)], nib: 20)
        #expect(drawing.strokes.count == 1 && drawing.strokes[0].ink.inkType == .marker)
        #expect(MarkerInk.bounds([CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 10)], nib: 20).contains(drawing.bounds))

        let old = ImageMark(area: CGRect(x: 0, y: 0, width: 200, height: 100))
        let path = old.path(nib: 20)
        #expect(path.count > 4 && path.allSatisfy { CGRect(x: 10, y: 10, width: 180, height: 80).insetBy(dx: -0.01, dy: -0.01).contains($0) })
        let saved = try JSONDecoder().decode(ImageMark.self, from: Data(#"{"id":"\#(old.id)","area":[[0,0],[200,100]],"text":"x"}"#.utf8))
        #expect(saved.stroke == nil && saved.text == "x")
    }

    @Test func drawsTheMarksOnThePicture() throws {
        let context = try #require(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        // Decoded at half the picture's size: the area lands at half its place.
        let blank = try #require(context.makeImage())
        let data = try #require(ImageMarks.render(blank, marks: [ImageMark(area: CGRect(x: 0, y: 0, width: 200, height: 100))],
                                                  pixelSize: CGSize(width: 400, height: 200)))
        let drawn = try #require(NSBitmapImageRep(data: data))
        #expect(drawn.pixelsWide == 200 && drawn.pixelsHigh == 100)
        let inside = try #require(drawn.colorAt(x: 50, y: 25)), outside = try #require(drawn.colorAt(x: 150, y: 75))
        #expect(inside.blueComponent > inside.redComponent + 0.1)
        #expect(outside.redComponent > 0.99 && outside.blueComponent > 0.99)
    }

    /// Unsent annotations outlive the app; sending them, replacing the picture or removing the image drops them.
    @Test func keepsUnsentAnnotations() throws {
        let suite = "ImageMarksTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let image = UUID()
        let state = ImageMarks(file: "a.png", image: image, defaults: defaults)
        state.marks = [ImageMark(area: CGRect(x: 1, y: 2, width: 30, height: 40), text: "kept"), ImageMark(area: CGRect(x: 5, y: 5, width: 9, height: 9))]

        let reopened = ImageMarks(file: "a.png", image: image, defaults: defaults)
        #expect(reopened.marks.map(\.area) == [CGRect(x: 1, y: 2, width: 30, height: 40)] && reopened.marks.first?.text == "kept")
        #expect(ImageMarks(file: "b.png", image: image, defaults: defaults).marks.isEmpty)  // the picture was replaced

        reopened.marks = []  // sent
        #expect(ImageMarks(file: "a.png", image: image, defaults: defaults).marks.isEmpty)

        state.marks = [ImageMark(area: .zero, text: "again")]
        ImageMarks.forget(image, in: defaults)
        #expect(ImageMarks(file: "a.png", image: image, defaults: defaults).marks.isEmpty)
    }

    /// A gallery's pictures keep their marks apart, by place; removing the image drops them all.
    @Test func keepsEachGalleryPicturesMarksApart() throws {
        let suite = "ImageMarksTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let image = UUID()
        ImageMarks(file: "a.png", image: image, defaults: defaults).marks = [ImageMark(area: .zero, text: "top")]
        // The same picture twice in a gallery: each place has its own.
        ImageMarks(file: "b.png", image: image, slide: 1, defaults: defaults).marks = [ImageMark(area: .zero, text: "second")]
        #expect(ImageMarks(file: "b.png", image: image, slide: 2, defaults: defaults).marks.isEmpty)
        #expect(ImageMarks(file: "b.png", image: image, slide: 1, defaults: defaults).marks.first?.text == "second")
        #expect(ImageMarks(file: "a.png", image: image, defaults: defaults).marks.first?.text == "top")

        ImageMarks.forget(image, in: defaults)
        #expect(ImageMarks(file: "b.png", image: image, slide: 1, defaults: defaults).marks.isEmpty)
        #expect(ImageMarks(file: "a.png", image: image, defaults: defaults).marks.isEmpty)
    }

    @Test func writesTheGalleryMessage() {
        let id = UUID(uuidString: "8F2C41D0-0000-4000-8000-000000000000")!
        let slides = [
            ImageMarks.Slide(number: 1, marks: [ImageMark(area: CGRect(x: 0, y: 0, width: 10, height: 20), text: "Too small.")],
                             pixelSize: CGSize(width: 800, height: 600), marked: "A1.png"),
            ImageMarks.Slide(number: 3, marks: [ImageMark(area: CGRect(x: 5, y: 6, width: 7, height: 8), text: "Say “Pay”.\nNot “Submit”."),
                                                ImageMark(area: CGRect(x: 1, y: 1, width: 2, height: 2), text: "Gone.")],
                             pixelSize: CGSize(width: 390, height: 844), marked: "A3.png"),
        ]
        let text = ImageMarks.message(for: slides, on: BoardMention(name: "Flow", type: "image", id: id), pictures: 4)
        #expect(text == """
        Annotations from the user on the gallery @[Flow](image:\(id.uuidString)): 3 marks on 2 of its 4 pictures.
        Each area is x, y, width, height in that picture's pixels, from the top left corner.

        Picture 1, 800×600 pixels:
        1. Area 0, 0, 10, 20
           Too small.
        With its numbered marks drawn on it: image_read with image "\(id.uuidString)" and marks "A1.png".

        Picture 3, 390×844 pixels:
        1. Area 5, 6, 7, 8
           Say “Pay”.
           Not “Submit”.
        2. Area 1, 1, 2, 2
           Gone.
        With its numbered marks drawn on it: image_read with image "\(id.uuidString)" and marks "A3.png".

        See a picture without marks: image_read with image "\(id.uuidString)" and its number as picture.
        """)
    }

    /// The lightbox shows a picture as large as fits, never above its own pixels.
    @Test func fitsTheGalleryPicture() {
        #expect(GalleryView.fit(CGSize(width: 2000, height: 1000), in: CGSize(width: 1000, height: 800)) == CGSize(width: 1000, height: 500))
        #expect(GalleryView.fit(CGSize(width: 390, height: 844), in: CGSize(width: 1000, height: 422)) == CGSize(width: 195, height: 422))
        #expect(GalleryView.fit(CGSize(width: 300, height: 200), in: CGSize(width: 1000, height: 800)) == CGSize(width: 300, height: 200))
    }

    /// Zooming keeps the point under the pointer in place, and a zoomed picture never moves past its edges.
    @Test func zoomsWhereThePointerIsAndKeepsThePictureInView() {
        // From all of it to 2×, at 100 points right of the middle: the picture moves 100 left so that point stays.
        #expect(GalleryView.anchoredPan(.zero, from: 1, to: 2, at: CGSize(width: 100, height: 0)) == CGSize(width: -100, height: 0))
        #expect(GalleryView.anchoredPan(.zero, from: 2, to: 2, at: CGSize(width: 50, height: 50)) == .zero)
        let fitted = CGSize(width: 800, height: 400), area = CGSize(width: 800, height: 600)
        // At 2× it is 1600×800 in 800×600: 400 points of room each side across, 100 up and down.
        #expect(GalleryView.clamped(CGSize(width: -900, height: 300), fitted: fitted, zoom: 2, area: area) == CGSize(width: -400, height: 100))
        #expect(GalleryView.clamped(CGSize(width: 50, height: 50), fitted: fitted, zoom: 1, area: area) == .zero)
    }

    /// Piled cards lean by their file, so they stay put, alternate sides, and fan out further when hovered.
    @Test func pilesTheGalleryCards() {
        let first = ImageCardLayer.lean(of: "a.png", at: 0, fanned: false), again = ImageCardLayer.lean(of: "a.png", at: 0, fanned: false)
        let second = ImageCardLayer.lean(of: "b.png", at: 1, fanned: false), fanned = ImageCardLayer.lean(of: "a.png", at: 0, fanned: true)
        #expect(first.angle == again.angle && first.shift == again.shift)
        #expect(first.angle > 0 && second.angle < 0 && second.shift.height > first.shift.height)
        #expect(abs(fanned.angle) > abs(first.angle) && fanned.shift.height > first.shift.height)
        #expect(abs(first.angle) < .pi / 30)
    }

    /// The balloon goes to the mark's left when the window ends first; a click finds the mark on top.
    @Test func flipsTheBalloonAndFindsTheMark() {
        let layout = ImageMarksLayout(card: CGSize(width: 720, height: 450 + 32), pixelSize: CGSize(width: 720, height: 450))
        let mark = ImageMark(area: CGRect(x: 400, y: 50, width: 200, height: 80))
        #expect(layout.balloon(of: mark).minX == 610)
        #expect(layout.balloon(of: mark, room: 800).maxX == 390)
        #expect(layout.balloon(of: ImageMark(area: CGRect(x: 100, y: 50, width: 200, height: 80)), room: 400).minX == 0)

        let over = ImageMark(area: CGRect(x: 450, y: 60, width: 50, height: 50))
        #expect(layout.mark(at: CGPoint(x: 460, y: 70), in: [mark, over])?.id == over.id)
        #expect(layout.mark(at: CGPoint(x: 410, y: 70), in: [mark, over])?.id == mark.id)
        #expect(layout.mark(at: CGPoint(x: 10, y: 10), in: [mark, over]) == nil)
    }
}
