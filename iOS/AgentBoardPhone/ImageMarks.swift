import ComposerKit
import CryptoKit
import SwiftUI
import UIKit

// Marks on a picture, as the Mac's ImageMarks.swift: areas drawn with a marker, each with what should change
// there, sent to an agent with a copy of the picture that has them numbered on it. Not sketches: they are
// kept on this device until sent, and the core only hears them as a `deliver` to one agent.

/// One annotation the user drew on a picture: an area and what should change there.
struct ImageMark: Identifiable, Equatable, Codable {
    var id = UUID()
    /// In the picture's own pixels, from its top left corner: what the agent gets.
    var area: CGRect
    var text = ""
    /// The marker's path, in the picture's pixels: only how it shows. Nil on a mark without one, which
    /// shows as a back-and-forth over its area.
    var stroke: [CGPoint]?
    /// The nib it was painted with, in the picture's pixels; nil for the default one.
    var nib: CGFloat?

    /// The path the marker paints with a nib `nib` pixels wide.
    func path(nib: CGFloat) -> [CGPoint] {
        if let stroke { return stroke }
        let inner = area.insetBy(dx: min(nib / 2, area.width / 2), dy: min(nib / 2, area.height / 2))
        let rows = max(1, Int((inner.height / (nib * 0.75)).rounded(.up)))
        return (0...rows).flatMap { row -> [CGPoint] in
            let y = inner.minY + inner.height * CGFloat(row) / CGFloat(rows)
            return row % 2 == 0 ? [CGPoint(x: inner.minX, y: y), CGPoint(x: inner.maxX, y: y)] : [CGPoint(x: inner.maxX, y: y), CGPoint(x: inner.minX, y: y)]
        }
    }
}

/// The marker's nib, picked while marking.
enum MarkerSize: CaseIterable {
    case thin, medium, thick

    var factor: CGFloat {
        switch self {
        case .thin: 0.55
        case .medium: 1
        case .thick: 1.8
        }
    }

    /// The dot that stands for it on its button.
    var dot: CGFloat {
        switch self {
        case .thin: 4
        case .medium: 7
        case .thick: 11
        }
    }

    var title: String {
        switch self {
        case .thin: "Thin marker"
        case .medium: "Medium marker"
        case .thick: "Thick marker"
        }
    }
}

/// How a picture sits on the screen: `picture` is its size there, `pixelSize` its own.
struct ImageMarksLayout {
    let picture: CGSize
    let pixelSize: CGSize

    /// Screen points per picture pixel.
    var scale: CGFloat { picture.width / max(pixelSize.width, 1) }
    /// The marker's nib, in screen points: grows with the picture, as on the Mac's card.
    var nib: CGFloat { max(8, picture.width * 0.025) }
    static let tab = CGSize(width: 28, height: 22)

    /// The area a marker path in screen points covers, in picture pixels: the box around it and its nib.
    func area(ofStroke points: [CGPoint], nib: CGFloat? = nil) -> CGRect {
        guard let first = points.first else { return .zero }
        let box = points.reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
        let half = (nib ?? self.nib) / 2
        return area(of: box.insetBy(dx: -half, dy: -half))
    }

    /// The nib a mark was painted with, in screen points.
    func nib(of mark: ImageMark) -> CGFloat { mark.nib.map { $0 * scale } ?? nib }

    func rect(of mark: ImageMark) -> CGRect {
        CGRect(x: mark.area.minX * scale, y: mark.area.minY * scale, width: mark.area.width * scale, height: mark.area.height * scale)
    }

    /// The area in picture pixels of a rectangle drawn in screen points, kept inside the picture.
    func area(of rect: CGRect) -> CGRect {
        let inside = rect.standardized.intersection(CGRect(origin: .zero, size: picture))
        guard !inside.isNull else { return .zero }
        return CGRect(x: inside.minX / scale, y: inside.minY / scale, width: inside.width / scale, height: inside.height / scale)
    }

    /// The number's tab, hanging under the mark's area.
    func tab(of mark: ImageMark) -> CGRect {
        let rect = rect(of: mark)
        // Kept inside the picture, so a mark at its bottom edge still has a tab to touch.
        return CGRect(origin: CGPoint(x: rect.minX, y: min(rect.maxY, max(0, picture.height - Self.tab.height))), size: Self.tab)
    }

    /// The mark a touch at `point` lands on (its area or its tab): the one drawn last, on top.
    func mark(at point: CGPoint, in marks: [ImageMark]) -> ImageMark? {
        marks.last { rect(of: $0).contains(point) || tab(of: $0).contains(point) }
    }

    /// A touch kept inside the picture.
    func clamped(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), picture.width), y: min(max(point.y, 0), picture.height))
    }
}

/// A marker stroke while a finger drags: the ink trails the finger a little, which steadies a shaky hand.
struct MarkerStroke {
    private(set) var points: [CGPoint]?
    let start: CGPoint

    init(start: CGPoint) { self.start = start }

    var isDrawing: Bool { points != nil }

    /// The finger at `location`: nothing draws before it travels 3 points from where it began.
    mutating func move(to location: CGPoint, _ layout: ImageMarksLayout) {
        guard points != nil || hypot(location.x - start.x, location.y - start.y) >= 3 else { return }
        let raw = layout.clamped(location)
        let last = points?.last ?? start
        let point = CGPoint(x: last.x + (raw.x - last.x) * 0.5, y: last.y + (raw.y - last.y) * 0.5)
        guard hypot(point.x - last.x, point.y - last.y) >= 1 else { return }
        points = (points ?? [start]) + [point]
    }

    /// The finger lifts at `location`: the ink catches up with it. A slip of the hand, too small for the nib, is no mark.
    func finished(at location: CGPoint, _ layout: ImageMarksLayout, size: MarkerSize) -> ImageMark? {
        guard var points else { return nil }
        points.append(layout.clamped(location))
        let nib = layout.nib * size.factor
        let area = layout.area(ofStroke: points, nib: nib)
        guard max(area.width, area.height) * layout.scale >= nib + 8 else { return nil }
        return ImageMark(area: area, stroke: points.map { CGPoint(x: $0.x / layout.scale, y: $0.y / layout.scale) }, nib: nib / layout.scale)
    }
}

/// The annotations on one picture, until they are sent to an agent.
@MainActor
@Observable
final class ImageMarks {
    /// The picture they were drawn on; a replaced picture starts over.
    var file: String
    var marks: [ImageMark] = [] { didSet { if kept != oldValue.filter({ !$0.text.isEmpty }) { save() } } }
    @ObservationIgnored private let key: String?
    @ObservationIgnored private let defaults: UserDefaults
    /// The marker is on: dragging over the picture draws an area.
    var marking = false
    /// The mark whose remark is open.
    var selected: UUID?
    var size = MarkerSize.medium
    /// The agent the user picked, over the recommended one.
    var agent: UUID?
    /// What the footer says for a moment after sending.
    var sent: String?
    var failure: String?
    var sending = false

    private struct Saved: Codable {
        var file: String
        var marks: [ImageMark]
    }

    /// With `image`, the annotations outlive the app: read back here, written as they change.
    /// A gallery's picture under the top one keeps its own, by its place (`slide`, from 1).
    init(file: String, image: UUID? = nil, slide: Int = 0, defaults: UserDefaults = .standard) {
        self.file = file
        self.key = image.map { Self.key($0) + (slide > 0 ? ".\(slide)" : "") }
        self.defaults = defaults
        // A picture replaced since starts over.
        if let key, let saved = defaults.data(forKey: key).flatMap({ try? JSONDecoder().decode(Saved.self, from: $0) }), saved.file == file {
            marks = saved.marks
        }
    }

    private nonisolated static func key(_ image: UUID) -> String { "imageMarks." + image.uuidString }

    /// Only marks with a remark are worth keeping; none left (sent, deleted) clears the entry.
    private func save() {
        guard let key else { return }
        defaults.set(kept.isEmpty ? nil : try? JSONEncoder().encode(Saved(file: file, marks: kept)), forKey: key)
    }

    /// The image left the board.
    nonisolated static func forget(_ image: UUID, in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: key(image))
        for slide in defaults.dictionaryRepresentation().keys where slide.hasPrefix(key(image) + ".") {
            defaults.removeObject(forKey: slide)
        }
    }

    /// Marks with a remark: the ones that count and get sent.
    var kept: [ImageMark] { marks.filter { !$0.text.isEmpty } }
    var footerOpen: Bool { !kept.isEmpty || sent != nil }

    /// Opens `id`'s remark; a mark left without one goes.
    func select(_ id: UUID?) {
        marks.removeAll { $0.text.isEmpty && $0.id != id }
        selected = id
    }

    // MARK: Who gets them

    /// The agent Send goes to unless the user picks another: one connected to the image (the one
    /// last sent to, when several), else the one last sent to, else the first on the board.
    nonisolated static func recommended(connected: [UUID], last: UUID?, all: [UUID]) -> UUID? {
        if let last, connected.contains(last) { return last }
        return connected.first ?? last.flatMap { all.contains($0) ? $0 : nil } ?? all.first
    }

    // MARK: What the agent gets

    nonisolated static func message(for marks: [ImageMark], on image: BoardMention, pixelSize: CGSize, marked file: String) -> String {
        let id = image.id.uuidString
        var text = "Annotations from the user on the image \(image.serialized): \(marks.count) \(marks.count == 1 ? "mark" : "marks") on a \(Int(pixelSize.width))×\(Int(pixelSize.height)) pixel picture.\n"
        text += "Each area is x, y, width, height in the picture's pixels, from the top left corner.\n"
        for (index, mark) in marks.enumerated() {
            let area = mark.area.integral
            let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
            text += "\n\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
        }
        text += "\nSee the picture with the numbered marks drawn on it: image_read with image \"\(id)\" and marks \"\(file)\".\n"
        text += "See it without marks: image_read with image \"\(id)\"."
        return text
    }

    /// One picture of a gallery with marks to send: its place from 1, the marks and their marked copy.
    struct Slide {
        var number: Int
        var marks: [ImageMark]
        var pixelSize: CGSize
        var marked: String
    }

    /// The annotations on pictures an agent sent in a chat, answering it there (as the Mac writes it); the marked
    /// copies go with the message as its files, in the order of `slides`.
    nonisolated static func chatMessage(for slides: [Slide], pictures: Int) -> String {
        let count = slides.reduce(0) { $0 + $1.marks.count }
        var text = "Annotations on the \(pictures == 1 ? "picture" : "pictures") you sent: \(count) \(count == 1 ? "mark" : "marks")"
        text += pictures == 1 ? ".\n" : " on \(slides.count) of the \(pictures) pictures.\n"
        text += "Each area is x, y, width, height in the picture's pixels, from the top left corner. "
        text += "The attached files are the marked pictures, with the numbered marks drawn on them, in this order.\n"
        for slide in slides {
            text += "\n" + (pictures == 1 ? "" : "Picture \(slide.number), ") + "\(Int(slide.pixelSize.width))×\(Int(slide.pixelSize.height)) pixels:\n"
            for (index, mark) in slide.marks.enumerated() {
                let area = mark.area.integral
                let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
                text += "\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
            }
        }
        return text
    }

    /// The annotations on several pictures of a gallery of `pictures`, in one message (as the Mac writes it).
    nonisolated static func message(for slides: [Slide], on image: BoardMention, pictures: Int) -> String {
        let id = image.id.uuidString
        let count = slides.reduce(0) { $0 + $1.marks.count }
        var text = "Annotations from the user on the gallery \(image.serialized): \(count) \(count == 1 ? "mark" : "marks") on \(slides.count) of its \(pictures) pictures.\n"
        text += "Each area is x, y, width, height in that picture's pixels, from the top left corner.\n"
        for slide in slides {
            text += "\nPicture \(slide.number), \(Int(slide.pixelSize.width))×\(Int(slide.pixelSize.height)) pixels:\n"
            for (index, mark) in slide.marks.enumerated() {
                let area = mark.area.integral
                let remark = mark.text.replacingOccurrences(of: "\n", with: "\n   ")
                text += "\(index + 1). Area \(Int(area.minX)), \(Int(area.minY)), \(Int(area.width)), \(Int(area.height))\n   \(remark)\n"
            }
            text += "With its numbered marks drawn on it: image_read with image \"\(id)\" and marks \"\(slide.marked)\".\n"
        }
        text += "\nSee a picture without marks: image_read with image \"\(id)\" and its number as picture."
        return text
    }

    /// `image` (the picture, maybe decoded smaller than `pixelSize`) with the numbered areas drawn on it, as PNG.
    nonisolated static func render(_ image: CGImage, marks: [ImageMark], pixelSize: CGSize) -> Data? {
        let width = image.width, height = image.height
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        // sRGB, 8 bits, as the Mac's copy: not a wide-gamut PNG several times the size.
        format.preferredRange = .standard
        let scale = CGFloat(width) / max(pixelSize.width, 1)
        // Numbers stay readable on a picture of any size.
        let unit = max(CGFloat(max(width, height)) / 90, 10)
        let accent = UIColor(Theme.accent)
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { renderer in
            let context = renderer.cgContext
            UIImage(cgImage: image).draw(in: CGRect(x: 0, y: 0, width: width, height: height))
            for (index, mark) in marks.enumerated() {
                let area = CGRect(x: mark.area.minX * scale, y: mark.area.minY * scale, width: mark.area.width * scale, height: mark.area.height * scale)
                context.setFillColor(accent.withAlphaComponent(0.22).cgColor)
                context.fill(area)
                context.setStrokeColor(accent.cgColor)
                context.setLineWidth(max(2, unit / 5))
                context.stroke(area)
                let label = NSAttributedString(string: "\(index + 1)", attributes: [.font: UIFont.boldSystemFont(ofSize: unit * 1.5), .foregroundColor: UIColor.white])
                let size = label.size()
                // The tab hangs below the area, or sits inside it at the picture's bottom edge.
                let tabHeight = size.height + unit * 0.4
                let tab = CGRect(x: area.minX, y: min(CGFloat(height) - tabHeight, area.maxY), width: size.width + unit, height: tabHeight)
                context.setFillColor(accent.cgColor)
                context.fill(tab)
                label.draw(at: CGPoint(x: tab.minX + unit / 2, y: tab.minY + unit * 0.2))
            }
        }
    }

    /// The largest marked copy sent to a host.
    nonisolated static let maximumBytes = 32 * 1024 * 1024

    /// A name `fileName(for:)` could have made: nothing else is ever written to the host.
    nonisolated static func isMarkedName(_ file: String) -> Bool {
        file.range(of: "^[0-9a-f]{64}\\.png\\z", options: .regularExpression) != nil
    }

    /// Where the marked copy goes in the host's pictures folder: named by its content, as the core names a stored picture.
    nonisolated static func fileName(for png: Data) -> String {
        SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined() + ".png"
    }
}
