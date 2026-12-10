import Orchestration
import SwiftUI

/// How a project reaches the network on Linux hosts: the host's own, a network of its own, or
/// everything through one of the organization's VPN profiles. Every connected Linux host is told.
struct ProjectNetworkDialog: View {
    let store: ProjectStore
    let project: Project
    @Environment(\.dismiss) private var dismiss
    /// Showing the organization's VPN profiles in place of the choices.
    @State private var isManaging = false

    /// The project as it is now: the one given was read when the dialog opened.
    private var current: Project { store.projects.first { $0.id == project.id } ?? project }
    private var profiles: [VpnProfile] { store.vpnProfiles(in: store.organizationID) }

    var body: some View {
        Group {
            if isManaging {
                VpnProfilesDialog(store: store, organization: store.organizationID) { isManaging = false }
            } else {
                choices
            }
        }
        .animation(.snappy(duration: 0.25), value: isManaging)
    }

    private var choices: some View {
        AppDialog(title: L("Network"), subtitle: project.name) {
            VStack(alignment: .leading, spacing: 8) {
                NetworkChoiceRow(title: L("Host network"), detail: L("Uses the host's network."),
                                 isSelected: current.network == .host) { store.setNetwork(.host, of: current) }
                NetworkChoiceRow(title: L("Isolated"), detail: L("Its own network, without a VPN."),
                                 isSelected: current.network == .isolated) { store.setNetwork(.isolated, of: current) }
                ForEach(profiles) { profile in
                    NetworkChoiceRow(title: profile.name,
                                     detail: L("Everything goes through \(profile.name); the tailnet still works."),
                                     isSelected: current.network == .vpn(profile.id)) { store.setNetwork(.vpn(profile.id), of: current) }
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Button(L("VPN Profiles…")) { isManaging = true }.buttonStyle(DialogButtonStyle())
                    Text(L("Add or edit the VPN sign-ins this organization's projects can use."))
                        .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 6)
                hosts
                Text(L("Applies on Linux hosts. This Mac always uses its own connection."))
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(width: 520, alignment: .leading)
        } footer: {
            Button(L("Done")) { dismiss() }
                .buttonStyle(DialogButtonStyle(prominent: true))
                .keyboardShortcut(.defaultAction)
        }
    }

    /// Where the network stands on each host that has it.
    @ViewBuilder private var hosts: some View {
        let chips = store.networks.chips(for: current)
        if !chips.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(chips) { chip in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        NetworkChip(chip: chip)
                        Text(chip.hostName).font(Theme.Font.body).foregroundStyle(Theme.ink)
                        Text(chip.state == .failed ? chip.error ?? chip.state.label : chip.state.label)
                            .font(Theme.Font.caption)
                            .foregroundStyle(chip.state == .failed ? Theme.danger : Theme.inkMuted)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            .padding(.top, 6)
        }
    }
}
