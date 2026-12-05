import SwiftUI

/// The first thing on screen: the blob hops in on the window's own color (the launch screen's),
/// then the app rises from under it.
struct SplashView: View {
    @Binding var done: Bool
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Theme.window.ignoresSafeArea()
            SkyBlob()
                .scaleEffect(shown ? 1 : 0.6)
                .opacity(shown ? 1 : 0)
        }
        .task {
            withAnimation(.bouncy(duration: 0.6)) { shown = true }
            try? await Task.sleep(nanoseconds: reduceMotion ? 300_000_000 : 1_300_000_000)
            withAnimation(.smooth(duration: 0.5)) { done = true }
        }
        .accessibilityHidden(true)
    }
}

/// The top of an organization's page: a greeting, what its agents are doing, and the agents
/// waiting for you, each a tap from its board.
struct HomeHeader: View {
    let group: OrganizationGroup
    let hosts: Hosts

    private var greeting: String {
        switch Calendar.current.component(.hour, from: Date()) {
        case 5..<12: "Good morning"
        case 12..<18: "Good afternoon"
        default: "Good evening"
        }
    }

    /// Every agent card in the organization's worktrees, with its worktree and host link.
    private var agents: [(card: Card, worktree: Worktree, link: HostLink)] {
        let worktrees = group.projects.flatMap(\.worktrees) + group.workspaces
        return hosts.links.values.filter { $0.phase == .connected }.flatMap { link in
            let here = link.host.id.lowercased()
            let mine = Dictionary(worktrees.filter { $0.host == here }.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            return link.cards.compactMap { card in
                card.runner == nil ? mine[card.worktree].map { (card, $0, link) } : nil
            }
        }
    }

    var body: some View {
        let agents = agents
        let waiting = agents.filter { item in item.link.needsYou.contains { $0.card.id == item.card.id } }
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(greeting).font(Theme.Font.headline).tracking(Theme.Font.headlineTracking).foregroundStyle(Theme.ink)
                Text(summary(agents: agents.count, waiting: waiting.count))
                    .font(Theme.Font.body).foregroundStyle(waiting.isEmpty ? Theme.inkMuted : Theme.you)
                    .contentTransition(.numericText())
            }
            if !waiting.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(waiting, id: \.card.id) { item in
                            NavigationLink(value: item.worktree) { waitingCard(item.card, item.worktree) }.buttonStyle(.plain)
                        }
                    }
                }
                .scrollClipDisabled()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(.smooth, value: waiting.count)
    }

    private func summary(agents: Int, waiting: Int) -> String {
        if agents == 0 { return "No agents running here yet." }
        let running = agents == 1 ? "1 agent" : "\(agents) agents"
        return waiting == 0 ? "\(running), none waiting for you." : "\(running) · \(waiting) waiting for you."
    }

    private func waitingCard(_ card: Card, _ worktree: Worktree) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                AgentIcon(providerID: card.providerID).frame(width: 18, height: 18)
                    .padding(6).background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                Spacer(minLength: 0)
                Image(systemName: "hand.raised.fill").font(Theme.Font.label).foregroundStyle(Theme.onYou)
            }
            Text(card.name).font(Theme.Font.title).foregroundStyle(Theme.onYou).lineLimit(1)
            Text(worktree.place).font(Theme.Font.caption).foregroundStyle(Theme.onYou.opacity(0.8)).lineLimit(1)
        }
        .padding(14)
        .frame(width: 190, alignment: .leading)
        .background(Theme.you, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens its board.")
    }
}
