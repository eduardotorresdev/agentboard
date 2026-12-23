import ComposerKit
import AgentRuntime
import SwiftUI

@main
struct PhoneApp: App {
    @State private var account = Account()
    /// The launch screen's plain window color still covers the app; it hands over once drawn.
    @State private var launched = false

    init() { ComposerStyle.shared = .phone }

    var body: some Scene {
        WindowGroup {
            Group {
                if account.token == nil { SignInView(account: account) } else { BrowseView(account: account) }
            }
            .scaleEffect(launched ? 1 : 0.94)
            .overlay { if !launched { SplashView(done: $launched).transition(.opacity) } }
            .background(Theme.window)
            .preferredColorScheme(.dark)
            #if DEBUG
            .onAppear { account.logKey() }
            #endif
            .tint(Theme.accent)
        }
    }
}

/// GitHub's device flow: a code here, confirmed on any device.
#if DEBUG
/// Launch arguments that walk the app to a screen by themselves (`-name value`). Debug builds only.
enum DebugLaunch {
    static func value(_ name: String) -> String? { UserDefaults.standard.string(forKey: name) }
}
#endif

struct SignInView: View {
    let account: Account
    @State private var code: AccountServer.DeviceCode?
    @State private var error: String?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer()
            // The whole scene, clouds included, stays inside the margin.
            // The leftmost cloud starts 6 points into the frame: its edge lines up with the text.
            SkyBlob().padding(.leading, -6)
            Text("Sign in").font(Theme.Font.headline).tracking(Theme.Font.headlineTracking).foregroundStyle(Theme.ink)
            if let code {
                Text("Enter this code on GitHub, from any device.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                Text(code.user_code).font(Theme.Font.headline.monospaced()).foregroundStyle(Theme.deep)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("userCode")
                Button("Open GitHub") { if let url = URL(string: code.verification_uri) { openURL(url) } }
                    .buttonStyle(SolidButton())
                Text("Waiting for confirmation…").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            } else {
                Text("Use the GitHub account your hosts are signed in to.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                Button("Sign in with GitHub") { Task { await start() } }.buttonStyle(SolidButton())
            }
            if let error { Text(error).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface)
        #if DEBUG
        // `-autoSignIn YES`: asks for a device code at launch.
        .task { if UserDefaults.standard.bool(forKey: "autoSignIn"), code == nil { await start() } }
        #endif
    }

    private func start() async {
        error = nil
        do {
            let code = try await account.server.startLogin()
            withAnimation(.smooth) { self.code = code }
            var interval = UInt64(max(code.interval, 1))
            while true {
                try await Task.sleep(nanoseconds: interval * 1_000_000_000)
                switch try await account.server.poll(code.device_code) {
                case .pending: continue
                case .slowDown: interval += 5
                case .token(let token): return account.signedIn(token)
                case .failed(let why):
                    withAnimation(.smooth) { self.code = nil }
                    error = why == "expired" ? "The code expired. Try again." : "Sign-in was not confirmed."
                    return
                }
            }
        } catch {
            self.code = nil
            self.error = error.localizedDescription
        }
    }
}

/// This phone's key, for `agentboard trust` on a host.
struct Fingerprint: View {
    let account: Account

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("THIS PHONE'S KEY").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            Text(account.fingerprint).font(Theme.Font.mono).foregroundStyle(Theme.ink).textSelection(.enabled)
                .accessibilityIdentifier("fingerprint")
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// The account's hosts and their channels, shared by every screen.
@MainActor @Observable final class Hosts {
    private(set) var list: [Host] = []
    private(set) var links: [String: HostLink] = [:]
    var error: String?
    var loaded = false

    /// Starts from the last hosts seen, so screens fill before the server answers.
    init(cached: [Host] = []) { list = cached }

    func link(_ host: Host) -> HostLink {
        if let link = links[host.id.lowercased()] { return link }
        let link = HostLink(host: host)
        links[host.id.lowercased()] = link
        return link
    }

    func link(id: String) -> HostLink? { links[id.lowercased()] }

    /// The background time iOS lends so the channels outlive a short trip to another app.
    @ObservationIgnored private var lent: UIBackgroundTaskIdentifier = .invalid

    /// Off to another app: the channels stay open while iOS lets the app run (about 30 s),
    /// and close quietly when it stops.
    func background() {
        links.values.forEach { $0.background() }
        guard lent == .invalid else { return }
        lent = UIApplication.shared.beginBackgroundTask(withName: "Host channels") { [weak self] in
            MainActor.assumeIsolated {
                self?.links.values.forEach { $0.expire() }
                self?.endLent()
            }
        }
    }

    /// Back: open channels are kept, closed ones open again behind what the screens show.
    func foreground() {
        endLent()
        links.values.forEach { $0.resume() }
    }

    private func endLent() {
        guard lent != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lent)
        lent = .invalid
    }

    /// Every host on the account, the online ones connecting.
    func load(account: Account) async {
        do {
            let hosts = try await account.server.hosts()
            #if DEBUG
            DebugTerm.log("hosts: 200, \(hosts.count) hosts, \(hosts.filter(\.online).count) online")
            #endif
            withAnimation(.smooth) { list = hosts.sorted { ($0.online ? 0 : 1, $0.name) < ($1.online ? 0 : 1, $1.name) }; error = nil }
            // A link made from the cache holds the host's old addresses and key: made again from the fresh one.
            for host in hosts where links[host.id.lowercased()].map({ $0.host != host }) == true {
                links.removeValue(forKey: host.id.lowercased())?.disconnect()
            }
            for host in hosts where host.online { link(host).connect(account: account) }
        } catch let failure as AccountServer.ServerError where failure.status == 401 {
            #if DEBUG
            DebugTerm.log("hosts: 401")
            #endif
            account.signOut()
        } catch {
            self.error = error.localizedDescription
        }
        loaded = true
    }

    /// How many entries of Needs you are in a worktree, as the Mac's Needs you counts them.
    func waiting(in worktree: Worktree) -> Int {
        link(id: worktree.host)?.needsYou.filter { $0.card.worktree == worktree.path }.count ?? 0
    }

    /// The most pressing of an organization's agents, as the Mac switcher's dot: waiting for the
    /// user outranks crashed; nil when neither.
    func attention(in group: OrganizationGroup) -> CardStatus? {
        (group.projects.flatMap(\.worktrees) + group.workspaces).compactMap { worktree -> CardStatus? in
            guard let link = link(id: worktree.host) else { return nil }
            return link.cards.filter { $0.worktree == worktree.path && $0.runner == nil }.map(link.status(of:))
                .filter { $0 == .waiting || $0 == .crashed }.max()
        }.max()
    }

    /// Every agent in Needs you now, on any host: in its terminal or on a decision.
    var waitingAgents: [(link: HostLink, card: Card)] {
        links.values.flatMap { link in
            var seen = Set<UUID>()
            return link.needsYou.filter { seen.insert($0.card.id).inserted }.map { (link: link, card: $0.card) }
        }
    }

    /// A link's phase, as the browsing screens see it.
    func phase(_ link: HostLink?) -> HostLink.Phase? {
        #if DEBUG
        // `-forceHostState pending|failed`: shows every host so, for screenshots of those rows.
        switch DebugLaunch.value("forceHostState") {
        case "pending": return .pending(trusted: 0)
        case "failed": return .failed("Forced")
        case "offline": return nil
        default: break
        }
        #endif
        return link?.phase
    }

    /// What a host's worktrees can do right now, in a few words.
    func state(_ host: Host) -> (text: String, color: Color) {
        switch phase(links[host.id.lowercased()]) {
        case .connected: ("Online", Theme.accent)
        case .pending: ("Waiting for trust", Theme.deep)
        case .failed: ("Unreachable", Theme.inkMuted)
        case .connecting: host.online ? ("Connecting", Theme.inkMuted) : ("Offline", Theme.inkMuted)
        case nil: ("Offline", Theme.inkMuted)
        }
    }
}

enum Route: Hashable { case hosts }

/// The in-app banner for an agent that starts waiting for the user while they look elsewhere.
enum WaitingBanner {
    /// The terminal on screen, if any: its agent waiting needs no banner.
    @MainActor static var viewing: UUID?
    /// The board on screen, if any: its agents' balloons already show there.
    @MainActor static var board: Worktree?

    /// The agents that started waiting since `before`, but those on screen (`shown`).
    static func arrived(before: Set<UUID>, now: Set<UUID>, shown: Set<UUID>) -> [UUID] {
        now.subtracting(before).subtracting(shown).sorted { $0.uuidString < $1.uuidString }
    }

    /// Of `waiting`, the agents the user already sees: the open terminal's, and every one on the open board.
    @MainActor static func shown(_ waiting: [(link: HostLink, card: Card)]) -> Set<UUID> {
        Set(waiting.filter { $0.card.id == viewing || onBoard(card: $0.card.worktree, host: $0.link.host.id, board) }.map(\.card.id))
    }

    /// Whether a card in folder `card` on `host` belongs to `board`.
    static func onBoard(card: String, host: String, _ board: Worktree?) -> Bool {
        guard let board else { return false }
        return board.path == card && board.host.lowercased() == host.lowercased()
    }
}

/// The root, as the Mac's sidebar: an organization, its projects, each project's worktrees from
/// any host.
struct BrowseView: View {
    let account: Account
    @State private var hosts: Hosts
    @State private var groups: [OrganizationGroup]
    /// What the last full browse found, saved for the next launch.
    @State private var found: Browse
    /// The organization on screen, kept across launches.
    @AppStorage("selectedOrganization") private var selected: String?
    @State private var path = NavigationPath()
    /// Only the newest load lands: an older one finishing late would put back what it saw.
    @State private var loads = 0
    @State private var banner: (card: Card, link: HostLink, more: Int)?
    @State private var makingWorkspace = false
    /// The organization being named: a new one (nil id) or one being renamed.
    @State private var naming: (id: UUID?, name: String)?
    @State private var organizationError: String?
    @State private var workspaceError: String?
    @State private var query = ""
    @Environment(\.scenePhase) private var scenePhase

    init(account: Account) {
        self.account = account
        let cached = BrowseCache.load()
        _hosts = State(initialValue: Hosts(cached: cached?.hosts ?? []))
        _found = State(initialValue: cached?.browse ?? Browse())
        _groups = State(initialValue: OrganizationGroup.group(cached?.browse ?? Browse()))
    }

    private var current: OrganizationGroup? { groups.first { $0.id == selected } ?? groups.first }
    /// Changes whenever a host connects, drops or is asked to trust.
    private var phases: String { hosts.links.values.map { "\($0.host.id)\($0.phase)" }.sorted().joined() }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                // As the Mac's bar: every organization's avatar, even when there is only one.
                if !groups.isEmpty {
                    chips
                        .alert(naming?.id == nil ? "New organization" : "Rename organization",
                               isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
                            TextField("Name", text: Binding(get: { naming?.name ?? "" }, set: { naming?.name = $0 }))
                            Button("Cancel", role: .cancel) { naming = nil }
                            Button(naming?.id == nil ? "Create" : "Save") {
                                guard let naming, OrganizationEdit.clean(naming.name) != nil else { return }
                                Task { await saveOrganization(naming.id, name: naming.name) }
                            }
                        } message: {
                            Text(naming?.id == nil ? "Its agents get their own sign-ins, apart from your other organizations." : "")
                        }
                    if let organizationError {
                        Text(organizationError).font(Theme.Font.caption).foregroundStyle(Theme.danger).padding(.horizontal, 16)
                    }
                }
                if let error = hosts.error {
                    Text(error).font(Theme.Font.caption).foregroundStyle(Theme.danger).padding(.horizontal, 16).frame(maxWidth: .infinity, alignment: .leading)
                }
                if !query.trimmingCharacters(in: .whitespaces).isEmpty, let current {
                    SearchResults(results: SearchIndex.results(SearchEntry.all(in: current, hosts: hosts), query: query))
                } else if groups.isEmpty {
                    ScrollView {
                        Group {
                            if hosts.loaded {
                                Text(hosts.list.isEmpty ? "No hosts on this account yet." : "No projects on your hosts yet.")
                                    .font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                            } else {
                                ProgressView().frame(maxWidth: .infinity).padding(40)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                    }
                } else {
                    // A page per organization, in the Mac's order: swiping sideways moves between them.
                    TabView(selection: Binding(get: { current?.id ?? "" }, set: { id in withAnimation(.snappy) { selected = id } })) {
                        ForEach(groups) { group in
                            ScrollView { projects(of: group).padding(16) }.tag(group.id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
                ComputeStrip(hosts: hosts, organization: current?.organization.id)
            }
            .background(Theme.canvas)
            // No large title: the selected organization chip already says where you are.
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Agents, cards, worktrees")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    NavigationLink(value: Route.hosts) { Image(systemName: "desktopcomputer") }.accessibilityLabel("Compute")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("Sign out", role: .destructive) { account.signOut() }
                    } label: { Image(systemName: "person.crop.circle") }
                    .accessibilityLabel("Account")
                }
            }
            .refreshable { await reload() }
            // Inactive (a notification pulled down, the app switcher) changes nothing.
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { ComposerDrafts.flush(); hosts.background() } else if phase == .active { hosts.foreground() }
            }
            .task { await reload() }
            .task(id: phases) { await browse() }
            .navigationDestination(for: Route.self) { _ in HostsView(account: account, hosts: hosts, organization: current?.organization.id) }
            .navigationDestination(for: OrganizationGroup.Project.self) { ProjectView(project: $0, hosts: hosts) }
            .navigationDestination(for: Host.self) { host in WorktreesView(account: account, link: hosts.link(host), path: $path) }
            .navigationDestination(for: Worktree.self) { worktree in
                if let link = hosts.link(id: worktree.host) { CanvasView(link: link, worktree: worktree) }
            }
        }
        .onChange(of: Set(hosts.waitingAgents.map(\.card.id))) { before, now in
            let arrived = WaitingBanner.arrived(before: before, now: now, shown: WaitingBanner.shown(hosts.waitingAgents))
            guard let first = arrived.first, let found = hosts.waitingAgents.first(where: { $0.card.id == first }) else { return }
            withAnimation(.snappy) { banner = (found.card, found.link, arrived.count - 1) }
            #if DEBUG
            DebugTerm.log("banner: \(found.card.name), board open: \(WaitingBanner.board?.path ?? "none")")
            #endif
            Task {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                if banner?.card.id == first { withAnimation(.snappy) { banner = nil } }
            }
        }
        // A banner shown before its board opened goes once the board is on screen.
        .onChange(of: path.count) {
            Task { @MainActor in
                if let shown = banner, WaitingBanner.shown(hosts.waitingAgents).contains(shown.card.id) { withAnimation(.snappy) { banner = nil } }
            }
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: DebugTerm.leaveBoard)) { _ in path = NavigationPath() }
        #endif
        .overlay(alignment: .top) {
            if let banner {
                Button {
                    path.append(Worktree(path: banner.card.worktree, host: banner.link.host.id.lowercased()))
                    withAnimation(.snappy) { self.banner = nil }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "hand.raised.fill").font(Theme.Font.label)
                        VStack(alignment: .leading, spacing: 2) {
                            let asks = banner.link.attention.contains { $0.id == banner.card.id && !($0.questions ?? []).isEmpty }
                            Text(asks ? "\(banner.card.name) has a question for you" : "\(banner.card.name) is waiting for you").font(Theme.Font.heading)
                            Text(banner.more == 0 ? "Tap to open its board." : "And \(banner.more) more. Tap to open its board.")
                                .font(Theme.Font.caption)
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(Theme.onYou)
                    .padding(14)
                    .background(Theme.you, in: RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .transition(.move(edge: .top).combined(with: .opacity))
                .accessibilityIdentifier("waitingBanner")
            }
        }
    }

    /// A connected Mac: where organizations are made and renamed.
    private var organizationMaker: HostLink? {
        hosts.list.lazy.filter { $0.online && $0.isMac }.compactMap { hosts.link(id: $0.id) }.first { $0.phase == .connected }
    }

    private func saveOrganization(_ id: UUID?, name: String) async {
        guard let link = organizationMaker else { return }
        let id = id ?? UUID()
        // A new one takes the next palette color, as on the Mac.
        let color = groups.first { $0.organization.id == id }?.organization.color ?? groups.count % Avatar.palette.count
        guard await OrganizationEdit.save(id, name: name, color: color, on: link) else {
            withAnimation(.smooth) { organizationError = "Couldn't save the organization on \(link.host.name)." }
            return
        }
        organizationError = nil
        // The Mac writes its catalog after it reloads: look again once it has.
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        await browse()
        if groups.contains(where: { $0.organization.id == id }) { withAnimation(.snappy) { selected = id.uuidString } }
    }

    private var chips: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(groups) { group in
                        let on = group.id == current?.id
                        Button { withAnimation(.snappy) { selected = group.id } } label: {
                            HStack(spacing: 8) {
                                Avatar(organization: group.organization, size: 28)
                                    .overlay(alignment: .topTrailing) {
                                        // Another organization with an agent waiting or crashed, as the Mac's switcher.
                                        if !on, let status = hosts.attention(in: group), let mark = status.pill?.fill {
                                            Circle().fill(mark).frame(width: 9, height: 9)
                                                .padding(2).background(Theme.surface, in: .circle)
                                                .offset(x: 4, y: -4)
                                                .transition(.scale.combined(with: .opacity))
                                                .accessibilityLabel(status.label)
                                        }
                                    }
                                Text(group.organization.name).font(Theme.Font.label).foregroundStyle(on ? Theme.deep : Theme.ink)
                            }
                            .padding(.leading, 6).padding(.trailing, 12).padding(.vertical, 6)
                            .background(on ? Theme.accentSoft : Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                        .contextMenu {
                            if organizationMaker != nil, let id = group.organization.id {
                                Button { naming = (id, group.organization.name) } label: { Label("Rename", systemImage: "pencil") }
                            }
                        }
                        .id(group.id)
                    }
                    if organizationMaker != nil {
                        Button { naming = (nil, "") } label: {
                            Image(systemName: "plus").font(Theme.Font.label).foregroundStyle(Theme.ink)
                                .frame(width: 40, height: 40)
                                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("New organization")
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.vertical, 8)
            .onChange(of: current?.id, initial: true) { _, id in
                guard let id else { return }
                withAnimation(.snappy) { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    @ViewBuilder private func projects(of group: OrganizationGroup) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HomeHeader(group: group, hosts: hosts).padding(.bottom, 14)
            Text("PROJECTS").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            ForEach(group.projects) { project in
                let waiting = project.worktrees.reduce(0) { $0 + hosts.waiting(in: $1) }
                NavigationLink(value: project) {
                    ListRow(title: project.name, detail: project.workspaces.count == 1 ? "1 workspace" : "\(project.workspaces.count) workspaces",
                            state: waiting == 0 ? nil : ("\(waiting) waiting for you", Theme.you), tile: true)
                }
            }
            if group.projects.isEmpty {
                Text("No projects in this organization on your hosts yet.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
            }
            workspaces(of: group).padding(.top, 14)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The organization's workspaces of no project, and making a new one, as the Mac's sidebar.
    @ViewBuilder private func workspaces(of group: OrganizationGroup) -> some View {
        let maker = hosts.list.first { $0.online && $0.isMac && hosts.link(id: $0.id)?.phase == .connected }
        if !group.workspaces.isEmpty || maker != nil {
            HStack {
                Text("WORKSPACES").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
                Spacer()
                if let maker, let link = hosts.link(id: maker.id) {
                    Button {
                        Task { await makeWorkspace(on: link, in: group.organization.id ?? OrganizationHome.defaultID) }
                    } label: {
                        Label("New workspace", systemImage: LooseWorkspace.symbol).font(Theme.Font.label)
                    }
                    .buttonStyle(SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
                    .disabled(makingWorkspace)
                    .accessibilityHint("A folder of its own, outside any project, with no git: agents set it up as they need.")
                }
            }
            ForEach(group.workspaces) { worktree in
                let waiting = hosts.waiting(in: worktree)
                NavigationLink(value: worktree) {
                    HStack(spacing: 12) {
                        Image(systemName: LooseWorkspace.symbol)
                            .font(Theme.Font.caption.weight(.bold)).foregroundStyle(Theme.onDeep)
                            .frame(width: ProjectTile.size, height: ProjectTile.size)
                            .background(Theme.deep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(worktree.title).font(Theme.Font.title).foregroundStyle(Theme.ink)
                            if waiting > 0 { Text("\(waiting) waiting for you").font(Theme.Font.caption).foregroundStyle(Theme.you) }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").font(Theme.Font.label).foregroundStyle(Theme.inkMuted)
                    }
                    .padding(14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
            }
            if let workspaceError {
                Text(workspaceError).font(Theme.Font.caption).foregroundStyle(Theme.danger)
            }
        }
    }

    private func makeWorkspace(on link: HostLink, in organization: UUID) async {
        makingWorkspace = true
        defer { makingWorkspace = false }
        guard let folder = await LooseWorkspace.make(on: link, organization: organization) else {
            withAnimation(.smooth) { workspaceError = "Couldn't make the workspace on \(link.host.name)." }
            return
        }
        workspaceError = nil
        let worktree = Worktree(path: folder, organization: organization, host: link.host.id.lowercased(), listedLoose: true)
        path.append(worktree)
        await browse()
    }

    private func reload() async {
        await hosts.load(account: account)
        await browse()
        #if DEBUG
        // `-openHost <id>` / `-openProject <name>`: straight there, for screenshots nobody taps through.
        if path.isEmpty, let id = DebugLaunch.value("openHost"), let host = hosts.list.first(where: { $0.id.lowercased() == id.lowercased() }) {
            path.append(host)
        }
        #endif
    }

    private func browse() async {
        let catalog: any CatalogSource = AccountCatalog(server: account.server)
        let links = hosts.list.map(hosts.link)
        loads += 1
        let load = loads
        let next = await catalog.browse(links)
        guard load == loads else { return }
        // A host still connecting would only give the catalog's list: keep what is shown until it answers.
        let settled = !links.contains { $0.host.online && $0.phase == .connecting }
        guard let browse = self.found.updated(with: next, settled: settled) else { return }
        let found = OrganizationGroup.group(browse)
        if found != groups { withAnimation(.smooth) { groups = found } }
        if browse != self.found { self.found = browse; BrowseCache.save(.init(hosts: hosts.list, browse: browse)) }
        #if DEBUG
        if let name = DebugLaunch.value("openProject"), let project = found.flatMap(\.projects).first(where: { $0.name == name }) {
            if path.isEmpty { path.append(project) }
            // `-openProjectWorktree YES`: on into its first worktree once its host is connected.
            if path.count == 1, UserDefaults.standard.bool(forKey: "openProjectWorktree"), let worktree = project.worktrees.first,
               hosts.link(id: worktree.host)?.phase == .connected {
                path.append(worktree)
            }
        }
        #endif
    }
}

/// An organization's avatar: its initial on its palette color, as on the Mac.
struct Avatar: View {
    let organization: Organization
    let size: CGFloat
    /// The Mac's palette (OrganizationAvatar); each initial passes AA on its fill.
    static let palette: [(fill: Color, ink: Color)] = [
        (Theme.accent, Theme.onAccent), (Theme.deep, Theme.onDeep), (Theme.accentTint, Theme.deep), (Theme.ink, Theme.window),
    ]

    var body: some View {
        if let data = organization.image, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFill().frame(width: size, height: size).clipShape(.circle)
        } else {
            let colors = Self.palette[abs(organization.color) % Self.palette.count]
            Text(organization.name.first.map { String($0).uppercased() } ?? "?")
                .font(.system(size: size * 0.48, weight: .bold, design: .rounded))
                .foregroundStyle(colors.ink)
                .frame(width: size, height: size)
                .background(colors.fill, in: .circle)
        }
    }
}

/// A project's worktrees, from every host, each with its host's name and state.
struct ProjectView: View {
    let project: OrganizationGroup.Project
    let hosts: Hosts
    @State private var removed: Set<String> = []
    @State private var busy: Set<String> = []
    @State private var pendingRemoval: PendingRemoval?
    @State private var problem: String?
    @State private var templates: [CanvasTemplate] = []

    /// A worktree with work that removing it would lose, and how much.
    struct PendingRemoval: Identifiable {
        let worktree: Worktree
        let changed: Int
        let unpushed: Int
        var id: String { worktree.id }
        var warning: String {
            [changed > 0 ? "\(changed) changed file\(changed == 1 ? "" : "s")" : nil,
             unpushed > 0 ? "\(unpushed) commit\(unpushed == 1 ? "" : "s") not pushed" : nil]
                .compactMap { $0 }.joined(separator: " and ") + " would be lost."
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("WORKSPACES").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
                if let problem { Text(problem).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
                ForEach(project.workspaces.filter { !removed.contains($0.id) }) { worktree in
                    let link = hosts.link(id: worktree.host)
                    let state = busy.contains(worktree.id) ? ("Working…", Theme.accentText) : link.map { hosts.state($0.host) } ?? ("Offline", Theme.inkMuted)
                    let row = ListRow(title: worktree.title, detail: link?.host.name, state: state)
                    switch hosts.phase(link) {
                    case .connected:
                        if let link {
                            NavigationLink(value: worktree) { row }
                                .contextMenu { actions(worktree, on: link) }
                        }
                    // Opens the host's screen, which says how to trust this phone.
                    case .pending: if let link { NavigationLink(value: link.host) { row } }
                    default: row.opacity(0.6)
                    }
                }
            }
            .padding(16)
        }
        .background(Theme.canvas)
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            // The Mac keeps a project's templates under its own checkout's path.
            guard let main = project.worktrees.first(where: \.isMain), let link = hosts.link(id: main.host), link.phase == .connected else { return }
            templates = await CanvasTemplate.list(project: main.path, on: link)
        }
        .confirmationDialog(pendingRemoval.map { "Remove \($0.worktree.title)?" } ?? "",
                            isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                            titleVisibility: .visible, presenting: pendingRemoval) { removal in
            Button("Commit and Push") { commitPushAndRemove(removal.worktree) }
            Button("Remove", role: .destructive) { remove(removal.worktree, force: true) }
            Button("Cancel", role: .cancel) {}
        } message: { removal in
            Text(removal.warning)
        }
    }

    /// As the Mac's sidebar menu: pull the branch, or remove the worktree (the project's own
    /// checkout stays).
    @ViewBuilder private func actions(_ worktree: Worktree, on link: HostLink) -> some View {
        Button { run(worktree) { _ = try await link.ask("git.pull", ["worktree": worktree.path]) } } label: {
            Label("Pull", systemImage: "arrow.down.circle")
        }
        if !templates.isEmpty {
            Menu {
                ForEach(templates) { template in
                    Button { template.apply(to: worktree.path, organization: worktree.organization, on: link) } label: {
                        Text(template.title)
                        Text(template.summary)
                    }
                }
            } label: { Label("Lay Out Template", systemImage: "square.grid.2x2") }
        }
        if !worktree.isMain, repository(of: worktree) != nil {
            Button(role: .destructive) { requestRemoval(of: worktree, on: link) } label: {
                Label("Remove Workspace", systemImage: "trash")
            }
        }
    }

    /// The project's own checkout on the worktree's host: where git removes it from.
    private func repository(of worktree: Worktree) -> String? {
        project.worktrees.first { $0.isMain && $0.host == worktree.host }?.path
    }

    /// Removes right away when nothing would be lost; otherwise asks first.
    private func requestRemoval(of worktree: Worktree, on link: HostLink) {
        run(worktree) {
            let work = try await link.ask("worktree.pendingWork", ["worktree": worktree.path])
            let changed = work["changedFiles"] as? Int ?? 0, unpushed = work["unpushedCommits"] as? Int ?? 0
            if changed == 0 && unpushed == 0 {
                try await removeNow(worktree, on: link, force: false)
            } else {
                pendingRemoval = PendingRemoval(worktree: worktree, changed: changed, unpushed: unpushed)
            }
        }
    }

    private func remove(_ worktree: Worktree, force: Bool) {
        guard let link = hosts.link(id: worktree.host) else { return }
        run(worktree) { try await removeNow(worktree, on: link, force: force) }
    }

    private func commitPushAndRemove(_ worktree: Worktree) {
        guard let link = hosts.link(id: worktree.host) else { return }
        run(worktree) {
            _ = try await link.ask("git.commitAndPush", ["worktree": worktree.path, "message": "Save work before removing the worktree"])
            try await removeNow(worktree, on: link, force: false)
        }
    }

    private func removeNow(_ worktree: Worktree, on link: HostLink, force: Bool) async throws {
        guard let repository = repository(of: worktree) else { return }
        _ = try await link.ask("worktree.remove", ["project": repository, "worktree": worktree.path, "force": force])
        withAnimation(.smooth) { _ = removed.insert(worktree.id) }
    }

    /// Runs `work` for `worktree`, its row saying so meanwhile; git's own words show when it fails.
    private func run(_ worktree: Worktree, _ work: @escaping () async throws -> Void) {
        problem = nil
        busy.insert(worktree.id)
        Task {
            do { try await work() } catch { problem = error.localizedDescription }
            busy.remove(worktree.id)
        }
    }
}

/// Compute, as the Mac's menu of it: each host's state, health and what it uses (each opens its
/// worktrees), the agents' plan usage, and how hosts recognize this phone.
struct HostsView: View {
    let account: Account
    let hosts: Hosts
    let organization: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !hosts.list.isEmpty { ComputeHosts(hosts: hosts) }
                AgentUsageBlock(link: hosts.list.lazy.compactMap { hosts.link(id: $0.id) }.first { $0.phase == .connected }, organization: organization)
                if hosts.list.isEmpty, hosts.error == nil {
                    Text("No hosts on this account yet.").font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                }
                Fingerprint(account: account).padding(.top, 12)
            }
            .padding(16)
        }
        .background(Theme.canvas)
        .navigationTitle("Compute")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await hosts.load(account: account) }
    }
}

/// A tappable row: a title, a caption, and optionally a state after it.
struct ListRow: View {
    let title: String
    let detail: String?
    var state: (text: String, color: Color)? = nil
    var fill: Color = Theme.surface
    /// Shows the project's letter tile before the title, as the Mac's sidebar.
    var tile = false

    var body: some View {
        HStack(spacing: 12) {
            if tile { ProjectTile(name: title) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Theme.Font.title).foregroundStyle(Theme.ink)
                HStack(spacing: 6) {
                    if let detail, !detail.isEmpty { Text(detail).foregroundStyle(Theme.inkMuted) }
                    if let state { Text(state.text).foregroundStyle(state.color) }
                }
                .font(Theme.Font.caption)
            }
            Spacer()
            Image(systemName: "chevron.right").font(Theme.Font.label).foregroundStyle(Theme.inkMuted)
        }
        .padding(14)
        .background(fill, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// The computers asking to use a host, and the others it trusts, as the Mac's host dialog: each
/// approved or forgotten with a second tap.
struct Computers: View {
    let account: Account
    let link: HostLink
    @State private var boards: HostBoards?
    @State private var confirming: String?

    var body: some View {
        if let boards, !(boards.pending.isEmpty && boards.trusted.allSatisfy { $0.key == account.publicKeyBase64 }) {
            VStack(alignment: .leading, spacing: 8) {
                Text("COMPUTERS").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
                ForEach(boards.pending) { board in
                    row(board, caption: "Wants to use \(link.host.name). The same fingerprint shows on that computer, under Compute.",
                        action: "Approve", prominent: true)
                }
                ForEach(boards.trusted.filter { $0.key != account.publicKeyBase64 }) { board in
                    row(board, caption: "Stops reaching \(link.host.name) until approved again.", action: "Forget", prominent: false)
                }
            }
        }
        Color.clear.frame(height: 0).task(id: "\(link.host.id)-\(link.phase)") {
            if link.phase == .connected { boards = await link.listBoards(account: account) }
        }
    }

    private func row(_ board: HostBoards.Board, caption: String, action: String, prominent: Bool) -> some View {
        let id = action + board.key
        return VStack(alignment: .leading, spacing: 8) {
            Text(board.name.isEmpty ? "Unnamed computer" : board.name).font(Theme.Font.title).foregroundStyle(Theme.ink)
            Text(board.fingerprint).font(Theme.Font.mono).foregroundStyle(Theme.deep).textSelection(.enabled)
            Text(caption).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            Button(confirming == id ? "\(action)? Tap again" : action) {
                guard confirming == id else { return withAnimation(.snappy) { confirming = id } }
                confirming = nil
                Task {
                    _ = await link.changeBoard(board.key, forget: !prominent, account: account)
                    boards = await link.listBoards(account: account)
                }
            }
            .buttonStyle(prominent ? SolidButton() : SolidButton(fill: Theme.surfaceDeep, text: Theme.ink))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }
}

/// A host's worktrees, and Needs you first.
struct WorktreesView: View {
    let account: Account
    let link: HostLink
    @Binding var path: NavigationPath
    @State private var worktrees: [Worktree] = []
    /// What the alert is asking for: a new project, a clone, or a branch of the project at that path.
    enum Making: Equatable { case project, clone, worktree(of: String) }
    @State private var making: Making?
    @State private var draft = ""
    @State private var name = ""
    @State private var busy = false
    @State private var refused: String?

    /// Each project's main worktree: git lists it first.
    private var projects: [Worktree] {
        var seen = Set<String>()
        return worktrees.filter { !$0.project.isEmpty && seen.insert($0.project).inserted }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                switch link.phase {
                case .connecting:
                    ProgressView().frame(maxWidth: .infinity).padding(40)
                case .pending(let trusted):
                    VStack(alignment: .leading, spacing: 8) {
                        Text("This host doesn't trust this phone yet").font(Theme.Font.title).foregroundStyle(Theme.ink)
                        Text(trusted == 0 ? "On the host, run:" : "On the host, or from a computer it trusts, run:")
                            .font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                        Text("agentboard trust \(account.publicKeyBase64)").font(Theme.Font.caption.monospaced())
                            .foregroundStyle(Theme.ink).textSelection(.enabled)
                        Text("Or approve it from a computer this host already trusts: it lists this phone as waiting.")
                            .font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                        Button("Try again") { link.connect(account: account) }.buttonStyle(SolidButton())
                    }
                    Fingerprint(account: account)
                case .failed(let why):
                    Text(why).font(Theme.Font.body).foregroundStyle(Theme.danger)
                    Button("Try again") { link.connect(account: account) }.buttonStyle(SolidButton())
                case .connected:
                    let waiting = link.needsYou
                    if !waiting.isEmpty {
                        Text("NEEDS YOU").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.you)
                        ForEach(waiting) { item in
                            let folder = (item.card.worktree as NSString).lastPathComponent
                            NavigationLink(value: item.card) {
                                ListRow(title: item.card.name, detail: item.decisions ? "Decision · \(folder)" : folder, fill: Theme.accentSoft)
                            }
                        }
                    }
                    if busy, let line = link.makingLine {
                        Text(line).font(Theme.Font.caption.monospaced()).foregroundStyle(Theme.inkMuted).lineLimit(1).truncationMode(.middle)
                    }
                    Text("WORKTREES").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted).padding(.top, 8)
                    ForEach(worktrees) { worktree in
                        NavigationLink(value: worktree) {
                            ListRow(title: worktree.title, detail: worktree.project)
                        }
                    }
                    Computers(account: account, link: link).padding(.top, 14)
                    HostSkillsSync(link: link).padding(.top, 14)
                }
            }
            .padding(16)
        }
        .background(Theme.canvas)
        .navigationTitle(link.host.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: Card.self) { TerminalPage(link: link, card: $0) }
        .toolbar {
            if link.phase == .connected {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { draft = ""; making = .project } label: {
                            Text("New project")
                            Text("An empty repository on this host, with a first commit.")
                        }
                        Button { draft = ""; name = ""; making = .clone } label: {
                            Text("Clone a repository")
                            Text("Copies one from an https or ssh address.")
                        }
                        if !projects.isEmpty {
                            Section("New worktree") {
                                ForEach(projects) { project in
                                    Button { draft = ""; making = .worktree(of: project.path) } label: {
                                        Text(project.project)
                                        Text("A new branch of this project, in its own folder.")
                                    }
                                }
                            }
                        }
                    } label: { if busy { ProgressView() } else { Image(systemName: "plus") } }
                    .disabled(busy)
                    .accessibilityLabel("Create")
                }
            }
        }
        .alert(making == .project ? "New project" : making == .clone ? "Clone a repository" : "New worktree",
               isPresented: Binding(get: { making != nil }, set: { if !$0 { making = nil } })) {
            TextField(making == .project ? "Name" : making == .clone ? "https://… or git@…" : "Branch", text: $draft)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if making == .clone {
                TextField("Name (optional)", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled()
            }
            Button("Create") { if let making { Task { await create(making, draft) } } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(making == .project ? "Made in the host's projects folder." : making == .clone ? "Named after the repository unless you give a name." : "A branch name, like feature/login.")
        }
        .alert("Couldn't create it", isPresented: Binding(get: { refused != nil }, set: { if !$0 { refused = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(refused ?? "") }
        .task { if link.phase != .connected { link.connect(account: account) } }
        .task(id: link.phase) {
            guard link.phase == .connected else { return }
            let catalog = AccountCatalog(server: account.server)
            let found = await catalog.worktrees(on: link, document: try? await catalog.document())
            // The order the organization screen uses: the Mac's places, then the last one shown.
            let list = OrganizationGroup.group(Browse(worktrees: Browse(worktrees: worktrees).reconciled(Browse(worktrees: found)).worktrees))
                .flatMap(\.projects).flatMap(\.worktrees)
            if list != worktrees { withAnimation(.smooth) { worktrees = list } }
            #if DEBUG
            // `-openWorktree <path>` and `-openCard <uuid>`, once. `agent` for either: the first
            // agent card's worktree, or that card.
            if path.count == 1 {
                let agent = link.cards.first { $0.runner == nil }
                if var wanted = DebugLaunch.value("openWorktree") {
                    if wanted == "agent", let agent { wanted = agent.worktree }
                    path.append(list.first { $0.path == wanted } ?? Worktree(path: wanted, host: link.host.id.lowercased()))
                }
                let wanted = DebugLaunch.value("openCard")
                if let card = wanted == "agent" ? agent : link.cards.first(where: { $0.id == wanted.flatMap(UUID.init) }) {
                    path.append(card)
                }
            }
            #endif
        }
    }

    /// Asks the host's core, then opens what it made.
    private func create(_ making: Making, _ text: String) async {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        busy = true
        let made = await link.create { id in
            switch making {
            case .project: BoardSay.createProject(id, name: text, clone: nil)
            case .clone: BoardSay.createProject(id, name: name.isEmpty ? nil : name, clone: text)
            case .worktree(let project): BoardSay.createWorktree(id, project: project, branch: text)
            }
        }
        busy = false
        guard let made = made.path else { return refused = made.error ?? "The host didn't say why." }
        var project = (made as NSString).lastPathComponent
        if case .worktree(let of) = making { project = worktrees.first { $0.path == of }?.project ?? project }
        let worktree = Worktree(path: made, branch: making == .project || making == .clone ? nil : text, project: project,
                                host: link.host.id.lowercased())
        withAnimation(.smooth) { if !worktrees.contains(worktree) { worktrees.append(worktree) } }
        path.append(worktree)
    }
}

/// A project's mark, as on the Mac (`ProjectTile` in the sidebar): its first letter on a color
/// picked from its name, the same color on both.
struct ProjectTile: View {
    let name: String
    static let size: CGFloat = 28

    /// The Mac's palette (Sidebar's ProjectTile); each initial passes AA on its fill, never red, which means an error.
    private static let palette: [(fill: Color, ink: Color)] = [
        (Theme.accent, Theme.onAccent), (Theme.deep, Theme.onDeep), (Theme.accentTint, Theme.deep), (Theme.surfaceDeep, Theme.ink),
    ]

    /// Stable across launches, unlike `hashValue`; the Mac's formula.
    static func colorIndex(for name: String) -> Int {
        Int(name.unicodeScalars.reduce(UInt32(5381)) { ($0 &* 33) &+ $1.value } % UInt32(palette.count))
    }

    var body: some View {
        Text(name.first(where: { $0.isLetter || $0.isNumber }).map { String($0).uppercased() } ?? "•")
            .font(Theme.Font.label)
            .foregroundStyle(Self.palette[Self.colorIndex(for: name)].ink)
            .frame(width: Self.size, height: Self.size)
            .background(Self.palette[Self.colorIndex(for: name)].fill, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .accessibilityHidden(true)
    }
}
