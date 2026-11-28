import AgentRuntime
import Metal
import QuartzCore
import SwiftUI
import TerminalCore
import TerminalRenderer
import UIKit

/// A card's terminal drawn with the Mac's Metal renderer (TerminalRenderer), at the session's own
/// columns and rows, scaled to fit. It redraws only when the session changes and only while
/// `live`; `zoom` is how much larger than 1:1 it shows, so its glyphs are rasterized for that
/// size (the canvas passes it when a pinch ends, never per frame). With `scrolls`, a vertical
/// drag scrolls the scrollback, or sends wheel reports to a program that tracks the mouse.
/// With `fits`, the session is resized to what the view holds at 1:1 (the full-screen page),
/// and handed back to the size it had once the view goes.
struct MetalTerminal: UIViewRepresentable {
    let session: AgentSession
    var live = true
    var zoom: CGFloat = 1
    var showsCursor = false
    var scrolls = false
    var fits = false

    func makeUIView(context: Context) -> MetalTerminalView { MetalTerminalView() }

    func updateUIView(_ view: MetalTerminalView, context: Context) {
        view.configure(session: session, live: live, zoom: zoom, showsCursor: showsCursor, scrolls: scrolls, fits: fits)
    }

    static func dismantleUIView(_ view: MetalTerminalView, coordinator: ()) {
        view.configure(session: nil, live: false, zoom: 1, showsCursor: false, scrolls: false)
    }
}

final class MetalTerminalView: UIView, UIGestureRecognizerDelegate {
    /// One device and pipeline for every terminal; glyph atlases per pixel size.
    private static let presenter = MTLCreateSystemDefaultDevice().flatMap { TerminalPresenter(device: $0) }
    private static var atlases: [Int: GlyphCache] = [:]
    static let fontSize: CGFloat = 12
    private let theme = TerminalTheme.dark
    private let metal = CAMetalLayer()
    /// The terminal's fitted frame: a scrolled view draws one row more than fits and slides inside it.
    private let clip = CALayer()
    private let cursor = CALayer()
    private(set) var session: AgentSession?
    private var layerState: TerminalLayer?
    private(set) var live = false
    /// How many of the session's changes reached this view (a test reads it).
    private(set) var changes = 0
    /// Every view showing a session: the canvas card and the full-screen page share one, and a
    /// session has a single `onChange`, so it goes to all of them, not to whichever came last.
    private static var viewers: [ObjectIdentifier: NSHashTable<MetalTerminalView>] = [:]
    private var zoom: CGFloat = 1
    private var showsCursor = false
    private var fits = false
    /// The size the core had the session at before this view fitted it: given back when it stops.
    private var handBack: (cols: Int, rows: Int)?
    // Scrolling: the position over the scrollback, or a drag sending wheel reports instead.
    private(set) var scroll = TerminalScroll()
    private var wheel: TerminalScroll?
    private var wheelSent = 0
    private var wheelCell = (column: 0, row: 0)
    /// Scrollback lines last seen, so output arriving while scrolled back keeps the same lines in view.
    private var history = 0
    /// The history shown while scrolled back, one row taller than the screen, and what it shows.
    private var viewport: Terminal?
    private var viewportLayer: TerminalLayer?
    private var rendered: (top: Int, changes: Int)?
    private var rowHeight: CGFloat = 0
    private var ticker: CADisplayLink?
    private lazy var pan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
        pan.delegate = self
        pan.maximumNumberOfTouches = 1
        return pan
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Theme.surfaceUI
        clipsToBounds = true
        isUserInteractionEnabled = false
        metal.device = Self.presenter?.device
        metal.pixelFormat = .bgra8Unorm
        metal.isOpaque = true
        metal.anchorPoint = .zero
        metal.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        cursor.backgroundColor = UIColor(Theme.accent).withAlphaComponent(0.55).cgColor
        cursor.isHidden = true
        metal.addSublayer(cursor)
        clip.masksToBounds = true
        clip.anchorPoint = .zero
        clip.actions = metal.actions
        clip.addSublayer(metal)
        layer.addSublayer(clip)
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(session: AgentSession?, live: Bool, zoom: CGFloat, showsCursor: Bool, scrolls: Bool = false, fits: Bool = false) {
        isUserInteractionEnabled = scrolls
        if fits != self.fits || session !== self.session {
            // Whoever showed it before (the Mac's card) gets its size back, as the last one asking wins on the core.
            if let handBack, let previous = self.session { previous.resize(cols: handBack.cols, rows: handBack.rows) }
            handBack = nil
            self.fits = fits
        }
        // SwiftUI calls this on every board update; only a real change costs a frame.
        guard session !== self.session || live != self.live || abs(zoom - self.zoom) > 0.01 || showsCursor != self.showsCursor else { return }
        let previous = self.session
        if session !== previous {
            if let previous { Self.viewers[ObjectIdentifier(previous)]?.remove(self) }
            self.session = session
            layerState = nil
            scroll = TerminalScroll()
            wheel = nil
            history = 0
            viewport = nil
            viewportLayer = nil
            rendered = nil
            stopTicking()
        }
        let rescaled = abs(zoom - self.zoom) > 0.01
        self.live = live
        self.zoom = zoom
        self.showsCursor = showsCursor
        if let previous, previous !== session { Self.watch(previous) }
        if let session {
            // Stored first: a class through `default:` is only read, never kept.
            let table = Self.viewers[ObjectIdentifier(session)] ?? .weakObjects()
            table.add(self)
            Self.viewers[ObjectIdentifier(session)] = table
            Self.watch(session)
        }
        if rescaled { layerState = nil }
        draw()
    }

    /// Observed while any view shows it live; each change redraws every one of them.
    private static func watch(_ session: AgentSession) {
        let key = ObjectIdentifier(session)
        let showing = { viewers[key]?.allObjects.filter { $0.session.map(ObjectIdentifier.init) == key && $0.live } ?? [] }
        if showing().isEmpty {
            viewers[key] = nil
            session.isObserved = false
            session.onChange = nil
        } else {
            session.isObserved = true
            session.onChange = { for view in showing() { view.changes += 1; view.draw() } }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        draw()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stopTicking() }
        draw()
    }

    // MARK: Scrolling

    /// Only vertical drags: a horizontal one stays the navigation's back swipe.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pan else { return super.gestureRecognizerShouldBegin(gesture) }
        let velocity = pan.velocity(in: self)
        return abs(velocity.y) > abs(velocity.x)
    }

    /// A touch catches a coasting scroll, as in a scroll view, and lets it settle on its row.
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        if scroll.isMoving { scroll.release(pointsPerSecond: 0, rowHeight: rowHeight) }
        if wheel?.isMoving == true { wheel?.stop() }
    }

    @objc private func panned(_ pan: UIPanGestureRecognizer) {
        guard let session, rowHeight > 0 else { return }
        switch pan.state {
        case .began:
            scroll.stop()
            if session.withTerminal({ $0.takesWheel }) {
                var wheel = TerminalScroll()
                wheel.bounds = -.infinity...(.infinity)
                self.wheel = wheel
                wheelSent = 0
                let point = pan.location(in: self)
                session.withTerminal { terminal in
                    wheelCell = (min(max(Int(point.x / max(clip.bounds.width, 1) * CGFloat(terminal.cols)), 0), terminal.cols - 1),
                                 min(max(Int(point.y / rowHeight), 0), terminal.rows - 1))
                }
            } else {
                wheel = nil
            }
        case .changed:
            let dy = pan.translation(in: self).y
            pan.setTranslation(.zero, in: self)
            if wheel != nil {
                wheel?.drag(by: dy, rowHeight: rowHeight)
                sendWheel()
            } else {
                scroll.drag(by: dy, rowHeight: rowHeight)
                draw()
            }
        case .ended, .cancelled, .failed:
            let speed = pan.state == .ended ? pan.velocity(in: self).y : 0
            if wheel != nil { wheel?.release(pointsPerSecond: speed, rowHeight: rowHeight) } else { scroll.release(pointsPerSecond: speed, rowHeight: rowHeight) }
            if scroll.isMoving || wheel?.isMoving == true { startTicking() }
        default: break
        }
    }

    /// One report per whole row the drag crossed since the last one.
    private func sendWheel() {
        guard let wheel, let session else { return }
        let whole = Int(wheel.offset.rounded(.towardZero))
        guard whole != wheelSent else { return }
        let bytes = session.withTerminal { $0.wheelReports(whole - wheelSent, column: wheelCell.column, row: wheelCell.row) }
        wheelSent = whole
        if !bytes.isEmpty { session.send(bytes) }
    }

    private func startTicking() {
        guard ticker == nil else { return }
        let ticker = CADisplayLink(target: self, selector: #selector(tick))
        ticker.add(to: .main, forMode: .common)
        self.ticker = ticker
    }

    private func stopTicking() {
        ticker?.invalidate()
        ticker = nil
    }

    @objc private func tick(_ ticker: CADisplayLink) {
        let dt = CGFloat(ticker.targetTimestamp - ticker.timestamp)
        if wheel != nil {
            wheel?.step(dt)
            sendWheel()
        }
        if scroll.isMoving {
            scroll.step(dt)
            draw()
        }
        if !scroll.isMoving, wheel?.isMoving != true { stopTicking() }
    }

    /// Pixels per point the glyphs are drawn at: the screen's, times the zoom, within reason.
    private var rasterScale: CGFloat {
        (window?.screen.scale ?? 3) * min(max(zoom, 0.25), 3)
    }

    private func glyphs() -> GlyphCache? {
        guard let presenter = Self.presenter else { return nil }
        let size = Int((Self.fontSize * rasterScale).rounded())
        if let cached = Self.atlases[size] { return cached }
        let font = UIFont.monospacedSystemFont(ofSize: CGFloat(size), weight: .regular) as CTFont
        let atlas = GlyphCache(device: presenter.device, font: font)
        Self.atlases[size] = atlas
        return atlas
    }

    /// Resizes the session to the view, once the core's snapshot said what size it had.
    private func fit(_ session: AgentSession, glyphs: GlyphCache) {
        guard let core = session.coreSize,
              let grid = TerminalGrid.fit(bounds.size, scale: rasterScale, cell: (glyphs.cellWidth, glyphs.cellHeight)) else { return }
        if handBack == nil { handBack = core }
        session.resize(cols: grid.cols, rows: grid.rows)
    }

    private func draw() {
        guard let presenter = Self.presenter, let session, window != nil, bounds.width > 0, bounds.height > 0,
              let glyphs = glyphs(), !session.isMidUpdate else { return }
        #if DEBUG
        DebugPerf.count("draw")
        #endif
        if fits { fit(session, glyphs: glyphs) }
        let state = layerState ?? TerminalLayer(device: presenter.device)
        layerState = state
        presenter.beginFrame()
        // Scrolled back, the history is drawn into a terminal one row taller, `slide` rows of it above the top.
        var shownLayer = state, slide: CGFloat = 0
        session.withTerminalForDisplay { terminal in
            let lines = terminal.isAlternateScreen ? 0 : terminal.scrollback.count
            // shortcut: once the scrollback is full, new output shifts a scrolled view by its dropped lines.
            if scroll.offset > 0 { scroll.offset += CGFloat(lines - history) }
            history = lines
            scroll.bounds = 0...CGFloat(lines)
            scroll.offset = min(max(scroll.offset, 0), CGFloat(lines))
            guard scroll.offset > 0 else {
                _ = state.update(from: terminal, theme: theme, glyphs: glyphs)
                return
            }
            let whole = Int(scroll.offset.rounded(.down)), top = lines - whole - 1
            if viewport?.cols != terminal.cols || viewport?.rows != terminal.rows + 1 {
                viewport = Terminal(cols: terminal.cols, rows: terminal.rows + 1, scrollback: 0)
                rendered = nil
            }
            guard let viewport else { return }
            if rendered.map({ $0.top != top || $0.changes != changes }) ?? true {
                terminal.render(from: top, into: viewport)
                rendered = (top, changes)
            }
            let layer = viewportLayer ?? TerminalLayer(device: presenter.device)
            viewportLayer = layer
            layer.update(from: viewport, theme: theme, glyphs: glyphs)
            shownLayer = layer
            slide = 1 - (scroll.offset - CGFloat(whole))
        }
        let scrolled = shownLayer !== state
        let screenRows = scrolled ? shownLayer.rows - 1 : state.rows
        let pixels = CGSize(width: shownLayer.cols * glyphs.cellWidth, height: screenRows * glyphs.cellHeight)
        guard pixels.width > 0, pixels.height > 0 else { return }
        // The session's own size, fitted into the card: never resizes the agent's screen.
        let fit = min(bounds.width / pixels.width, bounds.height / pixels.height)
        let size = CGSize(width: pixels.width * fit, height: pixels.height * fit)
        let cell = CGSize(width: size.width / CGFloat(max(shownLayer.cols, 1)), height: size.height / CGFloat(max(screenRows, 1)))
        rowHeight = cell.height
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        metal.drawableSize = CGSize(width: pixels.width, height: CGFloat(shownLayer.rows * glyphs.cellHeight))
        metal.contentsScale = pixels.width / max(size.width, 1)
        clip.frame = CGRect(origin: .zero, size: size)
        metal.frame = CGRect(x: 0, y: -slide * cell.height, width: size.width, height: CGFloat(shownLayer.rows) * cell.height)
        if let drawable = metal.nextDrawable() {
            presenter.render([TerminalPresenter.Target(layer: shownLayer, texture: drawable.texture, drawable: drawable)],
                             glyphs: glyphs, background: theme.clearColor)
        }
        let position = state.cursor
        let shown = !scrolled && showsCursor && position.visible && position.row < state.rows && position.column < state.cols
        cursor.isHidden = !shown
        if shown {
            let x = CGFloat(position.column) * cell.width, y = CGFloat(position.row) * cell.height
            cursor.frame = switch position.shape {
            case .block: CGRect(x: x, y: y, width: cell.width, height: cell.height)
            case .underline: CGRect(x: x, y: y + cell.height - 2, width: cell.width, height: 2)
            case .bar: CGRect(x: x, y: y, width: 2, height: cell.height)
            }
        }
        CATransaction.commit()
    }
}

extension Theme {
    static let surfaceUI = UIColor(surface)
}

#if DEBUG
/// Appends to Documents/term.txt, which `simctl get_app_container … data` reaches.
enum DebugTerm {
    /// Back to the start of the browsing stack (`-leaveAfterTyping`).
    static let leaveBoard = Notification.Name("debugLeaveBoard")
    static func log(_ line: String) {
        guard let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("term.txt") else { return }
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        handle.seekToEndOfFile()
        handle.write(Data((line + "\n").utf8))
        try? handle.close()
    }
}
#endif
