import XCTest
@testable import AgentBoardPhone

final class PackageScriptTests: XCTestCase {
    func testScriptsRunWithTheLockfilesManager() {
        let json = Data(#"{"scripts":{"build":"tsc","dev":"vite"}}"#.utf8)
        XCTAssertEqual(PackageScript.scripts(in: json, manager: "pnpm").map(\.command), ["pnpm build", "pnpm dev"])
        XCTAssertEqual(PackageScript.scripts(in: json, manager: "npm").map(\.command), ["npm run build", "npm run dev"])
        XCTAssertEqual(PackageScript.likeliest(in: PackageScript.scripts(in: json, manager: "npm"))?.name, "dev")
    }

    func testManagerStopsAtTheRepositoryRoot() {
        let present: Set = ["/r/.git", "/yarn.lock"]
        XCTAssertEqual(PackageScript.manager(in: ["/r/app", "/r", "/"], present: present.contains), "npm")
        XCTAssertEqual(PackageScript.manager(in: ["/r/app", "/r"], present: ["/r/pnpm-lock.yaml"].contains), "pnpm")
    }
}
