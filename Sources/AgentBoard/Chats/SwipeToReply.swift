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
    /// Dragging the view to the right calls `reply`: two fingers on the trackpad anywhere over it,
    /// or the mouse from where there is no text (there a drag selects it). Nil: it doesn't move.
    func swipeToReply(_ reply: (() -> Void)?) -> some View { modifier(SwipeToReply(reply: reply)) }
}

private struct SwipeToReply: ViewModifier {
    let reply: (() -> Void)?
    @State private var swipe = ReplySwipe()
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .offset(x: swipe.offset)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 10).onChanged { drag in
                var moved = ReplySwipe()
                moved.move(by: drag.translation)
                update(moved)
            }.onEnded { _ in finish() }, isEnabled: reply != nil)
            .onHover { inside in if inside { watch() } else { unwatch() } }
            .onDisappear { unwatch() }
    }

    private func update(_ moved: ReplySwipe) {
        if moved.answers && !swipe.answers { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        swipe = moved
    }

    private func finish() {
        if swipe.answers { reply?() }
        withAnimation(.snappy) { swipe = ReplySwipe() }
    }

    /// SwiftUI has no two-finger drag on the Mac: the scroll events are read while the pointer is
    /// over the message, and those of a swipe go no further, or they would pan the board.
    private func watch() {
        guard reply != nil, monitor == nil else { return }
        // The swipe's own scrolling goes on after the fingers lift.
        var swallowing = false
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            if !event.momentumPhase.isEmpty { return swallowing ? nil : event }
            if event.phase.contains(.began) {
                swallowing = false
                swipe = ReplySwipe()
            }
            guard !event.phase.isEmpty, !event.modifierFlags.contains(.command) else { return event }
            if event.phase.contains(.cancelled) {
                withAnimation(.snappy) { swipe = ReplySwipe() }
                return swallowing ? nil : event
            }
            if event.phase.contains(.ended) {
                finish()
                return swallowing ? nil : event
            }
            var moved = swipe
            moved.move(by: CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY))
            update(moved)
            swallowing = moved.claimed == true
            return swallowing ? nil : event
        }
    }

    private func unwatch() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if swipe != ReplySwipe() { withAnimation(.snappy) { swipe = ReplySwipe() } }
    }
}
