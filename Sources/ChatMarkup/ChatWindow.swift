import Foundation

/// The run of a chat's messages laid out: the newest page, and one more each time the reader reaches
/// the top. Back at the bottom it lets the old ones go, so a long chat costs what a short one does.
public struct ChatWindow: Equatable {
    public static let page = 50
    /// The oldest message laid out; nil until the chat has shown its end once.
    private var first: UUID?

    public init() {}

    /// Where in `ids` (oldest first) the laid out messages start.
    public func start(in ids: [UUID]) -> Int {
        first.flatMap { ids.firstIndex(of: $0) } ?? max(0, ids.count - Self.page)
    }

    /// The reader is at the newest message: messages past two pages go. True when some did.
    public mutating func reachedEnd(of ids: [UUID]) -> Bool {
        let start = start(in: ids)
        guard ids.count - start > 2 * Self.page else {
            // Fixed from here on, so a message coming in doesn't push the oldest out.
            if !ids.isEmpty { first = ids[start] }
            return false
        }
        first = ids[ids.count - Self.page]
        return true
    }

    /// The reader is at the oldest message laid out: one more page. The message to keep in place, nil
    /// when there are no more, or when the chat is still opening (it passes by the top on its way down).
    public mutating func reachedStart(of ids: [UUID]) -> UUID? {
        let start = start(in: ids)
        guard first != nil, start > 0 else { return nil }
        first = ids[max(0, start - Self.page)]
        return ids[start]
    }
}

/// Where scrolling a chat offers to jump: up, to the previous message; down, away from the end, to the newest.
public struct ChatJump {
    public enum Target { case previous, latest }
    /// Scrolling less than this in one direction offers nothing.
    static let reach: CGFloat = 12
    /// This close to the end there is no jump to it.
    static let near: CGFloat = 120
    public private(set) var target: Target?
    private var last: (above: CGFloat, height: CGFloat)?
    private var travel: CGFloat = 0

    public init() {}

    /// `above` and `below`: how much of the conversation is out of view on each side, negative past its
    /// ends. True when it scrolled, rather than grew or shrank.
    public mutating func moved(above: CGFloat, below: CGFloat) -> Bool {
        let height = max(0, above + below), above = min(max(0, above), height)
        defer {
            last = (above, height)
            if target == .latest && height - above < Self.near || target == .previous && above < 1 || height - above < 1 { target = nil }
        }
        guard let last, abs(last.height - height) < 1 else { travel = 0; return false }
        let step = above - last.above
        guard step != 0 else { return false }
        travel = travel * step > 0 ? travel + step : step
        if abs(travel) >= Self.reach { target = travel < 0 ? .previous : .latest }
        return true
    }

    /// The next move is the chat's own, not the reader's.
    public mutating func placing() { last = nil }

    public mutating func hide() { (target, travel) = (nil, 0) }
}

/// How much a chat's text weighs in tokens, to suggest compacting a long one.
public enum ChatLength {
    /// From here on the chat suggests it.
    public static let long = 10_000

    // shortcut: four bytes a token, of the chat's text alone; use the agents' own context usage once they report it.
    public static func tokens(in texts: some Sequence<String>) -> Int {
        texts.reduce(0) { $0 + $1.utf8.count } / 4
    }
}
