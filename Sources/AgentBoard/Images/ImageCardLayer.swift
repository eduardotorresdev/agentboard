import AppKit
import ImageIO
import Orchestration
import QuartzCore

/// Where things sit in an image card, in its own coordinates.
struct ImageCardLayout {
    let title: CGRect
    let close: CGRect
    let picture: CGRect

    init(size: CGSize) {
        let height = ImageRecord.titleHeight
        close = CGRect(x: size.width - CardMetrics.inset - CardMetrics.closeSize + 4, y: (height - CardMetrics.closeSize) / 2,
                       width: CardMetrics.closeSize, height: CardMetrics.closeSize)
        title = CGRect(x: CardFrame.titleX, y: height / 2 - 10, width: max(0, close.minX - CardFrame.titleX - 8), height: 20)
        picture = CGRect(x: 0, y: height, width: size.width, height: max(0, size.height - height))
    }
}

/// One image card: a title bar with its name and close control, the picture below it.
final class ImageCardLayer: CALayer {
    private let bar = CardTitleBar()
    private var focused = false
    private let closeHover = CALayer()
    private let closeGlyph = CATextLayer()
    private let picture = CALayer()
    private let handles: [CALayer] = (0..<4).map { _ in CALayer() }
    private var handlesVisible = false
    private var hoveredHandle: Int?
    private var shownFile: String?
    /// The annotations' footer hangs under the picture, which then ends square.
    var footed = false
    /// Turns over the picture while it is on its way to the host.
    private var spinner: CAShapeLayer?
    /// The player, for a video card.
    private(set) var video: VideoPlayback?

    override init() {
        super.init()
        picture.contentsGravity = .resize
        picture.masksToBounds = true
        picture.cornerRadius = CardMetrics.radius
        picture.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        picture.backgroundColor = BoardPalette.rgb(BoardPalette.ink, 0.05)
        [bar, closeHover, closeGlyph, picture].forEach(addSublayer)
        CardFrame.reveal([closeGlyph], visible: false)
        for handle in handles {
            handle.bounds = CGRect(x: 0, y: 0, width: CardMetrics.handleSize, height: CardMetrics.handleSize)
            handle.cornerRadius = CardMetrics.handleSize / 2
            handle.backgroundColor = BoardPalette.rgb(BoardPalette.accent)
            handle.borderColor = BoardPalette.card
            handle.borderWidth = 2
            handle.isHidden = true
            handle.zPosition = 10
            addSublayer(handle)
        }
    }

    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// A skeleton while the file is sent: the picture dimmed, a quarter ring turning over it.
    private func showSending(_ sending: Bool, in area: CGRect) {
        picture.opacity = sending ? 0.35 : 1
        guard sending else {
            spinner?.removeFromSuperlayer()
            spinner = nil
            return
        }
        let ring = spinner ?? {
            let ring = CAShapeLayer()
            let side: CGFloat = 22
            ring.bounds = CGRect(x: 0, y: 0, width: side, height: side)
            ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 1.5, dy: 1.5), transform: nil)
            ring.fillColor = nil
            ring.strokeColor = BoardPalette.rgb(BoardPalette.accent)
            ring.lineWidth = 3
            ring.lineCap = .round
            ring.strokeEnd = 0.28
            ring.zPosition = 5
            // Spring-driven turns, one after another: never a timing curve.
            let turn = CASpringAnimation(keyPath: "transform.rotation.z")
            turn.fromValue = 0
            turn.toValue = Double.pi * 2
            turn.damping = 14
            turn.stiffness = 60
            turn.duration = turn.settlingDuration
            turn.repeatCount = .infinity
            ring.add(turn, forKey: "turn")
            addSublayer(ring)
            spinner = ring
            return ring
        }()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.position = CGPoint(x: area.midX, y: area.midY)
        CATransaction.commit()
    }

    /// The picture as last loaded, for copying.
    var image: CGImage? { picture.contents.map { $0 as! CGImage } }

    @MainActor func update(frame: CGRect, record: ImageRecord, dataFolder: URL, focused: Bool, closeHovered: Bool, renaming: Bool, scale: CGFloat, visible: Bool = true, note: String? = nil, sending: Bool = false) {
        self.frame = frame
        let layout = ImageCardLayout(size: frame.size)
        self.focused = focused
        CardFrame.style(self, focused: focused)
        // While renaming, a field covers the name.
        bar.update(size: bounds.size, height: ImageRecord.titleHeight, icon: .symbol(record.isVideo ? "film" : "photo", color: Theme.Hex.inkMuted), status: nil, title: renaming ? "" : record.name,
                   // Why a picture kept on another host isn't showing yet, or can't.
                   detail: note, focused: focused, reserve: bounds.width - layout.title.maxX, scale: scale)
        CardFrame.closeButton(closeHover, closeGlyph, in: layout.close, hovered: closeHovered, scale: scale)
        picture.frame = layout.picture
        picture.maskedCorners = footed ? [] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        showSending(sending, in: layout.picture)

        // A clip still on its way from a host (it has a note) shows its blur and first frame
        // as a picture until it is here.
        let arriving = record.isVideo && note != nil && !FileManager.default.fileExists(atPath: ImageFiles.url(of: record.file, in: dataFolder).path)
        if !record.isVideo || arriving, let video {
            // No longer a video: the player goes, the picture shows.
            video.invalidate()
            video.layer.removeFromSuperlayer()
            self.video = nil
        }
        if record.isVideo, !arriving {
            if shownFile != nil {
                shownFile = nil
                picture.contents = nil
            }
            let video = video ?? {
                let made = VideoPlayback()
                addSublayer(made.layer)
                self.video = made
                return made
            }()
            video.update(picture: layout.picture, record: record, dataFolder: dataFolder, visible: visible, scale: scale)
            return
        }
        if shownFile != record.file {
            // The old picture is gone with its file.
            if let old = shownFile { Self.cache[old] = nil }
            shownFile = record.file
            let file = record.file
            // Still on its way from a host: its blur shows until a preview or the picture is here.
            if let hash = Self.blurHashes[file], let blur = BlurHash.decode(hash) {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                picture.contents = blur
                CATransaction.commit()
            }
            Self.load(file, in: dataFolder) { [weak self] image, final in
                guard let self, self.shownFile == file, image != nil || self.picture.contents == nil else { return }
                if let image, final { Self.cache[file] = image }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.picture.contents = image
                CATransaction.commit()
            }
        }
    }

    // MARK: Loading

    /// Its card is gone: the picture leaves the cache.
    @MainActor func forget() {
        video?.invalidate()
        if let shownFile { Self.cache[shownFile] = nil }
        shownFile = nil
    }

    /// Loaded pictures by file name, only of cards that show them; a replaced picture has a new one.
    @MainActor static var cache: [String: CGImage] = [:]

    /// BlurHashes of pictures on their way from a host, by file (`BoardEvent.image`).
    @MainActor static var blurHashes: [String: String] = [:]

    /// The picture, decoded off the main thread at most 2048 px on its longer side; its preview
    /// while only that is here (`final` false), which isn't cached.
    @MainActor private static func load(_ file: String, in dataFolder: URL, done: @escaping @MainActor (CGImage?, Bool) -> Void) {
        if let image = cache[file] { return done(image, true) }
        let whole = ImageFiles.url(of: file, in: dataFolder)
        let final = FileManager.default.fileExists(atPath: whole.path)
        let url = final ? whole : ImageFiles.previewURL(of: file, in: dataFolder)
        DispatchQueue.global(qos: .userInitiated).async {
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: 2048]
            let image = CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options as CFDictionary) }
            let loaded = image
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    done(loaded, final)
                }
            }
        }
    }

    // MARK: Handles, appearing

    func updateHandles(visible: Bool, hovered: Int?, linkTarget: Bool) {
        for (handle, point) in zip(handles, CardMetrics.handles(of: bounds)) { handle.position = point }
        if visible != handlesVisible {
            handlesVisible = visible
            for handle in handles {
                handle.isHidden = !visible
                if visible { handle.add(Self.spring("opacity", from: 0, to: 1, stiffness: 300, damping: 26), forKey: "appear") }
            }
        }
        if hovered != hoveredHandle {
            for (index, handle) in handles.enumerated() where index == hovered || index == hoveredHandle {
                let grow = index == hovered
                let scale: CGFloat = grow ? 1.4 : 1
                handle.add(Self.spring("transform.scale", from: handle.presentation()?.value(forKeyPath: "transform.scale") ?? (grow ? 1 : 1.4),
                                       to: scale, stiffness: 400, damping: 22), forKey: "scale")
                handle.transform = CATransform3DMakeScale(scale, scale, 1)
            }
            hoveredHandle = hovered
        }
        // A line's target lights up with the highlighted ring, like focus.
        CardFrame.style(self, focused: focused || linkTarget)
        CardFrame.reveal([closeGlyph], visible: visible || focused)
    }

    func animateAppearance() {
        add(Self.spring("opacity", from: 0, to: 1, stiffness: 240, damping: 24), forKey: "appear-fade")
        add(Self.spring("transform.translation.y", from: 14, to: 0, stiffness: 240, damping: 24), forKey: "appear-rise")
    }

    private static func spring(_ keyPath: String, from: Any?, to: Any, stiffness: CGFloat, damping: CGFloat) -> CASpringAnimation {
        let spring = CASpringAnimation(keyPath: keyPath)
        spring.fromValue = from
        spring.toValue = to
        spring.stiffness = stiffness
        spring.damping = damping
        spring.duration = spring.settlingDuration
        return spring
    }
}
