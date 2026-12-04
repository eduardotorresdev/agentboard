import Foundation
@testable import AgentBoard

/// Where a store test's worktree is (docs/bus.md, "Testing"): the store of this Mac's core, or
/// a host's store. Both reach the same in-process core of `Rig`, so one test covers both.
enum CoreMode: String, CaseIterable, Sendable {
    case thisMac
    case host
}

@MainActor
extension Rig {
    init(_ mode: CoreMode) async throws {
        try await self.init(localCore: mode == .thisMac)
    }

    /// The worktree's host: nil on this Mac.
    func host(_ mode: CoreMode) -> UUID? { mode == .host ? host : nil }

    /// The store the board uses for a worktree there.
    func store(_ mode: CoreMode) -> AgentStore { hosts.store(for: host(mode)) }

    /// The in-process core's data folder: its pictures, its database.
    var coreData: URL { folder.appendingPathComponent("host-data") }
}
