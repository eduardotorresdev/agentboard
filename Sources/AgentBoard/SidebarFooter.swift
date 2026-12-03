import AgentRuntime
import AppKit
import Charts
import Orchestration
import SwiftUI

/// The sidebar's foot: caffeinate and zen, what the board uses on this Mac, the computers,
/// and what is left of the agents' plan.
struct SidebarFooter: View {
    let hosts: HostStores
    let projects: ProjectStore
    let board: BoardController
    let organization: UUID

    var body: some View {
        VStack(spacing: 8) {
            UpdateButton()
            HStack(spacing: 8) {
                CaffeinateButton()
                ZenButton(board: board).frame(width: 86)
            }
            AppGauges(agents: hosts.local, projects: projects)
            HostsControl(hosts: hosts)
            AgentUsageBlock(organization: organization)
        }
    }
}

/// A footer block's shape: soft continuous corners.
private let blockShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)

/// Keeps the Mac awake. Its fill is its state: the coffee pack's maroon while on, a plain control while off.
private struct CaffeinateButton: View {
    private let caffeinate = Caffeinate.shared
    @State private var isHovered = false
    private static let on = Bundle.module.image(forResource: "CaffeinateOn")
    private static let off = Bundle.module.image(forResource: "CaffeinateOff")

    var body: some View {
        let isOn = caffeinate.isOn
        Button { withAnimation(.snappy(duration: 0.25)) { caffeinate.isOn.toggle() } } label: {
            HStack(spacing: 8) {
                (isOn ? Self.on : Self.off).map { Image(nsImage: $0).resizable().scaledToFit() }
                    .frame(width: 30, height: 30)
                    .accessibilityHidden(true)
                Text(isOn ? L("Caffeinated") : L("Relaxed"))
                    .font(Theme.Font.label)
                    .foregroundStyle(isOn ? Theme.onCaffeinate : Theme.ink)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(isOn ? Theme.caffeinate : isHovered ? Theme.surface : Theme.surfaceDeep, in: blockShape)
            .contentShape(blockShape)
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.snappy(duration: 0.15)) { isHovered = inside } }
        .help(isOn ? L("Caffeinate on: the Mac and its display stay awake. Click to let them sleep.")
            : L("Caffeinate: keeps the Mac and its display awake while agents work."))
        .accessibilityLabel(L("Caffeinate"))
        .accessibilityValue(isOn ? L("On") : L("Off"))
    }
}

/// A newer release is out: one click installs it and reopens the board with the agents still
/// running. Shows only while there is one (see AppUpdate).
private struct UpdateButton: View {
    private let update = AppUpdate.shared
    @State private var isHovered = false
    @State private var checking = false
    @State private var upToDate = false

    var body: some View {
        let state = update.state
        if state == .idle, AppUpdate.checks {
            // Checks now and, when there is a newer release, installs it straight away.
            Button {
                checking = true
                Task {
                    await update.check()
                    checking = false
                    if case .available = update.state { update.install() } else { withAnimation(.snappy) { upToDate = true } }
                }
            } label: {
                HStack(spacing: 6) {
                    if checking { ProgressView().controlSize(.small) } else {
                        Image(systemName: upToDate ? "checkmark.circle" : "arrow.triangle.2.circlepath").accessibilityHidden(true)
                    }
                    Text(checking ? L("Checking…") : upToDate ? L("Up to date (\(AppUpdate.current))") : L("Check for updates (\(AppUpdate.current))"))
                        .lineLimit(1)
                }
                .font(Theme.Font.label)
                .foregroundStyle(Theme.ink)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(isHovered ? Theme.surface : Theme.surfaceDeep, in: blockShape)
                .contentShape(blockShape)
            }
            .buttonStyle(.plain)
            .disabled(checking)
            .onHover { inside in withAnimation(.snappy(duration: 0.15)) { isHovered = inside; if !inside { upToDate = false } } }
            .help(L("Looks for a newer version now and installs it if there is one; agents keep running."))
        } else if state != .idle {
            let failed = if case .failed = state { true } else { false }
            Button { update.install() } label: {
                HStack(spacing: 6) {
                    if state == .installing {
                        ProgressView().controlSize(.small).tint(Theme.onAccent)
                    } else {
                        Image(systemName: failed ? "exclamationmark.arrow.circlepath" : "arrow.down.circle.fill")
                            .accessibilityHidden(true)
                    }
                    Text(state == .installing ? L("Updating…") : failed ? L("Update failed, try again") : L("Update available"))
                        .lineLimit(1)
                }
                .font(Theme.Font.label)
                .foregroundStyle(failed ? Theme.ink : Theme.onAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 38)
                .background(failed ? (isHovered ? Theme.surface : Theme.surfaceDeep) : Theme.accent, in: blockShape)
                .contentShape(blockShape)
            }
            .buttonStyle(.plain)
            .disabled(state == .installing)
            .onHover { inside in withAnimation(.snappy(duration: 0.15)) { isHovered = inside } }
            .help(Self.help(state))
            .transition(.opacity)
        }
    }

    private static func help(_ state: AppUpdate.State) -> String {
        // update.sh's reasons are keys in Localizable.strings.
        if case .failed(let reason) = state { return L(String.LocalizationValue(reason)) }
        return L("Installs the new version and reopens; agents keep running.")
    }
}

/// Zen mode: everything but the canvas steps aside. Filled with the accent while on.
private struct ZenButton: View {
    let board: BoardController
    @State private var isHovered = false

    var body: some View {
        Button { board.isZen.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "figure.mind.and.body").accessibilityHidden(true)
                Text(L("Zen")).lineLimit(1)
            }
            .font(Theme.Font.label)
            .foregroundStyle(board.isZen ? Theme.onAccent : Theme.ink)
            .frame(maxWidth: .infinity)
            .frame(height: 38)
            .background(board.isZen ? Theme.accent : isHovered ? Theme.surface : Theme.surfaceDeep, in: blockShape)
            .contentShape(blockShape)
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.snappy(duration: 0.15)) { isHovered = inside } }
        .help(L("Zen mode: hides everything but the canvas, its tools, and Needs you."))
        .accessibilityLabel(L("Zen mode"))
        .accessibilityAddTraits(board.isZen ? .isSelected : [])
    }
}

/// What the board itself uses on this Mac, the app and its core together (not the agents they
/// run): processor and memory, each over the last minute of samples.
private struct AppGauges: View {
    let agents: AgentStore
    let projects: ProjectStore
    @State private var samples: [RunnerStats] = []
    @State private var showsMemory = false
    /// About a minute, at one sample every two seconds.
    static let history = 30

    var body: some View {
        let last = samples.last
        HStack(spacing: 8) {
            AppGauge(symbol: "cpu", value: last?.cpu.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) },
                     points: samples.map { $0.cpu ?? 0 })
                .help(L("Processor the board and everything it started use; 100% is one core."))
                .accessibilityLabel(L("CPU"))
            Button { showsMemory.toggle() } label: {
                AppGauge(symbol: "memorychip", value: last.map { ByteCountFormatter.string(fromByteCount: Int64($0.memory), countStyle: .memory) },
                         points: samples.map { Double($0.memory) })
            }
            .buttonStyle(.plain)
            .help(L("Memory the board and everything it started use. Click to see each project and workspace."))
            .accessibilityLabel(L("Memory"))
            .popover(isPresented: $showsMemory, arrowEdge: .trailing) {
                MemoryBreakdown(agents: agents, projects: projects, total: last?.memory ?? 0)
            }
        }
        .task {
            var previous: ProcessInspector.Sample?
            let core = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("AgentBoardCore")
            while !Task.isCancelled {
                // Sessions outlive a core handoff and end up under launchd, so each card is a root too.
                let cards = Array(agents.statuses.compactMapValues(\.processID).values)
                let sample = await Task.detached { [previous] in
                    let pids = ProcessInspector.trees(of: [getpid()] + (core.map(ProcessInspector.processes(running:)) ?? []) + cards)
                    return ProcessInspector.sample(processes: pids, previous: previous)
                }.value
                previous = sample
                withAnimation(.smooth(duration: 0.6)) {
                    samples.append(sample.stats)
                    if samples.count > Self.history { samples.removeFirst(samples.count - Self.history) }
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

/// Memory like a disk's storage chart: one bar split between the board and each project, then
/// each project's worktrees, measured over their running cards (agents, runners, terminals) and
/// everything those started. Stopping a worktree or project frees its share. This Mac only.
private struct MemoryBreakdown: View {
    let agents: AgentStore
    let projects: ProjectStore
    /// The app, its core and every process below them.
    let total: UInt64
    /// Each running card's memory, by card.
    @State private var usage: [UUID: UInt64] = [:]
    /// Projects and worktrees opened to their details; everything starts closed.
    @State private var expanded: Set<String> = []
    @State private var listHeight: CGFloat = 0

    struct Leaf: Identifiable {
        let id: String
        let name: String
        var bytes: UInt64 = 0
        var cards: [UUID] = []
    }

    struct Group: Identifiable {
        let id: String
        var bytes: UInt64 = 0
        var worktrees: [Leaf] = []
        var cards: [UUID] { worktrees.flatMap(\.cards) }
    }

    /// Projects, largest first, each with its worktrees, largest first.
    private var groups: [Group] {
        var leaves: [String: Leaf] = [:]
        for record in agents.agents {
            guard let bytes = usage[record.id] else { continue }
            leaves[record.worktree, default: Leaf(id: record.worktree, name: projects.displayName(ofPath: record.worktree))].bytes += bytes
            leaves[record.worktree]?.cards.append(record.id)
        }
        var groups: [String: Group] = [:]
        for leaf in leaves.values {
            let place = projects.place(ofPath: leaf.id)
            let name = place.project ?? place.worktree
            groups[name, default: Group(id: name)].bytes += leaf.bytes
            groups[name]?.worktrees.append(leaf)
        }
        return groups.values
            .map { group in var group = group; group.worktrees.sort { $0.bytes > $1.bytes }; return group }
            .sorted { $0.bytes > $1.bytes }
    }

    /// Projects take the palette in turn; the board itself stays faint.
    private static let palette = [Theme.accent, Theme.you, Theme.deep, Theme.accentText, Theme.inkMuted]

    var body: some View {
        let groups = groups
        let cards = groups.reduce(0) { $0 + $1.bytes }
        // The rest: the app drawing every worktree (remote ones cost only this), and the core.
        // The two samples are taken apart, so the cards may briefly exceed the total.
        let total = max(total, cards)
        let board = total - cards
        let shown = total
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L("Memory")).font(Theme.Font.title).foregroundStyle(Theme.ink)
                Spacer()
                Text(Self.size(total)).font(Theme.Font.label.monospacedDigit()).foregroundStyle(Theme.inkMuted)
                    .contentTransition(.numericText())
            }
            bar(groups, board: board, total: total)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    row(L("This board"), bytes: board, of: shown, color: Theme.faint, help: L("The app and its core, drawing every workspace, remote ones included."))
                        .padding(.leading, 18)  // lines up with the chevroned rows
                    ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                        VStack(alignment: .leading, spacing: 6) {
                            disclosure(group.id) {
                                row(group.id, bytes: group.bytes, of: shown, color: Self.palette[index % Self.palette.count],
                                    help: L("Stops every agent, runner and terminal of this project."), cards: group.cards)
                            }
                            if expanded.contains(group.id) {
                                // A lone worktree is the project itself: its cards sit right under it.
                                if group.worktrees.count == 1 {
                                    cardRows(group.worktrees[0].cards, indent: 36, of: shown)
                                } else {
                                    ForEach(group.worktrees) { leaf in
                                        disclosure(leaf.id) {
                                            row(leaf.name, bytes: leaf.bytes, of: shown, color: nil,
                                                help: L("Stops this workspace's agents, runners and terminals to free their memory."), cards: leaf.cards)
                                        }
                                        .padding(.leading, 18)
                                        if expanded.contains(leaf.id) {
                                            cardRows(leaf.cards, indent: 54, of: shown)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .onGeometryChange(for: CGFloat.self, of: \.size.height) { listHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(listHeight, 420))
            if groups.isEmpty {
                Text(L("No agents, runners or terminals running on this Mac."))
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
            }
        }
        .padding(16)
        .frame(width: 400)
        .background(Theme.surface)
        .task {
            while !Task.isCancelled {
                let roots = agents.statuses.compactMapValues(\.processID)
                let samples = await Task.detached(priority: .utility) { ProcessInspector.sample(roots, previous: [:]) }.value
                withAnimation(.smooth(duration: 0.4)) { usage = samples.mapValues(\.stats.memory) }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// A chevron that opens or closes `key`'s details, before its row.
    private func disclosure(_ key: String, @ViewBuilder row: () -> some View) -> some View {
        let open = expanded.contains(key)
        return HStack(spacing: 4) {
            Button {
                withAnimation(.snappy) { if open { expanded.remove(key) } else { expanded.insert(key) } }
            } label: {
                Image(systemName: "chevron.right").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .frame(width: 14, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(open ? L("Hide details") : L("Show details"))
            row()
        }
    }

    /// Each card with its own processes, largest first.
    private func cardRows(_ cards: [UUID], indent: CGFloat, of total: UInt64) -> some View {
        let records = cards.compactMap { id in agents.agents.first { $0.id == id } }
            .sorted { (usage[$0.id] ?? 0) > (usage[$1.id] ?? 0) }
        return ForEach(records, id: \.id) { record in
            row(record.name, bytes: usage[record.id] ?? 0, of: total, color: nil,
                help: L("Stops this card and everything it started to free its memory."), cards: [record.id])
                .opacity(0.8)
                .padding(.leading, indent)
        }
    }

    private func bar(_ groups: [Group], board: UInt64, total: UInt64) -> some View {
        let parts = [(id: "", bytes: board, color: Theme.faint)]
            + groups.enumerated().map { (id: $1.id, bytes: $1.bytes, color: Self.palette[$0 % Self.palette.count]) }
        return GeometryReader { proxy in
            let width = proxy.size.width - CGFloat(parts.count - 1) * 2
            HStack(spacing: 2) {
                ForEach(parts, id: \.id) { part in
                    Rectangle().fill(part.color)
                        .frame(width: total == 0 ? 0 : max(2, width * CGFloat(part.bytes) / CGFloat(total)))
                }
            }
        }
        .frame(height: 12)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
        .accessibilityHidden(true)
    }

    private func row(_ name: String, bytes: UInt64, of total: UInt64, color: Color?, help: String, cards: [UUID] = []) -> some View {
        HStack(spacing: 8) {
            if let color {
                RoundedRectangle(cornerRadius: 3, style: .continuous).fill(color).frame(width: 10, height: 10)
            }
            Text(name).font(color == nil ? Theme.Font.caption : Theme.Font.label)
                .foregroundStyle(color == nil ? Theme.inkMuted : Theme.ink).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(total == 0 ? "–" : (Double(bytes) / Double(total)).formatted(.percent.precision(.fractionLength(0))))
                .font(Theme.Font.caption.monospacedDigit()).foregroundStyle(Theme.inkMuted)
                .frame(width: 36, alignment: .trailing)
                .contentTransition(.numericText())
            Text(Self.size(bytes)).font(Theme.Font.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.ink)
                .frame(width: 64, alignment: .trailing)
                .contentTransition(.numericText())
            if !cards.isEmpty {
                Button { stop(cards) } label: {
                    Image(systemName: "stop.fill").font(Theme.Font.caption).foregroundStyle(Theme.ink)
                        .frame(width: 24, height: 20)
                        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                }
                .buttonStyle(.plain)
                .help(help)
                .accessibilityLabel(L("Stop"))
            }
        }
        .help(cards.isEmpty ? help : "")
        .accessibilityElement(children: .combine)
    }

    /// Runners stop through the core, so they show as stopped; agents and terminals end their session.
    private func stop(_ cards: [UUID]) {
        for id in cards {
            if agents.agents.first(where: { $0.id == id })?.runner != nil {
                agents.stopRunner(id)
            } else if let session = agents.sessions[id] {
                session.stop()
            } else if let pid = agents.statuses[id]?.processID {
                kill(-pid, SIGTERM)
            }
        }
    }

    private static func size(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
    }
}

/// One compact gauge: its symbol and value on one line, the recent samples drawn behind them,
/// scaled to their own peak.
private struct AppGauge: View {
    let symbol: String
    let value: String?
    let points: [Double]

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).foregroundStyle(Theme.inkMuted).accessibilityHidden(true)
            Text(value ?? "–")
                .foregroundStyle(Theme.ink)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
        }
        .font(Theme.Font.caption.weight(.semibold).monospacedDigit())
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity)
        .frame(height: 32)
        .background(alignment: .bottom) { chart.padding(.top, 10) }
        .background(Theme.surface, in: blockShape)
        .clipShape(blockShape)
        .accessibilityElement(children: .ignore)
        .accessibilityValue(value ?? "")
    }

    /// The newest sample at the right edge; the line fills in from there as samples arrive.
    private var chart: some View {
        let start = AppGauges.history - points.count
        let peak = max(points.max() ?? 0, 1) * 1.15
        return Chart {
            ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                AreaMark(x: .value("Sample", start + index), y: .value("Used", point))
                    .foregroundStyle(Theme.accent.opacity(0.14))
                    .interpolationMethod(.monotone)
                LineMark(x: .value("Sample", start + index), y: .value("Used", point))
                    .foregroundStyle(Theme.accentText.opacity(0.6))
                    .lineStyle(StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
                    .interpolationMethod(.monotone)
            }
        }
        .chartXScale(domain: 0 ... AppGauges.history - 1)
        .chartYScale(domain: 0 ... peak)
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartLegend(.hidden)
        .accessibilityHidden(true)
    }
}

/// A thin bar of how much of something is used.
struct UsageBar: View {
    let fraction: Double
    let color: Color

    var body: some View {
        Capsule()
            .fill(Theme.surfaceDeep)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule().fill(color).frame(width: proxy.size.width * min(max(fraction, 0), 1))
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
    }
}

/// Load state for one agent's usage panel: distinguishes loading and transient failures (e.g. 429)
/// from a missing login so the sidebar never falsely asks a signed-in user to log in.
private enum UsageState<Value: Equatable>: Equatable {
    case loading
    case loaded(Value)
    case signedOut
    case unavailable

    var value: Value? {
        if case .loaded(let value) = self { return value }
        return nil
    }

    /// Updates state after a failed fetch, preserving a previously loaded value across transient errors.
    mutating func fail(_ error: Error) {
        if (error as? URLError)?.code == .userAuthenticationRequired {
            self = .signedOut
        } else if value == nil {
            self = .unavailable
        }
    }
}

/// How much of the agents' plan is used, refreshed every minute, with compact icon tabs to switch
/// between the catalog's agents without adding height to the sidebar. Hidden while unknown (no
/// login, or an isolated instance).
private struct AgentUsageBlock: View {
    let organization: UUID
    @State private var selectedID = "claude"
    @State private var hoveredID: String?
    @State private var claude: UsageState<ClaudeUsage> = .loading
    @State private var codex: UsageState<CodexUsage> = .loading
    @State private var antigravity: UsageState<AntigravityUsage> = .loading
    @State private var copilot: UsageState<CopilotUsage> = .loading
    @Namespace private var tabSpace

    private static let symbols: [String: NSImage] = {
        let names = ["claude": "ClaudeSymbol", "codex": "CodexSymbol",
                     "antigravity": "AntigravitySymbol", "copilot": "CopilotSymbol"]
        return names.compactMapValues { Bundle.module.url(forResource: $0, withExtension: "svg").flatMap(NSImage.init(contentsOf:)) }
    }()

    private var hasAnyUsage: Bool {
        claude.value != nil || codex.value != nil || antigravity.value != nil || copilot.value != nil
    }

    private var selectedProvider: (any AgentProvider)? {
        AgentCatalog.provider(id: selectedID) ?? AgentCatalog.all.first
    }

    private var activePlan: String? {
        switch selectedID {
        case "claude": claude.value?.plan?.capitalized
        case "codex": codex.value?.plan
        case "antigravity": antigravity.value?.plan
        case "copilot": copilot.value?.plan
        default: nil
        }
    }

    var body: some View {
        ZStack {
            if hasAnyUsage {
                VStack(alignment: .leading, spacing: 8) {
                    header
                    content
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: blockShape)
                .accessibilityElement(children: .contain)
                .accessibilityLabel(L("Agent usage"))
                .transition(.opacity)
            }
        }
        // Each organization is signed in to its own Claude account: switching restarts the polling.
        .task(id: organization) {
            withAnimation(.smooth(duration: 0.3)) { claude = .loading }
            while !Task.isCancelled {
                var delay = 60
                do {
                    let fresh = try await ClaudeUsageClient.fetch(organization: organization)
                    withAnimation(.smooth(duration: 0.3)) { claude = .loaded(fresh) }
                } catch {
                    NSLog("Claude usage unavailable: %@", String(describing: error))
                    withAnimation(.smooth(duration: 0.3)) { claude.fail(error) }
                    delay = 120
                }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
        // Codex, Antigravity and Copilot keep a single login on this Mac.
        .task {
            while !Task.isCancelled {
                do {
                    let fresh = try await CodexUsageClient.fetch()
                    withAnimation(.smooth(duration: 0.3)) { codex = .loaded(fresh) }
                } catch {
                    NSLog("Codex usage unavailable: %@", String(describing: error))
                    withAnimation(.smooth(duration: 0.3)) { codex.fail(error) }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .task {
            while !Task.isCancelled {
                do {
                    let fresh = try await AntigravityUsageClient.fetch()
                    withAnimation(.smooth(duration: 0.3)) { antigravity = .loaded(fresh) }
                } catch {
                    NSLog("Antigravity usage unavailable: %@", String(describing: error))
                    withAnimation(.smooth(duration: 0.3)) { antigravity.fail(error) }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
        .task {
            while !Task.isCancelled {
                do {
                    let fresh = try await CopilotUsageClient.fetch()
                    withAnimation(.smooth(duration: 0.3)) { copilot = .loaded(fresh) }
                } catch {
                    NSLog("Copilot usage unavailable: %@", String(describing: error))
                    withAnimation(.smooth(duration: 0.3)) { copilot.fail(error) }
                }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Active agent title and plan on the left, compact icon tabs for all catalog agents on the right.
    private var header: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                Text(selectedProvider?.title ?? "")
                    .font(Theme.Font.label)
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if let plan = activePlan {
                    Text(plan)
                        .font(Theme.Font.caption)
                        .foregroundStyle(Theme.inkMuted)
                        .lineLimit(1)
                }
            }
            .contentTransition(.opacity)
            Spacer(minLength: 4)
            HStack(spacing: 2) {
                ForEach(AgentCatalog.all, id: \.id) { provider in
                    tabButton(for: provider)
                }
            }
            .padding(2)
            .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
    }

    private func tabButton(for provider: any AgentProvider) -> some View {
        let isSelected = selectedID == provider.id
        let isHovered = hoveredID == provider.id
        return Button {
            withAnimation(.snappy(duration: 0.22)) { selectedID = provider.id }
        } label: {
            ZStack {
                if isSelected {
                    RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous)
                        .fill(Theme.accentSoft)
                        .matchedGeometryEffect(id: "usageTab", in: tabSpace)
                }
                symbolView(for: provider.id)
                    .opacity(isSelected ? 1 : isHovered ? 0.85 : 0.45)
            }
            .frame(width: 22, height: 20)
            .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            withAnimation(.snappy(duration: 0.15)) { hoveredID = inside ? provider.id : (hoveredID == provider.id ? nil : hoveredID) }
        }
        .help(provider.title)
        .accessibilityLabel(provider.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func symbolView(for id: String) -> some View {
        if let image = Self.symbols[id] {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 12, height: 12)
                .accessibilityHidden(true)
        } else {
            Image(systemName: "chevron.left.forwardslash.chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch selectedID {
        case "claude":
            stateBody(claude) { usage in
                VStack(alignment: .leading, spacing: 8) {
                    // Plans without a 5-hour limit get no session from the API: only the week shows.
                    if let session = usage.session {
                        row(L("Session"), used: session.used, resetsAt: session.resetsAt, color: Theme.accent,
                            help: L("Used of the current 5-hour session."))
                    }
                    row(L("Week"), used: usage.week?.used ?? 0, resetsAt: usage.week?.resetsAt, color: Theme.you,
                        help: L("Used of this week's limit across every model."))
                }
            }
        case "codex":
            stateBody(codex) { usage in
                if usage.primary != nil || usage.secondary != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        if let primary = usage.primary {
                            row(codexLabel(primary), used: primary.used, resetsAt: primary.resetsAt, color: Theme.accent,
                                help: L("Used of the current rate-limit window."))
                        }
                        if let secondary = usage.secondary {
                            row(codexLabel(secondary), used: secondary.used, resetsAt: secondary.resetsAt, color: Theme.you,
                                help: L("Used of the secondary rate-limit window."))
                        }
                    }
                } else {
                    emptyNote(L("No active quota limits."))
                }
            }
        case "antigravity":
            stateBody(antigravity) { usage in
                if usage.gemini != nil || usage.partner != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        if let gemini = usage.gemini {
                            row("Gemini", used: gemini.used, resetsAt: gemini.resetsAt, color: Theme.accent,
                                help: L("Used of the Gemini model pool."))
                        }
                        if let partner = usage.partner {
                            row(L("Partner"), used: partner.used, resetsAt: partner.resetsAt, color: Theme.you,
                                help: L("Used of the partner model pool."))
                        }
                    }
                } else {
                    emptyNote(L("No active quota limits."))
                }
            }
        case "copilot":
            stateBody(copilot) { usage in
                let limitedChat = usage.chat.flatMap { $0.unlimited ? nil : $0 }
                if usage.premium != nil || limitedChat != nil {
                    VStack(alignment: .leading, spacing: 8) {
                        if let premium = usage.premium {
                            row(L("Premium"), used: premium.used, resetsAt: premium.resetsAt, color: Theme.accent,
                                help: copilotHelp(premium, fallback: L("Used of monthly premium requests.")))
                        }
                        if let chat = limitedChat {
                            row(L("Chat"), used: chat.used, resetsAt: chat.resetsAt, color: Theme.you,
                                help: copilotHelp(chat, fallback: L("Used of monthly chat quota.")))
                        }
                    }
                } else {
                    emptyNote(L("No active quota limits."))
                }
            }
        default:
            emptyNote(L("Usage not available yet."))
        }
    }

    @ViewBuilder
    private func stateBody<Value: Equatable>(_ state: UsageState<Value>, @ViewBuilder loaded: (Value) -> some View) -> some View {
        switch state {
        case .loaded(let value): loaded(value)
        case .loading: emptyNote(L("Loading…"))
        case .signedOut: emptyNote(L("Sign in to see usage."))
        case .unavailable: emptyNote(L("Temporarily unavailable."))
        }
    }

    private func codexLabel(_ window: CodexUsage.Window) -> String {
        guard let seconds = window.windowSeconds else { return L("Session") }
        if seconds <= 86400 { return L("Session") }
        if seconds <= 691200 { return L("Week") }
        return L("Month")
    }

    private func copilotHelp(_ window: CopilotUsage.Window, fallback: String) -> String {
        if let remaining = window.remainingCount, let entitlement = window.entitlement, entitlement > 0 {
            return L("\(remaining) of \(entitlement) remaining.")
        }
        return fallback
    }

    private func emptyNote(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.caption)
            .foregroundStyle(Theme.inkMuted)
            .lineLimit(2)
    }

    private func row(_ title: String, used percent: Double, resetsAt: Date?, color: Color, help: String) -> some View {
        let used = percent / 100
        return HStack(spacing: 10) {
            Text(title).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).frame(width: 52, alignment: .leading)
            UsageBar(fraction: used, color: used > 0.8 ? Theme.danger : color)
            Text(used, format: .percent.precision(.fractionLength(0)))
                .font(Theme.Font.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(Theme.ink)
                .frame(minWidth: 32, alignment: .trailing)
                .contentTransition(.numericText())
        }
        .help(resetsAt.map { help + " " + L("resets \($0.formatted(.dateTime.weekday(.abbreviated).hour().minute()))") } ?? help)
        .accessibilityElement(children: .combine)
    }
}
