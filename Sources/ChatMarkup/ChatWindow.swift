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

/// How much a chat's text weighs in tokens, to suggest compacting a long one.
public enum ChatLength {
    /// From here on the chat suggests it.
    public static let long = 10_000

    // shortcut: four bytes a token, of the chat's text alone; use the agents' own context usage once they report it.
    public static func tokens(in texts: some Sequence<String>) -> Int {
        texts.reduce(0) { $0 + $1.utf8.count } / 4
    }
}
