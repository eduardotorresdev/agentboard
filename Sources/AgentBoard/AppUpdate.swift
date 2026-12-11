import AppKit
import Foundation
import Observation
import Security

/// Updates a released app (signed with a Developer ID) to the newest GitHub release: checks at
/// launch and every few hours, and on the user's click runs update.sh, which swaps the app and
/// hands the agents to the new core. Builds from a checkout (./run, ./install) aren't signed
/// by a team and never check.
@MainActor @Observable
final class AppUpdate {
    static let shared = AppUpdate()

    enum State: Equatable {
        case idle
        case available(version: String, dmg: URL)
        case installing
        case failed(String)
    }

    private(set) var state = State.idle
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var last: (version: String, dmg: URL)?

    // The site's redirect to the newest release, not api.github.com: that one allows 60
    // requests an hour per address, which a shared network (office, VPN) uses up.
    nonisolated private static let repository = "https://github.com/eduardotorresdev/agentboard"
    private static let latest = URL(string: repository + "/releases/latest")!
    private static let interval: TimeInterval = 6 * 60 * 60

    private static let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    /// The team that signed this app, which the new version must also be signed by.
    private static let team: String? = {
        var code: SecCode?, staticCode: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
              SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }()

    /// This app checks for updates: a release, signed by a team. Builds from a checkout don't.
    static var checks: Bool { version != nil && team != nil }
    static var current: String { version ?? "" }

    private init() {
        guard Self.version != nil, Self.team != nil else { return }
        Task { await check() }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in await AppUpdate.shared.check() }
        }
    }

    /// False when the newest release couldn't be read.
    @discardableResult
    func check() async -> Bool {
        var request = URLRequest(url: Self.latest)
        request.httpMethod = "HEAD"
        guard let version = Self.version, state != .installing,
              let (_, response) = try? await URLSession.shared.data(for: request),
              let page = response as? HTTPURLResponse, page.statusCode == 200, let url = page.url else { return false }
        guard let release = Self.release(at: url, newerThan: version) else { return true }
        last = release
        // A failure stays on show; its button tries again with the newest release.
        if case .failed = state { return true }
        state = .available(version: release.version, dmg: release.dmg)
        return true
    }

    /// The release whose page (…/releases/tag/v1.2.3) the redirect led to, if it is newer than
    /// `version`: its tag is `v` and the version (x.y.z) of the app in its AgentBoard.dmg.
    nonisolated static func release(at page: URL, newerThan version: String) -> (version: String, dmg: URL)? {
        let tag = page.lastPathComponent, tagged = String(tag.drop { $0 == "v" })
        guard page.path.hasSuffix("/releases/tag/" + tag), tagged.first?.isNumber == true,
              // Numeric: 0.0.10 is newer than 0.0.9.
              tagged.compare(version, options: .numeric) == .orderedDescending,
              let dmg = URL(string: repository + "/releases/download/" + tag + "/AgentBoard.dmg")
        else { return nil }
        return (tagged, dmg)
    }

    /// The app menu's "Check for Updates…": installs a newer release straight away, or says
    /// this one is the newest, or that it couldn't find out.
    func checkFromMenu() async {
        let reached = await check()
        if case .available = state { install(); return }
        let alert = NSAlert()
        alert.messageText = reached ? L("You're up to date") : L("Couldn't check for updates")
        alert.informativeText = reached ? L("Version \(Self.current) is the newest.") : L("The release page didn't answer. Try again in a moment.")
        alert.runModal()
    }

    func install() {
        guard let release = last, let team = Self.team,
              let script = Bundle.resources.url(forResource: "update", withExtension: "sh") else { return }
        state = .installing
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, release.dmg.absoluteString, team,
                             String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        let errors = Pipe()
        process.standardError = errors
        process.standardOutput = FileHandle.nullDevice
        // On success the script quits this app; it only comes back here when it failed.
        process.terminationHandler = { process in
            let output = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let reason = output.split(separator: "\n").last.map(String.init) ?? ""
            Task { @MainActor in
                AppUpdate.shared.state = .failed(reason.isEmpty ? "exit \(process.terminationStatus)" : reason)
            }
        }
        do { try process.run() } catch { state = .failed(error.localizedDescription) }
    }
}
