import SwiftUI

/// One thing search can find in the organization on screen: an agent waiting on the developer, a
/// card, or a worktree, as the Mac's palette (Sources/AgentBoard/Search) lists them.
struct SearchEntry: Identifiable, Hashable {
    /// The groups, in the order they show.
    enum Group: Int, CaseIterable, Comparable {
        case queue, cards, worktrees
        static func < (a: Group, b: Group) -> Bool { a.rawValue < b.rawValue }
        var title: String { ["NEEDS YOU", "CARDS", "WORKTREES"][rawValue] }
    }

    let id: String
    let group: Group
    let title: String
    let detail: String
    /// Where opening it goes: its worktree's board.
    let worktree: Worktree
    var symbol = "square"
    /// An agent's provider, for its icon.
    var provider: String?

    /// Everything findable in `group`'s worktrees, from the boards of the connected hosts.
    @MainActor static func all(in group: OrganizationGroup, hosts: Hosts) -> [SearchEntry] {
        let worktrees = group.projects.flatMap(\.worktrees) + group.workspaces
        var entries: [SearchEntry] = []
        for worktree in worktrees {
            entries.append(SearchEntry(id: "w" + worktree.id, group: .worktrees, title: worktree.title,
                                       detail: worktree.project.isEmpty ? "Workspace" : worktree.project,
                                       worktree: worktree, symbol: worktree.isLoose ? LooseWorkspace.symbol : "arrow.triangle.branch"))
        }
        let kinds = ["browser": ("Browser", "globe"), "simulator": ("Simulator", "iphone"),
                     "filetree": ("File tree", "folder"), "chat": ("Chat", "bubble.left.and.bubble.right")]
        for link in hosts.links.values where link.phase == .connected {
            let here = link.host.id.lowercased()
            let mine = Dictionary(worktrees.filter { $0.host == here }.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            let waiting = Set(link.attention.map(\.id))
            for card in link.cards {
                guard let worktree = mine[card.worktree] else { continue }
                let kind = card.runner == nil ? "Agent" : "Runner"
                if waiting.contains(card.id) {
                    entries.append(SearchEntry(id: "q" + card.id.uuidString, group: .queue, title: card.name,
                                               detail: "Waiting for you · \(worktree.place)", worktree: worktree,
                                               symbol: "hand.raised.fill", provider: card.providerID))
                }
                entries.append(SearchEntry(id: "c" + card.id.uuidString, group: .cards, title: card.name,
                                           detail: "\(kind) · \(worktree.place)", worktree: worktree,
                                           symbol: card.runner == nil ? "sparkles" : "terminal",
                                           provider: card.runner == nil ? card.providerID : nil))
            }
            for note in link.postIts {
                guard let worktree = mine[note.worktree] else { continue }
                entries.append(SearchEntry(id: "p" + note.id.uuidString, group: .cards, title: note.name,
                                           detail: "Post-it · \(worktree.place)", worktree: worktree, symbol: "note.text"))
            }
            for item in link.media {
                guard let worktree = mine[item.worktree] else { continue }
                entries.append(SearchEntry(id: "m" + item.id.uuidString, group: .cards, title: item.name,
                                           detail: "\(item.isVideo ? "Video" : "Image") · \(worktree.place)", worktree: worktree,
                                           symbol: item.isVideo ? "film" : "photo"))
            }
            for element in link.elements {
                guard let worktree = mine[element.worktree], let (kind, symbol) = kinds[element.kind] else { continue }
                entries.append(SearchEntry(id: "e" + element.id.uuidString, group: .cards, title: element.name,
                                           detail: "\(kind) · \(worktree.place)", worktree: worktree, symbol: symbol))
            }
        }
        return entries
    }
}

/// Case- and diacritic-insensitive substring search over an entry's title and detail, ranked as
/// the Mac's `SearchIndex`: at the start of the title, at the start of a word in it, inside it,
/// then in the detail.
enum SearchIndex {
    static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
    /// shortcut: a fixed cap per group keeps the list short; upgrade to paging if users miss results.
    static let perGroup = 8

    /// Lower is better; nil when the entry doesn't match.
    static func rank(_ entry: SearchEntry, _ query: String) -> Int? {
        let query = query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return 0 }
        if let range = entry.title.range(of: query, options: options) {
            if range.lowerBound == entry.title.startIndex { return 0 }
            let before = entry.title[entry.title.index(before: range.lowerBound)]
            return before.isLetter || before.isNumber ? 2 : 1
        }
        return entry.detail.range(of: query, options: options) == nil ? nil : 3
    }

    /// The entries that match `query`, grouped in order, best first in each group.
    static func results(_ entries: [SearchEntry], query: String) -> [SearchEntry] {
        let ranked = entries.enumerated().compactMap { index, entry -> (SearchEntry, Int, Int)? in
            guard let rank = rank(entry, query) else { return nil }
            return (entry, rank, index)
        }
        .sorted { ($0.0.group, $0.1, $0.2) < ($1.0.group, $1.1, $1.2) }
        return Dictionary(grouping: ranked.map(\.0), by: \.group)
            .sorted { $0.key < $1.key }
            .flatMap { $0.value.prefix(perGroup) }
    }
}

/// What search found, by group; a row opens its worktree's board.
struct SearchResults: View {
    let results: [SearchEntry]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if results.isEmpty {
                    Text("Nothing matches.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                }
                ForEach(Array(results.enumerated()), id: \.element.id) { index, entry in
                    if index == 0 || results[index - 1].group != entry.group {
                        Text(entry.group.title).font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking)
                            .foregroundStyle(Theme.inkMuted).padding(.top, index == 0 ? 0 : 12)
                    }
                    NavigationLink(value: entry.worktree) { row(entry) }.buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .background(Theme.canvas)
    }

    private func row(_ entry: SearchEntry) -> some View {
        HStack(spacing: 12) {
            Group {
                if let provider = entry.provider { AgentIcon(providerID: provider).frame(width: 18, height: 18) }
                else { Image(systemName: entry.symbol).font(Theme.Font.label).foregroundStyle(entry.group == .queue ? Theme.onYou : Theme.ink) }
            }
            .frame(width: 34, height: 34)
            .background(entry.group == .queue ? Theme.you : Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(Theme.Font.body).foregroundStyle(Theme.ink).lineLimit(1)
                Text(entry.detail).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .contentShape(Rectangle())
    }
}
