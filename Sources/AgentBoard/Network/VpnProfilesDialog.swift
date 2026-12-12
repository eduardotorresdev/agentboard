import Orchestration
import SwiftUI
import UniformTypeIdentifiers

/// An organization's VPN profiles: the sign-ins its projects can send their traffic through on
/// Linux hosts. Listed, added, edited and removed here; the secret goes to the Keychain.
struct VpnProfilesDialog: View {
    let store: ProjectStore
    let organization: UUID
    let onDone: () -> Void
    @State private var draft: Draft?
    @State private var removing: VpnProfile?
    /// The `.ovpn` file picker is open.
    @State private var importing = false

    /// What the form holds. The secrets are typed here and never shown again.
    struct Draft: Equatable {
        /// Nil for a profile being added.
        var id: String?
        var name = ""
        var server = ""
        var protocolName = "openvpn"
        var username = ""
        var auth: VpnProfile.Auth = .password
        /// The password, or the cookie.
        var password = ""
        /// The authenticator's seed.
        var seed = ""
        /// A secret is already kept for the profile being edited.
        var hasSecret = false
        /// The text of the `.ovpn` file imported now, for OpenVPN.
        var config: String?
        /// The name of the file imported now.
        var configName: String?
        /// An `.ovpn` is already kept for the profile being edited.
        var hasConfig = false
        /// Why the last import didn't work.
        var configProblem: String?

        init() {}

        var isOpenVpn: Bool { protocolName == "openvpn" }

        init(_ profile: VpnProfile) {
            id = profile.id
            name = profile.name
            server = profile.server
            protocolName = profile.protocolName
            username = profile.username ?? ""
            auth = profile.auth
        }

        /// Name and server are there, and a new profile also has its secret (an edited one keeps the old).
        var isComplete: Bool {
            guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            // OpenVPN: the server comes from the imported file, and the password is optional.
            if isOpenVpn { return config != nil || hasConfig }
            guard !server.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
            if hasSecret { return true }
            return !password.isEmpty && (auth != .totp || !seed.isEmpty)
        }
    }

    private var profiles: [VpnProfile] { store.vpnProfiles(in: organization) }
    private var organizationName: String { store.organizations.first { $0.id == organization }.map(OrganizationAvatar.displayName) ?? "" }

    var body: some View {
        AppDialog(title: L("VPN Profiles"), subtitle: organizationName) {
            Group {
                if let draft { form(draft) } else { list }
            }
            .frame(width: 520, alignment: .leading)
        } footer: {
            if draft != nil {
                Button(L("Cancel"), role: .cancel) { withAnimation(.snappy(duration: 0.25)) { draft = nil } }
                    .keyboardShortcut(.cancelAction)
                Button(L("Save")) { save() }
                    .buttonStyle(DialogButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft?.isComplete != true)
            } else {
                Button(L("Add Profile")) { withAnimation(.snappy(duration: 0.25)) { draft = Draft() } }
                Button(L("Done"), action: onDone)
                    .buttonStyle(DialogButtonStyle(prominent: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
        .confirmationDialog(removing.map { L("Remove \($0.name)?") } ?? "",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { profile in
            Button(L("Remove"), role: .destructive) { store.removeVpnProfile(profile) }
            Button(L("Cancel"), role: .cancel) {}
        } message: { _ in
            Text(L("Projects that use it go back to the host's network."))
        }
    }

    // MARK: List

    private var list: some View {
        VStack(alignment: .leading, spacing: 10) {
            if profiles.isEmpty {
                Text(L("Add a profile to send a project's traffic through a VPN."))
                    .foregroundStyle(Theme.inkMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(profiles) { profile in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name).font(Theme.Font.heading).foregroundStyle(Theme.ink).lineLimit(1)
                        Text("\(profile.server) · \(VpnProtocols.title(profile.protocolName))")
                            .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 8)
                    Button(L("Edit")) { edit(profile) }.buttonStyle(NetworkCompactButtonStyle())
                    Button(L("Remove")) { removing = profile }.buttonStyle(NetworkCompactButtonStyle())
                }
            }
            Text(L("A profile applies to Linux hosts. Its password or cookie stays in this Mac's Keychain."))
                .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func edit(_ profile: VpnProfile) {
        let id = profile.id
        withAnimation(.snappy(duration: 0.25)) { draft = Draft(profile) }
        Task {
            let kept = await store.networks.hasSecret(id)
            let keptConfig = await store.networks.hasConfig(id)
            if draft?.id == id {
                draft?.hasSecret = kept
                draft?.hasConfig = keptConfig
            }
        }
    }

    private func save() {
        guard let draft, draft.isComplete else { return }
        let username = draft.username.trimmingCharacters(in: .whitespaces)
        let isOpenVpn = draft.isOpenVpn
        let profile = VpnProfile(id: draft.id ?? UUID().uuidString.lowercased(), name: draft.name.trimmingCharacters(in: .whitespaces),
                                 server: draft.server.trimmingCharacters(in: .whitespaces), protocolName: draft.protocolName,
                                 username: username.isEmpty ? nil : username, auth: isOpenVpn ? .password : draft.auth)
        let secret = VpnSecret(secret: draft.password.isEmpty ? nil : draft.password,
                               totp: draft.seed.isEmpty || isOpenVpn ? nil : draft.seed,
                               config: isOpenVpn ? draft.config : nil)
        store.saveVpnProfile(profile, in: organization, secret: secret.isEmpty ? nil : secret)
        withAnimation(.snappy(duration: 0.25)) { self.draft = nil }
    }

    /// Reads the `.ovpn` the user picked into the draft: its text, and the server it names.
    private func imported(_ picked: Result<URL, Error>) {
        guard case .success(let url) = picked else { return }
        let opened = url.startAccessingSecurityScopedResource()
        defer { if opened { url.stopAccessingSecurityScopedResource() } }
        do {
            if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > OpenVpnConfig.maxBytes { throw OpenVpnConfig.Problem.tooLarge }
            let text = try OpenVpnConfig.text(from: Data(contentsOf: url))
            draft?.config = text
            draft?.configName = url.lastPathComponent
            draft?.server = OpenVpnConfig.remoteHost(in: text) ?? url.lastPathComponent
            draft?.configProblem = nil
        } catch OpenVpnConfig.Problem.tooLarge {
            draft?.configProblem = L("That file is larger than 1 MiB, too big for a VPN configuration.")
        } catch OpenVpnConfig.Problem.empty {
            draft?.configProblem = L("That file is empty.")
        } catch OpenVpnConfig.Problem.notText {
            draft?.configProblem = L("That file isn't a text configuration.")
        } catch {
            draft?.configProblem = L("Couldn't read that file.")
        }
    }

    // MARK: Form

    private func form(_ draft: Draft) -> some View {
        let binding = Binding<Draft>(get: { self.draft ?? draft }, set: { self.draft = $0 })
        return VStack(alignment: .leading, spacing: 14) {
            FormRow(label: L("Name")) {
                TextField("", text: binding.name, prompt: Text(L("Office")))
                    .textFieldStyle(.roundedBorder).controlSize(.large)
            }
            FormRow(label: L("Protocol"),
                    message: draft.isOpenVpn ? L("Uses the .ovpn file your VPN provider gave you.") : L("The kind of VPN the server is.")) {
                protocolMenu(binding)
            }
            if draft.isOpenVpn {
                openVpnConfig(draft, binding)
            } else {
                FormRow(label: L("Server"), message: L("The VPN's address, as its provider gave it.")) {
                    TextField("", text: binding.server, prompt: Text(verbatim: "vpn.example.com"))
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                }
            }
            FormRow(label: L("Username")) {
                TextField("", text: binding.username)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
            }
            if !draft.isOpenVpn {
                FormRow(label: L("Sign-in")) {
                    VStack(spacing: 6) {
                        NetworkChoiceRow(title: L("Password"), detail: L("Signs in with the username and a password."),
                                         isSelected: draft.auth == .password) { binding.wrappedValue.auth = .password }
                        NetworkChoiceRow(title: L("Password and authenticator code"),
                                         detail: L("Also keeps the authenticator's seed, so the codes are made for you."),
                                         isSelected: draft.auth == .totp) { binding.wrappedValue.auth = .totp }
                        NetworkChoiceRow(title: L("Session cookie"), detail: L("Uses a cookie from a sign-in made elsewhere, such as in a browser."),
                                         isSelected: draft.auth == .cookie) { binding.wrappedValue.auth = .cookie }
                    }
                }
            }
            FormRow(label: !draft.isOpenVpn && draft.auth == .cookie ? L("Cookie") : L("Password"),
                    message: draft.hasSecret ? L("Kept in the Keychain. Leave it empty to keep it.") : nil) {
                SecureField("", text: binding.password)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
            }
            if !draft.isOpenVpn && draft.auth == .totp {
                FormRow(label: L("Seed"), message: L("The authenticator's secret key, as text.")) {
                    SecureField("", text: binding.seed)
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                }
            }
        }
        .animation(.snappy(duration: 0.25), value: draft.auth)
        .animation(.snappy(duration: 0.25), value: draft.protocolName)
        .fileImporter(isPresented: $importing, allowedContentTypes: [UTType(filenameExtension: "ovpn") ?? .data, .text]) { imported($0) }
    }

    /// The OpenVPN file: what is imported (or kept), the server read from it, and the button.
    private func openVpnConfig(_ draft: Draft, _ binding: Binding<Draft>) -> some View {
        let isImported = draft.config != nil
        let message = draft.configProblem
            ?? (isImported || !draft.hasConfig ? L("Kept in the Keychain.") : L("Kept in the Keychain. Import another file to replace it."))
        return FormRow(label: L("Config"), message: message, isError: draft.configProblem != nil) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Button(L("Import .ovpn…")) { importing = true }.buttonStyle(DialogButtonStyle())
                    if let name = draft.configName {
                        Text(name).font(Theme.Font.body).foregroundStyle(Theme.ink).lineLimit(1).truncationMode(.middle)
                    } else if draft.hasConfig {
                        Text(L("A file is kept")).font(Theme.Font.body).foregroundStyle(Theme.inkMuted)
                    }
                }
                if isImported || draft.hasConfig, !draft.server.isEmpty {
                    Text(L("Server: \(draft.server)")).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
        }
    }

    private func protocolMenu(_ draft: Binding<Draft>) -> some View {
        Menu {
            ForEach(VpnProfile.protocols, id: \.self) { id in
                Button(VpnProtocols.title(id)) { draft.wrappedValue.protocolName = id }
            }
        } label: {
            HStack(spacing: 8) {
                Text(VpnProtocols.title(draft.wrappedValue.protocolName))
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
    }
}
