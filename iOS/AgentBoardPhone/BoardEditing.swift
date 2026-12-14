import Connections
import SwiftUI

/// The board element held and let go of in place: what the Mac's right click and close button
/// offer for it. Agents get Rename and Orchestrator (not runners, as on the Mac); post-its and
/// pictures get Rename and Delete (the Mac's close button); every one can start a line.
struct ItemActions: View {
    struct Item: Identifiable { let id: UUID }
    enum Choice { case rename, connect, delete }

    let link: HostLink
    let id: UUID
    let chose: (Choice) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let card = link.cards.first { $0.id == id }
        VStack(alignment: .leading, spacing: 10) {
            Text(link.elementName(id)).font(Theme.Font.title).foregroundStyle(Theme.ink).lineLimit(1)
                .padding(.bottom, 4)
            // Only what the core takes a change for: a card, a picture, a file tree or a chat. A post-it
            // has no title: it is named after its text.
            if card.map({ $0.runner == nil }) ?? (link.isEditable(id) && !link.postIts.contains { $0.id == id }) {
                action("Rename", "Changes its title and the name agents address it by.") { pick(.rename) }
            }
            if let card, card.runner == nil {
                let on = card.orchestrates == true
                action("Orchestrator", "Agents connected to it report their finished turns to it instead of to Needs you.", on: on) {
                    link.setOrchestrator(card.id, !on)
                }
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            action("Connect", "Draws a line to another element: tap it next.") { pick(.connect) }
            if link.isEditable(id) {
                action("Delete", "Takes it off the board.") { pick(.delete) }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .presentationDetents([.medium])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(Theme.Radius.dialog)
    }

    private func pick(_ choice: Choice) {
        chose(choice)
        dismiss()
    }

    /// A full-width button with what it does under its name; a toggle's fill is its state.
    private func action(_ title: String, _ detail: String, on: Bool = false, _ run: @escaping () -> Void) -> some View {
        Button { withAnimation(.snappy) { run() } } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(Theme.Font.caption).opacity(0.85)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SolidButton(fill: on ? Theme.accent : Theme.surfaceDeep, text: on ? Theme.onAccent : Theme.ink))
    }
}

extension HostLink {
    /// A post-it, a picture, a file tree or a chat: what can be renamed and deleted from the phone.
    func isEditable(_ id: UUID) -> Bool {
        postIts.contains { $0.id == id } || media.contains { $0.id == id } || fileTrees.contains { $0.id == id } || chats.contains { $0.id == id }
    }

    /// What the user calls a board element, for prompts about it.
    func elementName(_ id: UUID) -> String {
        cards.first { $0.id == id }?.name ?? postIts.first { $0.id == id }?.name ?? media.first { $0.id == id }?.name
            ?? elements.first { $0.id == id }?.name ?? ""
    }
}

extension View {
    /// The accent ring of a held or chosen element, as a focused card on the Mac.
    func focusRing(_ on: Bool) -> some View {
        overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(Theme.accent.opacity(on ? 1 : 0), lineWidth: 2)
                .animation(.spring, value: on)
        }
    }
}

/// Messages travelling along lines, by line ends, while their pulse plays.
@MainActor @Observable final class LinePulses {
    struct Pulse: Identifiable { let id: UUID; let from: UUID; let to: UUID }

    static let shared = LinePulses()
    private(set) var live: [Pulse] = []

    /// One service frame from a core: true when it was a message, which then pulses on its line.
    @discardableResult func heard(_ data: Data) -> Bool {
        guard let message = BoardHeard.message(data) else { return false }
        live.append(Pulse(id: message.id, from: message.from, to: message.to))
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(PulseTrail.settle + 0.1))
            self?.live.removeAll { $0.id == message.id }
        }
        return true
    }
}

/// The Mac's message pulse (`LinkLayer.pulse`): a bright stretch of line shoots from sender to
/// recipient and drains into the far end. Head and tail are springs, the tail softer so it trails.
struct PulseTrail: View {
    /// From sender to recipient, in board points.
    let points: [CGPoint]
    @State private var sent = false

    private struct Ends { var tail: CGFloat = 0; var head: CGFloat = 0 }
    private static let head = Spring(mass: 1, stiffness: 40, damping: 12.6)
    private static let tail = Spring(mass: 1, stiffness: 18, damping: 8.5)
    static var settle: Double { max(head.settlingDuration, tail.settlingDuration) }

    var body: some View {
        KeyframeAnimator(initialValue: Ends(), trigger: sent) { ends in
            Path { $0.addLines(points) }
                .trim(from: ends.tail, to: ends.head)
                .stroke(Theme.accent, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                .opacity(sent ? 1 : 0)
        } keyframes: { _ in
            KeyframeTrack(\.head) { SpringKeyframe(1, duration: Self.settle, spring: Self.head) }
            KeyframeTrack(\.tail) { SpringKeyframe(1, duration: Self.settle, spring: Self.tail) }
        }
        .allowsHitTesting(false)
        .onAppear { sent = true }
    }
}
