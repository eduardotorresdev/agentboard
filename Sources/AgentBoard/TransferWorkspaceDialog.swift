import Observation
import Orchestration
import SwiftUI

/// Moves a loose workspace to another host: its files, its board and each agent's conversation.
/// Agents and runners stop here; there, agents resume their conversation and runners wait to be started.
struct TransferWorkspaceDialog: View {
    let store: ProjectStore
    let hosts: HostStores
    let board: BoardController
    let workspace: Worktree
    /// Called with the new workspace, which the caller opens; the board is laid out there once it shows.
    let onDone: (Worktree) -> Void

    @Environment(\.dismiss) private var dismiss
    /// The host picked; nil is this Mac. Nil `picked` is none yet.
    @State private var picked: UUID??
    @State private var step: String?
    @State private var error: String?

    /// Where it can go: this Mac and the account's hosts, but not where it is.
    private var places: [(id: UUID?, name: String, online: Bool)] {
        let remote = hosts.account.account == nil ? [] : hosts.account.hosts.map { (id: UUID?.some($0.id), name: $0.name, online: $0.online) }
        return ([(id: UUID?.none, name: L("This Mac"), online: true)] + remote).filter { $0.id != workspace.host }
    }

    private var isRunning: Bool { step != nil }
    private var target: UUID?? {
        if let picked { return picked }
        guard let first = places.first(where: \.online) else { return nil }
        return .some(first.id)
    }

    var body: some View {
        AppDialog(title: L("Transfer Workspace"), subtitle: store.displayName(of: workspace)) {
            VStack(alignment: .leading, spacing: 14) {
                FormRow(label: L("Host"), message: L("Its files, cards and agents' conversations move there. Agents and runners stop here and start again there. Pictures, videos and drawings stay here.")) {
                    Menu {
                        ForEach(places, id: \.id) { place in
                            Button(place.online ? place.name : L("\(place.name) (offline)")) { picked = .some(place.id) }
                                .disabled(!place.online)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(places.first { target == .some($0.id) }?.name ?? "")
                            Image(systemName: "chevron.up.chevron.down").font(Theme.Font.caption.weight(.semibold)).foregroundStyle(Theme.inkMuted)
                        }
                        .font(Theme.Font.body)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Theme.surfaceDeep, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                        .contentShape(.rect(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(isRunning)
                }
                if let error { DialogError(message: error) }
            }
        } footer: {
            Button(L("Cancel"), role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
                .disabled(isRunning)
            Button {
                Task { await transfer() }
            } label: {
                HStack(spacing: 8) {
                    if isRunning { ProgressView().controlSize(.small) }
                    Text(step ?? L("Transfer"))
                }
            }
            .buttonStyle(DialogButtonStyle(prominent: true))
            .keyboardShortcut(.defaultAction)
            .disabled(isRunning || target == nil)
        }
        .interactiveDismissDisabled(isRunning)
        .animation(.smooth, value: step)
    }

    @MainActor
    private func transfer() async {
        guard let target = target else { return }
        error = nil
        defer { step = nil }
        guard board.shownWorktree == workspace.path, let template = board.template(keepingConversations: true) else {
            error = L("Open the workspace first.")
            return
        }
        let source = hosts.store(for: workspace.host), destinationStore = hosts.store(for: target)
        let conversations = source.agents(in: workspace.path).filter { $0.runner == nil }
            .map { SessionTransfer.Conversation(providerID: $0.providerID, id: $0.conversation ?? $0.id, name: $0.name) }
        let destination: Worktree
        do {
            step = L("Copying files…")
            destination = try await store.makeLooseWorkspace(on: target)
        } catch {
            self.error = error.localizedDescription
            return
        }
        do {
            try await WorkspaceTransfer.copyFolder(workspace.path, from: source, to: destination.path, on: destinationStore)
        } catch {
            // The source is untouched; only the empty destination goes.
            store.removeLooseWorkspace(destination)
            self.error = error.localizedDescription
            return
        }
        step = L("Copying conversations…")
        let missed = await SessionTransfer.copy(conversations, from: source, sourceFolder: workspace.path, to: destinationStore, destinationFolder: destination.path)
        step = L("Opening…")
        // Stops the agents and runners here, while this workspace is still the one shown.
        let leftBehind = board.removeCarriedCards()
        let name = store.displayName(of: workspace)
        if store.isNamedByUser(workspace) || name != LooseWorkspace.defaultTitle {
            store.rename(destination, to: name)
        }
        // Its folder stays where it was: nothing is lost. Pictures and drawings don't move, so it stays listed with them.
        if !leftBehind { store.removeLooseWorkspace(workspace) }
        onDone(destination)
        for _ in 0..<400 where !(board.shownWorktree == destination.path && destinationStore.isLoaded) {
            try? await Task.sleep(for: .milliseconds(50))
        }
        guard board.shownWorktree == destination.path, destinationStore.isLoaded else {
            // Kept as the destination's template, so its board can still be laid out from the templates menu.
            var kept = template
            kept.name = name
            try? store.database?.saveTemplate(kept, project: destination.path)
            self.error = L("The workspace didn't open on the destination. Its board is kept there as a template.")
            return
        }
        board.apply(template)
        if !missed.isEmpty {
            store.errorMessage = L("Couldn't carry the conversation of \(missed.joined(separator: ", ")). Those agents start fresh.")
        }
        dismiss()
    }
}
