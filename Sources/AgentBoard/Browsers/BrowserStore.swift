import AgentRuntime
import Connections
import Foundation
import Observation
import Network
import Orchestration
import WebKit

/// The screen a browser card shows its page at: the viewport's size and the user agent pages
/// see. Phone and tablet presets only approximate those devices (desktop WebKit, no touch).
/// `scale`, `mobile` and `touch` are kept from cards saved before; only `mobile` still counts,
/// picking a mobile user agent.
struct BrowserDevice: Hashable, Codable {
    /// What the card is named after ("Phone", "Custom").
    var title: String
    /// The preset it starts from; a mobile one picks the user agent unless `userAgent` is set.
    var preset: String?
    /// Viewport, in CSS pixels.
    var width: Int
    var height: Int
    /// Device pixels per CSS pixel.
    var scale: Double
    /// Honors the page's viewport meta tag, like a phone's browser.
    var mobile: Bool
    var touch: Bool
    var userAgent: String?

    var viewport: CGSize { CGSize(width: width, height: height) }

    /// One line describing it, e.g. "iPhone 17 · 402 × 681".
    var summary: String {
        ([preset].compactMap { $0 } + ["\(width) × \(height)"]).joined(separator: " · ")
    }

    static let phone = BrowserDevice(title: "Phone", preset: "iPhone 17", width: 402, height: 681, scale: 3, mobile: true, touch: true)
    static let tablet = BrowserDevice(title: "Tablet", preset: "iPad Pro 11", width: 834, height: 1194, scale: 2, mobile: true, touch: true)
    static let desktop = BrowserDevice(title: "Desktop", preset: "Desktop Safari", width: 1280, height: 720, scale: 2, mobile: false, touch: false)
    static let presets = [phone, tablet, desktop]
    /// The title of a device the developer described themselves.
    static let customTitle = "Custom"

    /// What a preset gives, for the menus.
    var help: String {
        switch self {
        case .phone: L("iPhone 17 size and user agent, 402 × 681. An approximation: no touch.")
        case .tablet: L("iPad Pro 11″ size and user agent, 834 × 1194. An approximation: no touch.")
        case .desktop: L("Desktop Safari window, 1280 × 720.")
        default: summary
        }
    }

    /// A stored device: JSON, or the preset name cards were saved with before custom devices.
    init?(stored: String) {
        if let device = try? JSONDecoder().decode(BrowserDevice.self, from: Data(stored.utf8)) {
            self = device
        } else if let preset = Self.presets.first(where: { $0.preset == stored }) {
            self = preset
        } else {
            return nil
        }
    }

    init(title: String, preset: String?, width: Int, height: Int, scale: Double, mobile: Bool, touch: Bool, userAgent: String? = nil) {
        self.title = title
        self.preset = preset
        self.width = width
        self.height = height
        self.scale = scale
        self.mobile = mobile
        self.touch = touch
        self.userAgent = userAgent
    }

    var stored: String {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

/// A persisted browser card.
struct BrowserRecord: Identifiable, Hashable {
    let id: UUID
    let worktree: String
    /// How the card is titled and how connected agents address it; unique in its worktree.
    var name: String
    var device: BrowserDevice
    /// The last page it showed, reopened on launch.
    var url: String
    var frame: CGRect
    /// The profile it browses with (its logins); `BrowserProfile.defaultID` unless changed.
    var profile: UUID = BrowserProfile.defaultID
    /// The organization it was added in; older cards are in the default one.
    var organization: UUID = OrganizationHome.defaultID
    /// The host its worktree is on (nil: this Mac): its pages reach that host's loopback.
    var host: UUID?
}

/// What the board shows of a browser card's page (its `BrowserTab`).
struct BrowserPage: Equatable {
    enum Phase: Equatable {
        case opening
        case open
        case failed(String)
    }

    var phase = Phase.opening
    /// The Core Animation context of the page's off-screen window, which the card hosts.
    var contextID: UInt32?
    /// The size WebKit draws the page at, in points.
    var surface: CGSize?
    var url = ""
    var title = ""
}

/// Owns every browser card and its page: a WKWebView of this process per card (`BrowserTab`),
/// opened the first time its card is shown or an agent drives it.
@MainActor
@Observable
final class BrowserStore {
    private(set) var browsers: [BrowserRecord] = []
    @ObservationIgnored private(set) var pages: [UUID: BrowserPage] = [:]
    /// Called with the card's id when its page changed, so the board redraws it.
    @ObservationIgnored var onPageChange: ((UUID) -> Void)?

    @ObservationIgnored private let database: Database?
    @ObservationIgnored private(set) var tabs: [UUID: BrowserTab] = [:]
    /// Where each profile keeps its cookies and storage (see `dataStore`).
    @ObservationIgnored private var dataStores: [UUID: WKWebsiteDataStore] = [:]
    /// Card streams (StreamServer) watching each page.
    @ObservationIgnored let taps = StreamTaps()
    /// The stores the cards are on, by their worktree's host (nil: this Mac's).
    @ObservationIgnored private var boards: [UUID?: Board] = [:]
    /// Sends the pages of another host's worktrees through that host; without it every page
    /// loads from this Mac.
    @ObservationIgnored private(set) lazy var proxy: HostProxy? = makeProxy?()
    /// Makes `proxy` the first time a page of another host's worktree needs it: a board that
    /// only has this Mac's worktrees never listens.
    @ObservationIgnored var makeProxy: (() -> HostProxy)?
    @ObservationIgnored private var opening: [UUID: Task<Void, Error>] = [:]

    /// Every profile cards can browse with, Default first.
    private(set) var profiles: [BrowserProfile] = [.defaultProfile]

    init(database: Database?) {
        self.database = database
        browsers = (try? database?.browsers()) ?? []
        let saved = (try? database?.browserProfiles()) ?? []
        profiles = [.defaultProfile] + saved.filter { !$0.isDefault }
    }

    static var folder: URL {
        let base = (try? Database.defaultURL().deletingLastPathComponent())
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("AgentBoard")
        return base.appendingPathComponent("Browsers", isDirectory: true)
    }

    private struct Board { weak var store: AgentStore? }

    private func agents(_ host: UUID? = nil) -> AgentStore? { boards[host]?.store }

    func profile(_ id: UUID) -> BrowserProfile {
        profiles.first { $0.id == id } ?? .defaultProfile
    }

    /// Where a profile kept its cookies and local storage before pages ran in this process.
    private func profileState(_ id: UUID) -> URL {
        Self.folder.appendingPathComponent("Profiles", isDirectory: true).appendingPathComponent("\(id.uuidString).json")
    }

    /// WebKit's store for a profile's cookies and storage, kept by WebKit across launches. A
    /// worktree on another host gets a store of its own per profile, since its pages go through
    /// that host's proxy (`proxyConfigurations` belongs to the store).
    private func dataStore(_ profile: UUID, host: UUID?) -> WKWebsiteDataStore {
        let id = host.map { Self.mix(profile, $0) } ?? profile
        if let store = dataStores[id] { return store }
        let store = WKWebsiteDataStore(forIdentifier: id)
        if let host, let proxy, let port = NWEndpoint.Port(rawValue: proxy.port) {
            let settings = proxy.settings(for: host)
            var configuration = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: port))
            configuration.applyCredential(username: settings["username"] ?? "", password: settings["password"] ?? "")
            store.proxyConfigurations = [configuration]
        }
        dataStores[id] = store
        // A profile's logins from before (Playwright's file): into WebKit's store, once.
        let legacy = profileState(profile)
        if host == nil, let file = try? CookieFile.read(legacy) {
            Task {
                for store in stores(of: profile) { await Self.setCookies(file, in: store) }
                try? FileManager.default.removeItem(at: legacy)
            }
        }
        return store
    }

    /// The profile's own store and its stores on the hosts its cards are on.
    private func stores(of profile: UUID) -> [WKWebsiteDataStore] {
        let hosts = Set(browsers.filter { $0.profile == profile }.compactMap(\.host))
        return [dataStore(profile, host: nil)] + hosts.map { dataStore(profile, host: $0) }
    }

    /// A store id for a profile's pages on a host, apart from the profile's own.
    private static func mix(_ a: UUID, _ b: UUID) -> UUID {
        var (x, y) = (a.uuid, b.uuid)
        withUnsafeMutableBytes(of: &x) { left in withUnsafeBytes(of: &y) { right in for i in 0..<16 { left[i] ^= right[i] } } }
        return UUID(uuid: x)
    }

    private static func setCookies(_ file: CookieFile, in store: WKWebsiteDataStore) async {
        for cookie in file.httpCookies { await store.httpCookieStore.setCookie(cookie) }
    }

    /// Adds a profile with a unique name and returns it.
    @discardableResult
    func addProfile(named name: String) -> BrowserProfile {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = BrowserProfile(id: UUID(), name: Self.uniqueProfileName(trimmed.isEmpty ? L("Profile") : trimmed, among: profiles))
        profiles.append(profile)
        try? database?.saveBrowserProfile(profile)
        return profile
    }

    /// Moves a card to another profile; its page reopens with that profile's logins.
    func setProfile(_ profileID: UUID, for id: UUID) {
        guard let index = browsers.firstIndex(where: { $0.id == id }), browsers[index].profile != profileID else { return }
        browsers[index].profile = profileID
        try? database?.saveBrowser(browsers[index])
        agents(browsers[index].host)?.elementsChanged()
        reopenPage(id)
    }

    private static func uniqueProfileName(_ base: String, among others: [BrowserProfile]) -> String {
        let taken = Set(others.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
    }

    struct ImportResult: Sendable {
        let cookies: Int
        /// Google sign-in cookies left out so the source browser stays signed in.
        var skippedGoogle: Int = 0
    }

    /// The profiles of every installed Chromium browser cookies can be imported from.
    func chromiumProfiles() -> [ChromiumProfile] {
        ChromiumImport.detect()
    }

    /// Reads and decrypts a Chromium profile's cookies and merges them into one of ours. The
    /// read blocks on the Keychain (macOS asks once), so it runs off the main thread.
    @discardableResult
    func importFromBrowser(_ source: ChromiumProfile, into profileID: UUID) async throws -> ImportResult {
        let read = try await Task.detached(priority: .userInitiated) {
            let read = try ChromiumImport.read(source)
            guard !read.file.cookies.isEmpty else { throw ImportError.noCookies }
            return (read.file.httpCookies, read.skippedGoogle)
        }.value
        for store in stores(of: profileID) {
            for cookie in read.0 { await store.httpCookieStore.setCookie(cookie) }
        }
        reloadProfile(profileID)
        return ImportResult(cookies: read.0.count, skippedGoogle: read.1)
    }

    enum ImportError: LocalizedError {
        case unreadable
        case noCookies

        var errorDescription: String? {
            switch self {
            case .unreadable: L("That file isn't a cookie export that can be read.")
            case .noCookies: L("No cookies were found in that file.")
            }
        }
    }

    /// Imports cookies from an exported JSON file into a profile, over what it already has.
    /// Accepts a Playwright `storageState` file or a bare array of cookies (what most "export
    /// cookies" extensions produce); a file's local storage isn't imported.
    @discardableResult
    func importCookieFile(_ url: URL, into profileID: UUID) async throws -> ImportResult {
        let incoming = try CookieFile.read(url)
        guard !incoming.cookies.isEmpty else { throw ImportError.noCookies }
        for store in stores(of: profileID) { await Self.setCookies(incoming, in: store) }
        reloadProfile(profileID)
        return ImportResult(cookies: incoming.cookies.count)
    }

    /// Reloads every open card on a profile so its pages use the profile's new cookies.
    func reloadProfile(_ profileID: UUID) {
        for record in browsers where record.profile == profileID { tabs[record.id]?.webView.reload() }
    }

    var ids: Set<UUID> { Set(browsers.map(\.id)) }

    /// Puts the cards on `agents`' board: lines can reach them and agents get the browser tools.
    func attach(to agents: AgentStore) {
        let host = agents.host?.id
        boards[host] = Board(store: agents)
        agents.browserTools = BrowserTools(store: self, agents: agents)
        agents.elementSources[ElementKind.browser.rawValue] = { [weak self] in self?.elementInfos(on: host) ?? [] }
        agents.elementRemovers[ElementKind.browser.rawValue] = { [weak self] id in if self?.record(id) != nil { self?.remove(id) } }
        agents.elementMovers[ElementKind.browser.rawValue] = { [weak self] id, point in
            if let frame = self?.record(id)?.frame { self?.setFrame(CGRect(origin: point, size: frame.size), for: id, persist: true) }
        }
        agents.elementsChanged()
    }

    /// The cards as the core keeps them: lines reach them, and agents see them in `list_peers`.
    private func elementInfos(on host: UUID?) -> [ElementInfo] {
        browsers.filter { $0.host == host }.map { record in
            let element = BrowserElement(id: record.id, store: self)
            return ElementInfo(id: record.id, name: record.name, kind: ElementKind.browser.rawValue, detail: element.detail,
                               worktree: record.worktree, frame: record.frame, organization: record.organization)
        }
    }

    func browsers(in worktree: String, on host: UUID? = nil) -> [BrowserRecord] {
        let organization = agents()?.organizationID ?? OrganizationHome.defaultID
        return browsers.filter { $0.worktree == worktree && $0.organization == organization && $0.host == host }
    }

    func record(_ id: UUID) -> BrowserRecord? {
        browsers.first { $0.id == id }
    }

    /// The card's frame for a page shown at `scale` of its viewport.
    static func frame(for device: BrowserDevice, at origin: CGPoint, scale: CGFloat) -> CGRect {
        CGRect(x: origin.x, y: origin.y,
               width: (device.viewport.width * scale).rounded() + CardMetrics.inset * 2,
               height: (device.viewport.height * scale).rounded() + CardMetrics.titleHeight + CardMetrics.inset)
    }

    /// The scale a card shows its page at.
    static func scale(of record: BrowserRecord) -> CGFloat {
        CardMetrics.content(of: record.frame).width / record.device.viewport.width
    }

    /// The scale a new card shows its page at: actual size when it fits a laptop screen.
    static func initialScale(for device: BrowserDevice) -> CGFloat {
        min(1, 960 / device.viewport.width, 720 / device.viewport.height)
    }

    @discardableResult
    func add(_ device: BrowserDevice, to worktree: String, on host: UUID? = nil, at origin: CGPoint, organization: UUID? = nil,
             named name: String? = nil, url: String = "", profile: UUID = BrowserProfile.defaultID, frame: CGRect? = nil) -> BrowserRecord {
        let organization = organization ?? agents()?.organizationID ?? OrganizationHome.defaultID
        let trimmed = name?.trimmingCharacters(in: .whitespaces) ?? ""
        let siblings = browsers.filter { $0.worktree == worktree && $0.organization == organization && $0.host == host }
        let record = BrowserRecord(id: UUID(), worktree: worktree,
                                   name: Self.uniqueName(trimmed.isEmpty ? device.title : trimmed, among: siblings),
                                   device: device, url: url,
                                   frame: frame ?? Self.frame(for: device, at: origin, scale: Self.initialScale(for: device)),
                                   profile: profile, organization: organization, host: host)
        browsers.append(record)
        try? database?.saveBrowser(record)
        agents(host)?.elementsChanged()
        return record
    }

    func remove(_ id: UUID) {
        let agents = self.agents(record(id)?.host)
        agents?.dropConnections(touching: id)
        browsers.removeAll { $0.id == id }
        opening[id]?.cancel()
        opening[id] = nil
        pages[id] = nil
        closeTab(id)
        try? database?.deleteBrowser(id: id)
        agents?.elementsChanged()
    }

    func raise(_ id: UUID) {
        guard let index = browsers.firstIndex(where: { $0.id == id }), index != browsers.count - 1 else { return }
        browsers.append(browsers.remove(at: index))
    }

    func setFrame(_ frame: CGRect, for id: UUID, persist: Bool) {
        guard let index = browsers.firstIndex(where: { $0.id == id }) else { return }
        browsers[index].frame = frame
        if persist {
            try? database?.saveBrowser(browsers[index])
            agents(browsers[index].host)?.elementsChanged()
        }
    }

    /// Gives the card another device. The page moves to a new context with it, keeping its
    /// address, cookies and local storage; a card still named after its old device takes the new
    /// one's name.
    func setDevice(_ device: BrowserDevice, for id: UUID) {
        guard let index = browsers.firstIndex(where: { $0.id == id }), browsers[index].device != device else { return }
        let old = browsers[index]
        let scale = min(Self.scale(of: old), Self.initialScale(for: device))
        browsers[index].device = device
        browsers[index].frame = Self.frame(for: device, at: old.frame.origin, scale: scale)
        let named = old.name == old.device.title || old.name.range(of: "^\(NSRegularExpression.escapedPattern(for: old.device.title)) \\d+$",
                                                                     options: .regularExpression) != nil
        if named, device.title != old.device.title {
            browsers[index].name = Self.uniqueName(device.title, among: browsers(in: old.worktree, on: old.host).filter { $0.id != id })
        }
        try? database?.saveBrowser(browsers[index])
        agents(browsers[index].host)?.elementsChanged()
        reopenPage(id)
    }

    /// Opens the card's page anew (another device or profile), at the address it showed.
    private func reopenPage(_ id: UUID) {
        guard pages[id] != nil else { return }
        opening.removeValue(forKey: id)?.cancel()
        closeTab(id)
        pages[id] = nil
        show(id)
    }

    private static func uniqueName(_ base: String, among others: [BrowserRecord]) -> String {
        let taken = Set(others.map { $0.name.lowercased() })
        guard taken.contains(base.lowercased()) else { return base }
        var number = 2
        while taken.contains("\(base) \(number)".lowercased()) { number += 1 }
        return "\(base) \(number)"
    }

    // MARK: Pages

    /// Opens the card's page if it isn't open or opening.
    func show(_ id: UUID) {
        guard pages[id] == nil else { return }
        Task { try? await ready(id) }
    }

    /// Opens a page that failed or crashed again.
    func reopen(_ id: UUID) {
        guard case .failed = pages[id]?.phase else { return }
        closeTab(id)
        pages[id] = nil
        opening[id] = nil
        show(id)
    }

    /// Waits until the card's page is open, opening it if needed.
    func ready(_ id: UUID) async throws {
        if pages[id]?.phase == .open { return }
        if case .failed(let reason) = pages[id]?.phase { throw BrowserTab.Failure(message: reason) }
        if let task = opening[id] { return try await task.value }
        guard let record = record(id) else { throw BrowserTab.Failure(message: "This browser is no longer on the board.") }
        pages[id] = BrowserPage()
        onPageChange?(id)
        let task = Task { @MainActor in
            // A worktree on another host: its pages' localhost is that host's.
            let alias = record.host.map { HostProxy.alias(for: agents($0)?.host?.name ?? "") }
            let tab = BrowserTab(device: record.device, store: dataStore(record.profile, host: record.host), loopbackAlias: alias,
                                 artifacts: Self.folder.appendingPathComponent("\(id.uuidString)/screenshots", isDirectory: true))
            tabs[id] = tab
            tab.onState = { [weak self] url, title in self?.pageState(id, url: url, title: title) }
            tab.onCrash = { [weak self] in self?.crashed(id) }
            // The window server gives the window its context a moment after it is ordered in.
            for _ in 0..<40 where tab.contextID == nil { try await Task.sleep(for: .milliseconds(25)) }
            guard tabs[id] === tab, pages[id] != nil else { return }
            guard let context = tab.contextID else {
                closeTab(id)
                throw BrowserTab.Failure(message: L("The page couldn't be shown. Click to try again."))
            }
            pages[id]?.contextID = context
            pages[id]?.surface = tab.size
            pages[id]?.phase = .open
            resumeStream(id)
            // Queued now, so a tool that waited on `ready` runs after it, not before.
            if !record.url.isEmpty { tab.enqueue("navigate", ["url": record.url]) }
            if pages[id]?.url.isEmpty == true { pages[id]?.url = record.url }
            onPageChange?(id)
        }
        opening[id] = task
        // A reopen may have replaced this attempt meanwhile; leave the new one alone.
        defer { if opening[id] == task { opening[id] = nil } }
        do {
            try await task.value
        } catch {
            if pages[id] != nil, opening[id] == task {
                pages[id]?.phase = .failed(error.localizedDescription)
                onPageChange?(id)
                recoverStream(id)
            }
            throw error
        }
    }

    /// Goes to what the developer typed in the address field.
    func navigate(_ id: UUID, to address: String) {
        Task { _ = try? await call("navigate", on: id, ["url": address]) }
    }

    func go(_ action: String, on id: UUID) {
        Task { _ = try? await call("navigate", on: id, ["action": action]) }
    }

    /// Runs a browser tool (its name without `browser_`) on the card's page, opening it first.
    func call(_ method: String, on id: UUID, _ params: [String: Any]) async throws -> [String: Any] {
        try await ready(id)
        guard let tab = tabs[id] else { throw BrowserTab.Failure(message: "This browser is not open.") }
        return try await tab.call(method, params)
    }

    /// The developer's pointer and keys on the card, in page coordinates.
    func input(_ id: UUID, _ params: [String: Any]) {
        guard pages[id]?.phase == .open else { return }
        tabs[id]?.input(params)
    }

    /// The text selected on the card's page.
    func copySelection(_ id: UUID) async -> String? {
        guard pages[id]?.phase == .open else { return nil }
        return try? await tabs[id]?.webView.evaluateJavaScript("getSelection().toString()") as? String
    }

    // MARK: Tabs

    private func closeTab(_ id: UUID) {
        tabs.removeValue(forKey: id)?.close()
    }

    private func pageState(_ id: UUID, url: String, title: String) {
        guard pages[id] != nil else { return }
        pages[id]?.url = url
        pages[id]?.title = title
        if let index = browsers.firstIndex(where: { $0.id == id }), browsers[index].url != url, !url.isEmpty, url != "about:blank" {
            browsers[index].url = url
            try? database?.saveBrowser(browsers[index])
        }
        onPageChange?(id)
    }

    private func crashed(_ id: UUID) {
        guard pages[id] != nil else { return }
        closeTab(id)
        pages[id]?.phase = .failed(L("The page crashed. Click to reload it."))
        pages[id]?.contextID = nil
        recoverStream(id)
        onPageChange?(id)
    }

    /// What the card says over its page while it isn't showing one, or nil.
    func status(of id: UUID) -> String? {
        switch pages[id]?.phase {
        case .open: nil
        case .failed(let reason): reason
        case .opening, nil: L("Opening…")
        }
    }
}

/// A browser as the message bus sees it: reachable along lines, driven with the browser tools.
@MainActor
final class BrowserElement: BoardElement {
    let id: UUID
    private weak var store: BrowserStore?

    init(id: UUID, store: BrowserStore) {
        self.id = id
        self.store = store
    }

    var name: String { store?.record(id)?.name ?? "" }
    var kind: ElementKind { .browser }

    var detail: String? {
        guard let record = store?.record(id) else { return nil }
        let profile = store?.profile(record.profile)
        let suffix = profile.map { $0.isDefault ? "" : ", profile \($0.name)" } ?? ""
        return "\(record.device.title): \(record.device.summary)\(suffix)"
    }
}
