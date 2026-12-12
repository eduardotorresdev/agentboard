import Foundation

/// Browser and simulator cards run on the Mac, so the phone asks the Mac's board to add them:
/// a request file in its data folder, then the notification its `PhoneRequests` reads them on.
// shortcut: only on a Mac's own board (the phone's host is that Mac); upgrade when the core can ask a board to add elements.
extension HostLink {
    enum NewElement {
        /// `desktop`, `phone` or `tablet`.
        case browser(String)
        /// `ios` or `android`.
        case simulator(String)
    }

    /// Asks the Mac to add `element` to `worktree`'s board right of what is there; false when it couldn't.
    func add(_ element: NewElement, to worktree: String, organization: UUID?) async -> Bool {
        let frames = cards(in: worktree).map(\.frame) + postIts.filter { $0.worktree == worktree }.map(\.frame)
            + media.filter { $0.worktree == worktree }.map(\.frame) + tiles(in: worktree, organization: organization).map(\.frame)
        let x = frames.map(\.maxX).max().map { $0 + 40 } ?? 0
        let y = frames.map(\.minY).min() ?? 0
        var request: [String: Any] = ["worktree": worktree, "x": x, "y": y]
        switch element {
        case .browser(let device): request["kind"] = "browser"; request["device"] = device
        case .simulator(let platform): request["kind"] = "simulator"; request["device"] = platform
        }
        if let organization { request["organization"] = organization.uuidString }
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return false }
        let script = #"""
        f=$(agentboard data-folder 2>/dev/null) || exit 3; d="${f%/}/phone-requests"; mkdir -p "$d" || exit 4
        printf %s "$2" | base64 -d > "$d/.$1" && mv "$d/.$1" "$d/$1.json" || exit 5
        notifyutil -p dev.agentboard.phone-requests
        """#
        return await run("sh", ["-c", script, "sh", UUID().uuidString, data.base64EncodedString()])?.status == 0
    }
}
