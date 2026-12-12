import AgentRuntime
import Foundation
import Testing
@testable import AgentBoard
@testable import Orchestration

/// A project's own network on Linux hosts (docs/project-network.md): what goes on the wire, what
/// each host is told, and what the app keeps. Logic only: no window, no connection.

private func object(_ value: some Encodable) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
}

private let office = VpnProfile(id: "office", name: "Office", server: "vpn.example.com", protocolName: "gp", username: "me", auth: .totp)

// MARK: The wire

@Test func networkIntentArgsGoOnTheWireWithTheCoresKeys() throws {
    let args = IntentArgs(project: "/p", origin: "git@example.com:acme/app.git", network: .vpn("office"), vpnProfile: office,
                          vpnSecret: VpnSecret(secret: "pw", totp: "SEED"), profileId: "office")
    let json = try object(args)
    #expect(Set(json.keys) == ["project", "origin", "network", "vpn_profile", "vpn_secret", "profile_id"])
    let network = try #require(json["network"] as? [String: Any])
    #expect(network["mode"] as? String == "vpn")
    #expect(network["profile"] as? String == "office")
    let profile = try #require(json["vpn_profile"] as? [String: Any])
    #expect(Set(profile.keys) == ["id", "name", "server", "protocol", "username", "auth"])
    #expect(profile["protocol"] as? String == "gp")
    #expect(profile["auth"] as? String == "totp")
    let secret = try #require(json["vpn_secret"] as? [String: Any])
    #expect(secret["secret"] as? String == "pw")
    #expect(secret["totp"] as? String == "SEED")
    #expect(json["profile_id"] as? String == "office")
}

@Test func theHostsNetworkLeavesNothingElseOnTheWire() throws {
    #expect(try object(ProjectNetwork.host) as? [String: String] == ["mode": "host"])
    #expect(try object(ProjectNetwork.isolated) as? [String: String] == ["mode": "isolated"])
    // Intents that don't speak of networks carry no network keys.
    let json = try object(IntentArgs(project: "/p", worktree: "/w"))
    #expect(Set(json.keys) == ["project", "worktree"])
}

@Test func intentArgsRoundTripWithTheirNetwork() throws {
    let args = IntentArgs(project: "/p", network: .isolated, vpnProfile: office, vpnSecret: VpnSecret(totp: "SEED"))
    let back = try JSONDecoder().decode(IntentArgs.self, from: JSONEncoder().encode(args))
    #expect(back == args)
}

@Test func theSecretNeverShowsInADescription() {
    let secret = VpnSecret(secret: "hunter2", totp: "SEED")
    #expect(!"\(secret)".contains("hunter2"))
    #expect(!String(reflecting: secret).contains("SEED"))
}

@Test func networkStatusesDecodeFromAnIntentResult() throws {
    let text = """
    {"networks":[
      {"project":"github.com/acme/app","mode":"vpn","profile":"office","state":"needs_auth","since":1700000000,"error":"password rejected"},
      {"project":"/srv/other","mode":"isolated","state":"up","since":5},
      {"project":"x","mode":"vpn","profile":"office","state":"connecting","since":9},
      {"project":"y","mode":"vpn","state":"failed","since":9,"error":"no route"},
      {"project":"z","mode":"host","state":"down","since":0}]}
    """
    let result = try JSONDecoder().decode(IntentResult.self, from: Data(text.utf8))
    let networks = try #require(result.networks)
    #expect(networks.map(\.state) == [.needsAuth, .up, .connecting, .failed, .down])
    #expect(networks[0] == NetworkStatus(project: "github.com/acme/app", mode: .vpn, profile: "office", state: .needsAuth, since: 1_700_000_000, error: "password rejected"))
    #expect(networks[1].profile == nil)
    #expect(networks[1].error == nil)
    #expect(networks[4].mode == .host)
}

// MARK: Which hosts get what

@Test func onlyLinuxHostsThatAnswerGetNetworks() {
    let linux = UUID(), offline = UUID(), mac = UUID(), windows = UUID()
    let hosts = [
        NetworkPlan.HostState(id: linux, platform: "linux-x86_64", isConnected: true),
        NetworkPlan.HostState(id: offline, platform: "linux-aarch64", isConnected: false),
        NetworkPlan.HostState(id: mac, platform: "macos-arm64", isConnected: true),
        NetworkPlan.HostState(id: windows, platform: "windows-x86_64", isConnected: true),
    ]
    #expect(NetworkPlan.recipients(hosts) == [linux])
    #expect(NetworkPlan.recipients(hosts, only: linux) == [linux])
    #expect(NetworkPlan.recipients(hosts, only: mac) == [])
    #expect(NetworkPlan.recipients(hosts, only: offline) == [])
}

@Test func aHostIsToldProfilesBeforeTheProjectsThatUseThem() throws {
    let other = VpnProfile(id: "lab", name: "Lab", server: "lab.example.com")
    let unused = VpnProfile(id: "unused", name: "Unused", server: "x.example.com")
    let entries = [
        NetworkPlan.Entry(path: "/a", origin: "git@example.com:acme/a.git", network: .vpn("office")),
        NetworkPlan.Entry(path: "/b", origin: nil, network: .isolated),
        NetworkPlan.Entry(path: "/c", origin: "git@example.com:acme/c.git", network: .host),
        NetworkPlan.Entry(path: "/d", origin: "git@example.com:acme/d.git", network: .vpn("office")),
    ]
    let secret = VpnSecret(secret: "pw", totp: "SEED")
    let steps = NetworkPlan.steps(projects: entries, profiles: ["office": office, "lab": other, "unused": unused],
                                  secrets: ["office": secret], also: ["lab"], removing: ["old"])
    #expect(steps.map(\.intent) == ["network.profile.set", "network.profile.set", "network.set", "network.set", "network.set", "network.set",
                                    "network.profile.remove"])
    // A profile used twice is sent once, with its secret; one only edited goes without when it has none; one nobody uses isn't sent.
    #expect(steps[0].args.vpnProfile == office)
    #expect(steps[0].args.vpnSecret == secret)
    #expect(steps[1].args.vpnProfile == other)
    #expect(steps[1].args.vpnSecret == nil)
    #expect(steps[2].args == IntentArgs(project: "/a", origin: "git@example.com:acme/a.git", network: .vpn("office")))
    #expect(steps[3].args.network == .isolated)
    // A project back on the host's network is told so.
    #expect(steps[4].args.network == .host)
    #expect(steps[6].args == IntentArgs(profileId: "old"))
}

@Test func aProjectOnAProfileTheAppDoesntKnowStillGetsItsNetwork() {
    let steps = NetworkPlan.steps(projects: [NetworkPlan.Entry(path: "/a", origin: nil, network: .vpn("gone"))], profiles: [:], secrets: [:])
    #expect(steps.map(\.intent) == ["network.set"])
}

@Test func anOpenVpnConfigTravelsInTheSecretAndStaysOutOfDescriptions() throws {
    let secret = VpnSecret(secret: "pw", config: "client\nremote vpn.example.com 1194 udp\n")
    let json = try object(secret)
    #expect(Set(json.keys) == ["secret", "config"])
    #expect(json["config"] as? String == "client\nremote vpn.example.com 1194 udp\n")
    #expect(try JSONDecoder().decode(VpnSecret.self, from: JSONEncoder().encode(secret)) == secret)
    // A secret from before configs decodes without one.
    #expect(try JSONDecoder().decode(VpnSecret.self, from: Data(#"{"secret":"pw"}"#.utf8)) == VpnSecret(secret: "pw"))
    #expect(!"\(secret)".contains("vpn.example.com"))
    #expect(!String(reflecting: secret).contains("client"))
    #expect(!VpnSecret(config: "client").isEmpty)
    #expect(VpnSecret(config: "").isEmpty)
}

@Test func anImportedConfigIsKeptOnlyForOpenVpnAndReplacedByANewOne() {
    let kept = VpnSecret(secret: "old", config: "a")
    #expect(NetworkPlan.merged(kept, with: nil, auth: .password, protocolName: "openvpn") == kept)
    #expect(NetworkPlan.merged(kept, with: VpnSecret(config: "b"), auth: .password, protocolName: "openvpn") == VpnSecret(secret: "old", config: "b"))
    #expect(NetworkPlan.merged(kept, with: nil, auth: .password, protocolName: "gp") == VpnSecret(secret: "old"))
    #expect(VpnProfile.protocols.first == "openvpn")
}

@Test func theRemoteHostIsReadFromAnOvpnFile() {
    #expect(OpenVpnConfig.remoteHost(in: "client\ndev tun\nremote vpn.example.com 1194 udp\n") == "vpn.example.com")
    #expect(OpenVpnConfig.remoteHost(in: "remote\tvpn.example.com\n") == "vpn.example.com")
    // Comments don't count, and the first real line wins.
    #expect(OpenVpnConfig.remoteHost(in: "# remote old.example.com 1194\n; remote older.example.com\n  remote new.example.com 443 tcp # main\nremote other.example.com\n") == "new.example.com")
    // Inside a <connection> block.
    #expect(OpenVpnConfig.remoteHost(in: "client\n<connection>\nremote conn.example.com 1194 udp\n</connection>\n") == "conn.example.com")
    // Other directives that start with "remote" aren't it.
    #expect(OpenVpnConfig.remoteHost(in: "remote-cert-tls server\nremote-random\n") == nil)
    #expect(OpenVpnConfig.remoteHost(in: "remote\n") == nil)
    #expect(OpenVpnConfig.remoteHost(in: "") == nil)
    #expect(OpenVpnConfig.remoteHost(in: "client\r\nremote 203.0.113.7 1194\r\n") == "203.0.113.7")
}

@Test func anOvpnFileIsReadAsTextUpToOneMebibyte() throws {
    #expect(try OpenVpnConfig.text(from: Data("client\n".utf8)) == "client\n")
    #expect(throws: OpenVpnConfig.Problem.tooLarge) { try OpenVpnConfig.text(from: Data(count: OpenVpnConfig.maxBytes + 1)) }
    #expect(throws: OpenVpnConfig.Problem.notText) { try OpenVpnConfig.text(from: Data([0xFF, 0xFE, 0xFD])) }
    #expect(throws: OpenVpnConfig.Problem.empty) { try OpenVpnConfig.text(from: Data(" \n".utf8)) }
}

@Test func aHostIsSentAProfileOnlyWhenItOrItsSecretChanged() {
    let host = UUID(), other = UUID()
    let ovpn = VpnProfile(id: "work", name: "Work", server: "vpn.example.com", protocolName: "openvpn", username: "me")
    func set(_ secret: VpnSecret?, _ profile: VpnProfile = ovpn) -> NetworkPlan.Step {
        NetworkPlan.Step(intent: "network.profile.set", args: IntentArgs(vpnProfile: profile, vpnSecret: secret))
    }
    var ledger = ProfileSendLedger()
    let first = set(VpnSecret(secret: "pw", config: "a"))
    #expect(ledger.shouldSend(first, to: host))
    ledger.didSend(first, to: host)
    #expect(!ledger.shouldSend(first, to: host))
    #expect(!ledger.shouldSend(set(VpnSecret(secret: "pw", config: "a")), to: host))
    // Another host hasn't been told.
    #expect(ledger.shouldSend(first, to: other))
    // A changed password, config or profile goes again.
    #expect(ledger.shouldSend(set(VpnSecret(secret: "new", config: "a")), to: host))
    #expect(ledger.shouldSend(set(VpnSecret(secret: "pw", config: "b")), to: host))
    var renamed = ovpn
    renamed.name = "Office"
    #expect(ledger.shouldSend(set(VpnSecret(secret: "pw", config: "a"), renamed), to: host))
    // Other intents always go.
    let network = NetworkPlan.Step(intent: "network.set", args: IntentArgs(project: "/p", network: .vpn("work")))
    ledger.didSend(network, to: host)
    #expect(ledger.shouldSend(network, to: host))
    // Removing a profile, or forgetting the host, makes it go again.
    ledger.didSend(NetworkPlan.Step(intent: "network.profile.remove", args: IntentArgs(profileId: "work")), to: host)
    #expect(ledger.shouldSend(first, to: host))
    ledger.didSend(first, to: host)
    ledger.forget(host: host)
    #expect(ledger.shouldSend(first, to: host))
}

@Test func aSignInThatIsNeededShowsTheHostsWords() {
    #expect(NetworkState.needsAuth.detail("Looks like OpenVPN") == "Looks like OpenVPN")
    #expect(NetworkState.failed.detail("No route") == "No route")
    #expect(NetworkState.needsAuth.detail(nil) == NetworkState.needsAuth.label)
    #expect(NetworkState.up.detail("old") == NetworkState.up.label)
}

@Test func nothingChangedSendsNothing() {
    #expect(NetworkPlan.steps(projects: [], profiles: ["office": office], secrets: [:]).isEmpty)
}

@Test func aSecretTypedAgainKeepsWhatWasLeftEmpty() {
    let kept = VpnSecret(secret: "old", totp: "SEED")
    #expect(NetworkPlan.merged(kept, with: nil, auth: .totp) == kept)
    #expect(NetworkPlan.merged(kept, with: VpnSecret(secret: "new"), auth: .totp) == VpnSecret(secret: "new", totp: "SEED"))
    #expect(NetworkPlan.merged(kept, with: VpnSecret(secret: "", totp: "OTHER"), auth: .totp) == VpnSecret(secret: "old", totp: "OTHER"))
    // The seed goes with the sign-in that used it.
    #expect(NetworkPlan.merged(kept, with: nil, auth: .password) == VpnSecret(secret: "old"))
    #expect(NetworkPlan.merged(nil, with: nil, auth: .cookie) == nil)
    #expect(NetworkPlan.merged(nil, with: VpnSecret(secret: "cookie"), auth: .cookie) == VpnSecret(secret: "cookie"))
}

@Test func aHostKnowsAProjectByItsNormalizedOrigin() {
    let origin = "git@github.com:acme/app.git"
    #expect(NetworkPlan.key(origin: origin, path: "/Users/me/app") == Git.normalized(origin))
    #expect(NetworkPlan.key(origin: nil, path: "/Users/me/app") == "/Users/me/app")
    let statuses = [NetworkStatus(project: Git.normalized(origin), mode: .isolated, state: .up, since: 1),
                    NetworkStatus(project: "/Users/me/app", mode: .isolated, state: .failed, since: 1)]
    #expect(NetworkPlan.status(of: NetworkPlan.key(origin: "https://github.com/acme/app", path: "/x"), in: statuses)?.state == .up)
    #expect(NetworkPlan.status(of: "elsewhere", in: statuses) == nil)
}

// MARK: What the app keeps

@Test func secretsAreKeptByProfileAndForgotten() {
    let vault = VpnSecrets.memory()
    #expect(vault.read("office") == nil)
    #expect(vault.write("office", VpnSecret(secret: "pw")))
    #expect(vault.read("office") == VpnSecret(secret: "pw"))
    #expect(vault.read("lab") == nil)
    #expect(vault.write("office", nil))
    #expect(vault.read("office") == nil)
}

@Test func secretsInAFolderAreOnlyTheOwnersAndStayInTheFolder() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("abvpn-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let vault = VpnSecrets.file(folder)
    #expect(vault.write("office", VpnSecret(secret: "pw", totp: "SEED")))
    #expect(vault.read("office") == VpnSecret(secret: "pw", totp: "SEED"))
    let attributes = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("office.json").path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
    #expect(!vault.write("../escape", VpnSecret(secret: "pw")))
    #expect(vault.write("office", nil))
    #expect(vault.read("office") == nil)
}

@MainActor @Test func aProjectsNetworkAndItsProfilesSurviveARestart() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("abnetwork-\(UUID().uuidString)")
    let repository = folder.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let url = folder.appendingPathComponent("db.sqlite")

    let store = ProjectStore(databaseURL: url, secrets: .memory())
    let project = try #require(store.addProject(at: repository))
    #expect(project.network == .host)
    store.saveVpnProfile(office, in: OrganizationHome.defaultID, secret: nil)
    store.setNetwork(.vpn("office"), of: project)
    #expect(store.projects.first?.network == .vpn("office"))
    #expect(store.ownNetwork(ofRepository: repository.path) == .vpn("office"))

    // A new process finds both.
    let again = ProjectStore(databaseURL: url, secrets: .memory())
    #expect(again.projects.first?.network == .vpn("office"))
    #expect(again.vpnProfiles(in: OrganizationHome.defaultID) == [office])
    #expect(again.vpnProfile("office") == office)

    // Editing a profile keeps it where it is; the isolated mode keeps no profile.
    var edited = office
    edited.name = "Office VPN"
    again.saveVpnProfile(edited, in: OrganizationHome.defaultID, secret: nil)
    #expect(again.vpnProfiles(in: OrganizationHome.defaultID) == [edited])
    again.setNetwork(.isolated, of: try #require(again.projects.first))
    #expect(ProjectStore(databaseURL: url, secrets: .memory()).projects.first?.network == .isolated)

    // Removing a profile sends the projects that used it back to the host's network.
    again.setNetwork(.vpn("office"), of: try #require(again.projects.first))
    again.removeVpnProfile(edited)
    #expect(again.projects.first?.network == .host)
    let last = ProjectStore(databaseURL: url, secrets: .memory())
    #expect(last.projects.first?.network == .host)
    #expect(last.vpnProfiles(in: OrganizationHome.defaultID).isEmpty)
    #expect(last.ownNetwork(ofRepository: repository.path) == nil)
}
