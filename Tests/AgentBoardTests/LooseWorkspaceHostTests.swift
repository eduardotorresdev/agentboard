import AgentRuntime
import Foundation
import Orchestration
import Testing
@testable import AgentBoard

@Test func hostFolderIsALooseWorkspace() {
    #expect(LooseWorkspace.contains("/home/u/agentboard/workspaces/ABC"))
    #expect(!LooseWorkspace.contains("/home/u/agentboard/workspaces"))
    #expect(!LooseWorkspace.contains("/home/u/agentboard/workspaces/"))
    #expect(!LooseWorkspace.contains("/home/u/agentboard/projects/x"))
}

@Test func hostsLooseWorkspacesAreCachedByHost() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("loose-\(UUID().uuidString).sqlite")
    defer { try? FileManager.default.removeItem(at: url) }
    let database = try Database(url: url)
    let (a, b) = (UUID(), UUID())
    let organization = OrganizationHome.defaultID.uuidString
    try database.setHostLooseWorkspaces([IntentWorkspace(path: "/h/a1", organization: organization, title: "One"),
                                         IntentWorkspace(path: "/h/a2", organization: organization)], host: a)
    try database.setHostLooseWorkspaces([IntentWorkspace(path: "/h/b1", organization: organization)], host: b)
    var found = try Database(url: url).hostLooseWorkspaces()
    #expect(found[a]?.map(\.path) == ["/h/a1", "/h/a2"] && found[a]?.first?.title == "One" && found[a]?.last?.title == nil)
    #expect(found[b]?.map(\.path) == ["/h/b1"])
    try database.setHostLooseWorkspaces([IntentWorkspace(path: "/h/a3", organization: organization)], host: a)
    found = try database.hostLooseWorkspaces()
    #expect(found[a]?.map(\.path) == ["/h/a3"] && found[b]?.map(\.path) == ["/h/b1"])
}

@Test func shownLooseWorkspacesAreThisMacsThenEachHostsOfTheOrganization() {
    let (a, b, mine, other) = (UUID(), UUID(), UUID(), UUID())
    func work(_ path: String, _ organization: UUID) -> IntentWorkspace { IntentWorkspace(path: path, organization: organization.uuidString) }
    let shown = ProjectStore.shownLooseWorkspaces(
        local: [work("/m1", mine), work("/m2", other), work("/m3", mine)],
        hosts: [a: [work("/a1", other), work("/a2", mine)], b: [work("/b1", mine)]],
        hostOrder: [b, a], organization: mine)
    #expect(shown.map(\.path) == ["/m1", "/m3", "/b1", "/a2"])
    #expect(shown.map(\.host) == [nil, nil, b, a])
}
