@testable import AgentBoardPhone
import XCTest

final class LooseWorkspaceTests: XCTestCase {
    let org = UUID(uuidString: "B36BAD1A-E2E9-4A9F-9E1F-4FF24F8B2CBE")!

    func testPathRuleMatchesTheMacs() {
        let root = "/Users/x/Library/Application Support/AgentBoard/organizations/b36bad1a-e2e9-4a9f-9e1f-4ff24f8b2cbe"
        XCTAssertEqual(LooseWorkspace.organization(of: root + "/workspaces/ABC"), org)
        XCTAssertEqual(LooseWorkspace.organization(of: root + "/board"), org)
        XCTAssertNil(LooseWorkspace.organization(of: root + "/workspaces"))
        XCTAssertNil(LooseWorkspace.organization(of: root + "/workspaces/ABC/src"))
        XCTAssertNil(LooseWorkspace.organization(of: root + "/claude"))
        XCTAssertNil(LooseWorkspace.organization(of: "/Users/x/agentboard/projects/app"))
    }

    func testParsesTheBoardsList() {
        let listed = LooseWorkspace.parse("/a/organizations/x/board\t\(org.uuidString)\t\n/b/organizations/x/workspaces/1\t\(org.uuidString)\tScratch\n\n")
        XCTAssertEqual(listed, [.init(path: "/a/organizations/x/board", organization: org, name: nil),
                                .init(path: "/b/organizations/x/workspaces/1", organization: org, name: "Scratch")])
    }

    func testMapsAnIntentAnswer() {
        let answer: [String: Any] = ["workspaces": [["path": "/h/agentboard/workspaces/\(org.uuidString)", "organization": org.uuidString],
                                                    ["path": "/h/b", "organization": org.uuidString, "title": "Scratch"], ["title": "x"]]]
        XCTAssertEqual(LooseWorkspace.listed(answer), [.init(path: "/h/agentboard/workspaces/\(org.uuidString)", organization: org, name: nil),
                                                       .init(path: "/h/b", organization: org, name: "Scratch")])
        XCTAssertEqual(LooseWorkspace.listed([:]), [])
    }

    func testAListedWorkspaceIsLooseWhateverItsFolder() {
        XCTAssertTrue(Worktree(path: "/h/agentboard/workspaces/X", organization: org, host: "h", listedLoose: true).isLoose)
        XCTAssertFalse(Worktree(path: "/h/agentboard/workspaces/X", host: "h").isLoose)
    }

    func testLooseWorkspacesGoUnderTheirOrganizationNotAProject() {
        let path = "/h/organizations/\(org.uuidString.lowercased())/workspaces/1"
        let browse = Browse(organizations: [Organization(id: org, name: "Acme")],
                            worktrees: [Worktree(path: path, host: "h"), Worktree(path: "/p/app", project: "app", organization: org, host: "h")])
        let group = try! XCTUnwrap(OrganizationGroup.group(browse).first { $0.organization.id == org })
        XCTAssertEqual(group.workspaces.map(\.path), [path])
        XCTAssertEqual(group.workspaces.first?.title, "Workspace")
        XCTAssertEqual(group.projects.map(\.name), ["app"])
    }
}
