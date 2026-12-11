import Foundation
import Testing
@testable import AgentBoard

/// The page GitHub's latest-release redirect leads to, as AppUpdate reads it: only a newer
/// tagged build is an update.
@Test func aReleaseIsAnUpdateOnlyWhenNewerAndTagged() throws {
    func page(_ path: String) -> URL { URL(string: "https://github.com/eduardotorresdev/agentboard/" + path)! }
    let update = try #require(AppUpdate.release(at: page("releases/tag/v0.0.10"), newerThan: "0.0.9"))
    #expect(update.version == "0.0.10")
    #expect(update.dmg == page("releases/download/v0.0.10/AgentBoard.dmg"))
    #expect(AppUpdate.release(at: page("releases/tag/v0.0.1"), newerThan: "0.0.1") == nil)
    #expect(AppUpdate.release(at: page("releases/tag/v0.0.1"), newerThan: "0.1.0") == nil)
    #expect(AppUpdate.release(at: page("releases/tag/nightly"), newerThan: "0.0.1") == nil)
    // No release yet: the redirect stops at the list.
    #expect(AppUpdate.release(at: page("releases"), newerThan: "0.0.1") == nil)
}
