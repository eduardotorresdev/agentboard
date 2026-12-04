import AgentRuntime
import Foundation

/// List events as deltas (docs/bus.md, "Pushed events"; protocol 12): a core sends each
/// list-shaped event in full once per connection, then only what changed, as
/// `{"delta":{"kind":…,"added":[…],"changed":[…],"removed":["id",…]}}`; a card event goes as a
/// `cards` delta. A board turns them back into the events it knew, so its stores stay as they
/// are. One per connection and side; works on the JSON, so the same code serves every kind.
public final class BoardDeltas: @unchecked Sendable {
    /// The list events, whose items all carry an `id`.
    static let lists: Set<String> = ["connections", "attention", "decisions", "imageGroups", "elements"]
    static let cards = ["cardAdded": "added", "cardUpdated": "changed", "cardRemoved": "removed"]

    /// Per kind, the last list sent (core) or applied (board), in order.
    private var lists: [String: [(id: String, item: Any)]] = [:]

    public init() {}

    /// Core side: what to send a board instead of `event`; nil when nothing changed.
    public func outgoing(_ event: Data) -> Data? {
        guard let (kind, value) = Self.parse(event) else { return event }
        if let part = Self.cards[kind] {
            let item = (value as? [String: Any])?["_0"] ?? NSNull()
            return Self.delta("cards", added: part == "added" ? [item] : [], changed: part == "changed" ? [item] : [],
                              removed: part == "removed" ? [item] : [])
        }
        guard Self.lists.contains(kind), let new = Self.items(value) else { return event }
        defer { lists[kind] = new }
        guard let old = lists[kind] else { return event }
        let newIDs = Set(new.map(\.id)), oldIDs = Set(old.map(\.id))
        let kept = new.filter { oldIDs.contains($0.id) }
        // A delta can't say the order changed: then the whole list again.
        guard old.filter({ newIDs.contains($0.id) }).map(\.id) == kept.map(\.id), new.prefix(kept.count).map(\.id) == kept.map(\.id) else {
            return event
        }
        let before = Dictionary(old.map { ($0.id, Self.canonical($0.item)) }, uniquingKeysWith: { a, _ in a })
        let changed = kept.filter { before[$0.id] != Self.canonical($0.item) }.map(\.item)
        let added = new.dropFirst(kept.count).map(\.item)
        let removed = old.map(\.id).filter { !newIDs.contains($0) }
        guard !(added.isEmpty && changed.isEmpty && removed.isEmpty) else { return nil }
        return Self.delta(kind, added: added, changed: changed, removed: removed)
    }

    /// Board side: the events `event` stands for, as a core of protocol 11 would have sent them.
    public func incoming(_ event: Data) -> [Data] {
        guard let (kind, value) = Self.parse(event) else { return [event] }
        if Self.lists.contains(kind), let list = Self.items(value) {
            lists[kind] = list
            return [event]
        }
        guard kind == "delta", let delta = value as? [String: Any], let deltaKind = delta["kind"] as? String else { return [event] }
        let added = delta["added"] as? [Any] ?? [], changed = delta["changed"] as? [Any] ?? []
        let removed = Set((delta["removed"] as? [Any] ?? []).compactMap { $0 as? String })
        if deltaKind == "cards" {
            return added.compactMap { Self.event("cardAdded", $0) } + changed.compactMap { Self.event("cardUpdated", $0) }
                + removed.compactMap { Self.event("cardRemoved", $0) }
        }
        // A delta always follows its kind's full list on the same connection.
        guard Self.lists.contains(deltaKind), var list = lists[deltaKind] else { return [] }
        list.removeAll { removed.contains($0.id) }
        for item in changed + added {
            guard let id = (item as? [String: Any])?["id"] as? String else { continue }
            if let index = list.firstIndex(where: { $0.id == id }) { list[index].item = item } else { list.append((id, item)) }
        }
        lists[deltaKind] = list
        return Self.event(deltaKind, list.map(\.item)).map { [$0] } ?? []
    }

    private static func parse(_ data: Data) -> (String, Any)? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any], object.count == 1, let entry = object.first else { return nil }
        return (entry.key, entry.value)
    }

    private static func items(_ value: Any) -> [(id: String, item: Any)]? {
        guard let list = (value as? [String: Any])?["_0"] as? [[String: Any]] else { return nil }
        let items = list.compactMap { item in (item["id"] as? String).map { (id: $0, item: item as Any) } }
        return items.count == list.count ? items : nil
    }

    private static func canonical(_ item: Any) -> Data? { try? JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]) }

    private static func delta(_ kind: String, added: [Any], changed: [Any], removed: [Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["delta": ["kind": kind, "added": added, "changed": changed, "removed": removed]], options: [.sortedKeys])
    }

    private static func event(_ name: String, _ value: Any) -> Data? {
        try? JSONSerialization.data(withJSONObject: [name: ["_0": value]], options: [.sortedKeys])
    }
}

/// What the core last sent one board of protocol 12: its lists, for deltas, and its runners.
final class BoardFeed {
    static let version = 12
    let deltas = BoardDeltas()
    /// The runners it shows (`watchRunners`): the only ones it gets stats for.
    var watched: Set<UUID> = []
    var runners: RunnerReport?
    var runnersSent = Date.distantPast
    /// A report waits for the second to be up.
    var runnersDue = false
    /// It keeps its own copy of the pictures (`wantMedia`): each added one is pushed to it.
    var wantsMedia = false
    /// The pictures pushed to it, never pushed twice.
    var mediaSent: Set<String> = []
}

extension CoreClient {
    /// The core's events as a core of protocol 11 sends them: deltas (protocol 12) turned back
    /// into whole lists and card events, building on what came before on this connection.
    public func onBoardEvent(_ handler: @escaping (BoardEvent) -> Void) {
        let deltas = BoardDeltas()
        onService { data in
            for data in deltas.incoming(data) {
                if let event = BoardEvent(data) { handler(event) }
            }
        }
    }
}
