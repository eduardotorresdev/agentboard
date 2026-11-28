import AgentRuntime
import SwiftUI
import UIKit

/// The Mac's card states (Sources/AgentBoard/UI/CardStatus.swift), from what the phone hears:
/// the core's session statuses, the runner report, and the agents waiting for the user.
enum CardStatus: Int, Comparable, Equatable {
    case stopped, running, crashed, waiting

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// Waiting when it asked for the user while its program runs; a crash beats waiting.
    static func agent(_ status: SessionStatus?, waiting: Bool) -> Self {
        let state = from(status)
        return waiting && state == .running ? .waiting : state
    }

    /// `running` (the runner report) only counts while no status is known yet.
    static func runner(_ status: SessionStatus?, running: Bool) -> Self {
        guard status != nil else { return running ? .running : .stopped }
        return from(status)
    }

    /// Crashed when it failed to start, exited with an error code (1–127) or was killed (137);
    /// other signals count as stopped.
    static func from(_ status: SessionStatus?) -> Self {
        switch status?.state {
        case .starting, .running: return .running
        case .failed: return .crashed
        case .exited:
            let code = status?.exitCode ?? 0
            return (1 ..< 128).contains(code) || code == 137 ? .crashed : .stopped
        default: return .stopped
        }
    }

    var label: String {
        switch self {
        case .running: "Running"
        case .waiting: "Waiting for you"
        case .crashed: "Crashed"
        case .stopped: "Stopped"
        }
    }

    /// The header pill's fill and the color of its dot and words; stopped shows no pill.
    var pill: (fill: Color, ink: Color)? {
        switch self {
        case .running: (Theme.accentSoft, Theme.accentText)
        case .waiting: (Theme.you, Theme.onYou)
        case .crashed: (Theme.danger, Theme.onDanger)
        case .stopped: nil
        }
    }
}

/// The card header's state, as the Mac's `CardLayer` pill: a dot and the state's name.
struct CardStatusPill: View {
    let status: CardStatus

    var body: some View {
        if let colors = status.pill {
            HStack(spacing: 5) {
                SpringDot(color: colors.ink, status: status).frame(width: 6, height: 6)
                Text(status.label).font(.system(size: Theme.Font.captionSize, weight: .semibold)).foregroundStyle(colors.ink).lineLimit(1)
            }
            .padding(.horizontal, 8).frame(height: 20)
            .background(colors.fill, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}

/// The pill's dot: running breathes by size, waiting nudges, crashed holds still. Core
/// Animation runs the spring in the render server, as on the Mac: a SwiftUI animation that
/// never ends would redraw the board every frame.
private struct SpringDot: UIViewRepresentable {
    let color: Color
    let status: CardStatus
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context: Context) -> DotView { DotView() }

    func updateUIView(_ view: DotView, context: Context) {
        view.backgroundColor = UIColor(color)
        view.motion = reduceMotion ? nil : status
    }

    final class DotView: UIView {
        var motion: CardStatus? { didSet { if motion != oldValue { animate() } } }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override func layoutSubviews() {
            super.layoutSubviews()
            layer.cornerRadius = bounds.width / 2
        }

        // A layer loses its animations when it leaves the window, so each arrival starts it again.
        override func didMoveToWindow() {
            super.didMoveToWindow()
            animate()
        }

        private func animate() {
            layer.removeAllAnimations()
            guard window != nil, motion == .running || motion == .waiting else { return }
            let spring = CASpringAnimation(keyPath: "transform.scale")
            spring.fromValue = 1
            spring.toValue = motion == .running ? 0.65 : 1.18
            spring.stiffness = motion == .running ? 30 : 180
            spring.damping = motion == .running ? 9 : 10
            spring.duration = spring.settlingDuration
            spring.autoreverses = true
            spring.repeatCount = .infinity
            layer.add(spring, forKey: "status")
        }
    }
}
