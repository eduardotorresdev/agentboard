import Foundation
import Testing
@testable import AgentBoard

/// GitHub's latest release, as AppUpdate reads it: only a newer build with its dmg is an update.
@Test func aReleaseIsAnUpdateOnlyWhenNewerAndCarryingTheDmg() throws {
    func answer(tag: String, asset: String) -> Data {
        Data(#"{"tag_name":"\#(tag)","assets":[{"name":"notes.txt","browser_download_url":"https://x/notes.txt"},{"name":"\#(asset)","browser_download_url":"https://x/\#(asset)"}]}"#.utf8)
    }
    let update = try #require(AppUpdate.release(in: answer(tag: "v0.0.10", asset: "AgentBoard.dmg"), newerThan: "0.0.9"))
    #expect(update.version == "0.0.10")
    #expect(update.dmg == URL(string: "https://x/AgentBoard.dmg"))
    #expect(AppUpdate.release(in: answer(tag: "v0.0.1", asset: "AgentBoard.dmg"), newerThan: "0.0.1") == nil)
    #expect(AppUpdate.release(in: answer(tag: "v0.0.1", asset: "AgentBoard.dmg"), newerThan: "0.1.0") == nil)
    #expect(AppUpdate.release(in: answer(tag: "v0.0.2", asset: "Other.dmg"), newerThan: "0.0.1") == nil)
    #expect(AppUpdate.release(in: answer(tag: "nightly", asset: "AgentBoard.dmg"), newerThan: "0.0.1") == nil)
}
