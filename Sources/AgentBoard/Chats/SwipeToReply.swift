import AppKit
import SwiftUI

/// A message dragged to the right to answer it: how far it moved, and whether letting go answers it.
/// The gesture's first points settle its axis, so scrolling the conversation never moves a message.
struct ReplySwipe: Equatable {
    static let limit: CGFloat = 80, threshold: CGFloat = 60
    private var travel = CGSize.zero
    /// The gesture moves the message; nil until its axis is settled.
    private(set) var claimed: Bool?

    var offset: CGFloat { claimed == true ? min(max(travel.width, 0), Self.limit) : 0 }
    var answers: Bool { offset >= Self.threshold }

    mutating func move(by delta: CGSize) {
        travel.width += delta.width
        travel.height += delta.height
        if claimed == nil, max(abs(travel.width), abs(travel.height)) >= 4 { claimed = travel.width > abs(travel.height) }
    }
}

extension View {
    /// Dragging the view to the right calls `reply`: two fingers on the trackpad, or the mouse. Over
    /// text the mouse also selects: a quick flick to the right answers, any other drag selects.
    /// Nil: it doesn't move.
    func swipeToReply(_ reply: (() -> Void)?) -> some View { modifier(SwipeToReply(reply: reply)) }
}

private struct SwipeToReply: ViewModifier {
    let reply: (() -> Void)?
    @State private var swipe = ReplySwipe()

    func body(content: Content) -> some View {
        content
            .offset(x: swipe.offset)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 10).onChanged { drag in
                var moved = ReplySwipe()
                moved.move(by: drag.translation)
                update(moved)
            }.onEnded { _ in finish(true) }, isEnabled: reply != nil)
            .background { if reply != nil { SwipeEvents(moved: update, ended: finish) } }
    }

    private func update(_ moved: ReplySwipe) {
        if moved.answers && !swipe.answers { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        swipe = moved
    }

    private func finish(_ lifted: Bool) {
        if lifted, swipe.answers { reply?() }
        withAnimation(.snappy) { swipe = ReplySwipe() }
    }
}

/// Reads the swipes over the message ahead of every view: SwiftUI has no two-finger drag on the
/// Mac, and its selectable text keeps each press for itself. What isn't a swipe goes on untouched.
private struct SwipeEvents: NSViewRepresentable {
    let moved: (ReplySwipe) -> Void
    /// Whether the fingers or the button went up; false when the swipe was called off.
    let ended: (Bool) -> Void

    func makeNSView(context: Context) -> SwipeEventsView { SwipeEventsView() }
    func updateNSView(_ view: SwipeEventsView, context: Context) { (view.moved, view.ended) = (moved, ended) }
}

final class SwipeEventsView: NSView {
    var moved: (ReplySwipe) -> Void = { _ in }
    var ended: (Bool) -> Void = { _ in }
    private var monitor: Any?
    private var swipe = ReplySwipe()
    /// The two-finger gesture under way began over this message.
    private var scrolling = false
    /// It moves the message: its scrolling goes no further, not even what goes on after the
    /// fingers lift, or it would pan the board.
    private var swallowing = false
    /// Where the mouse pressed, while it drags the message.
    private var pressed: CGPoint?
    /// A press, and what followed it, kept until it is known whether it drags the message.
    private var held: [NSEvent] = []
    /// When the press given back last was made: it comes around again, and isn't held twice.
    private var returned: TimeInterval?

    /// How far the mouse goes within `flick` of the press to drag the message rather than select its
    /// text: who selects aims at a letter first.
    static let reach: CGFloat = 16
    static let flick: TimeInterval = 0.08

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        giveBack()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = window == nil ? nil : NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            return takes(event) ? nil : event
        }
    }

    /// Over the message where it shows: not under the composer or another card.
    private func isOver(_ event: NSEvent) -> Bool {
        // `visibleRect` alone reaches past a view that doesn't clip: every message would take the swipe.
        guard let window, event.window === window, visibleRect.intersection(bounds).contains(convert(event.locationInWindow, from: nil)),
              let conversation = enclosingScrollView, let root = window.contentView else { return false }
        return root.hitTest(root.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow)?.isDescendant(of: conversation) == true
    }

    /// Whether the event is part of a swipe, and no one else's.
    private func takes(_ event: NSEvent) -> Bool {
        switch event.type {
        case .scrollWheel: return scrolled(event)
        case .leftMouseDown: return press(event)
        default:
            if !held.isEmpty { return follow(event) }
            guard let pressed else { return false }
            if event.type == .leftMouseUp {
                self.pressed = nil
                ended(true)
            } else {
                moved(dragged(from: pressed, to: event))
            }
            return true
        }
    }

    private func scrolled(_ event: NSEvent) -> Bool {
        if !event.momentumPhase.isEmpty { return swallowing }
        if event.phase.contains(.began) {
            (swallowing, swipe) = (false, ReplySwipe())
            scrolling = !event.modifierFlags.contains(.command) && isOver(event)
        }
        guard scrolling, !event.phase.isEmpty else { return false }
        if !event.phase.isDisjoint(with: [.ended, .cancelled]) {
            scrolling = false
            if swallowing { ended(event.phase.contains(.ended)) }
            return swallowing
        }
        swipe.move(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
        swallowing = swipe.claimed == true
        if swallowing { moved(swipe) }
        return swallowing
    }

    /// Holds the press for a moment to see where the mouse goes, then gives back what isn't a flick.
    /// Never by waiting here for the next events: a press that comes out of that no longer clicks buttons.
    private func press(_ event: NSEvent) -> Bool {
        guard event.timestamp != returned, event.clickCount == 1, event.modifierFlags.isDisjoint(with: [.shift, .command, .control, .option]),
              isOver(event) else { return false }
        held = [event]
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flick) { [weak self] in
            if self?.held.first === event { self?.giveBack() }
        }
        return true
    }

    /// What the mouse did after the held press: drags the message, or isn't for it.
    private func follow(_ event: NSEvent) -> Bool {
        held.append(event)
        guard event.type == .leftMouseDragged else { giveBack(); return true }
        let start = convert(held[0].locationInWindow, from: nil), drag = dragged(from: start, to: event)
        if drag.claimed == false {
            giveBack()
        } else if drag.offset >= Self.reach {
            held = []
            pressed = start
            moved(drag)
        }
        return true
    }

    private func giveBack() {
        guard let press = held.first else { return }
        returned = press.timestamp
        held.reversed().forEach { NSApp.postEvent($0, atStart: true) }
        held = []
    }

    private func dragged(from start: CGPoint, to event: NSEvent) -> ReplySwipe {
        let at = convert(event.locationInWindow, from: nil)
        var swipe = ReplySwipe()
        swipe.move(by: CGSize(width: at.x - start.x, height: at.y - start.y))
        return swipe
    }
}
