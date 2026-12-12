import Orchestration
import Security
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Mac build and Settings → Apple Developer (docs/mac-build.md, "Settings", "Credentials").
struct MacBuildSettingsView: View {
    let hosts: HostStores

    var body: some View {
        TabView {
            MacBuildPane().tabItem { Label(L("Mac build"), systemImage: "hammer") }
            AppleDeveloperPane(hosts: hosts).tabItem { Label(L("Apple Developer"), systemImage: "key") }
        }
        .frame(width: 520)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

private struct MacBuildPane: View {
    @AppStorage(MacBuildSettings.acceptKey, store: AppDefaults.shared) private var acceptRemote = false
    @AppStorage(MacBuildSettings.perRepositoryKey, store: AppDefaults.shared) private var perRepository = false
    @AppStorage(MacBuildSettings.parallelKey, store: AppDefaults.shared) private var parallel = 1
    @AppStorage(MacBuildSettings.signingKey, store: AppDefaults.shared) private var allowSigning = false

    private var maximum: Int { perRepository ? MacBuildSettings.repositoryCap : MacBuildSettings.machineCap }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingRow(title: L("Accept builds from other machines"),
                       detail: L("Agents on your other computers build, test and archive here.")) {
                FilledToggle(isOn: $acceptRemote)
            }
            SettingRow(title: L("Limit"), detail: perRepository
                       ? L("Each repository gets its own builds at once; the Mac never runs more than 5.")
                       : L("Builds at once for the whole Mac, whatever the repository.")) {
                HStack(spacing: 6) {
                    Chip(title: L("Per machine"), isOn: !perRepository) { perRepository = false }
                    Chip(title: L("Per repository"), isOn: perRepository) { perRepository = true }
                }
            }
            SettingRow(title: L("Parallel builds"), detail: L("More at once finishes sooner but shares the Mac's processors.")) {
                HStack(spacing: 6) {
                    ForEach(1...maximum, id: \.self) { count in
                        Chip(title: "\(count)", isOn: min(parallel, maximum) == count) { parallel = count }
                    }
                }
            }
            SettingRow(title: L("Allow signing"), detail: L("Agents export signed apps here with your App Store Connect key.")) {
                FilledToggle(isOn: $allowSigning)
            }
        }
        .padding(24)
        .animation(.snappy(duration: 0.2), value: perRepository)
    }
}

private struct AppleDeveloperPane: View {
    let hosts: HostStores
    @State private var keyID = ""
    @State private var issuerID = ""
    @State private var teamID = ""
    @State private var p8 = ""
    @State private var p8Name = ""
    @State private var picking = false
    @State private var note: String?

    private var isComplete: Bool { ![keyID, issuerID, teamID, p8].contains { $0.trimmingCharacters(in: .whitespaces).isEmpty } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("An App Store Connect API key with the Admin role signs here and uploads from your hosts."))
                .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).fixedSize(horizontal: false, vertical: true)
            SettingRow(title: L("Key file"), detail: p8Name.isEmpty ? L("The .p8 file App Store Connect gave you.") : p8Name) {
                Button(L("Choose…")) { picking = true }.buttonStyle(DialogButtonStyle())
            }
            field(L("Key ID"), $keyID)
            field(L("Issuer ID"), $issuerID)
            field(L("Team ID"), $teamID)
            HStack {
                if let note { Text(note).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted) }
                Spacer()
                Button(L("Save")) { save() }.buttonStyle(DialogButtonStyle(prominent: true)).disabled(!isComplete)
            }
        }
        .padding(24)
        .onAppear(perform: load)
        .fileImporter(isPresented: $picking, allowedContentTypes: [UTType(filenameExtension: "p8") ?? .data]) { picked in
            guard let url = try? picked.get() else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let text = try? String(contentsOf: url, encoding: .utf8) { p8 = text; p8Name = url.lastPathComponent }
        }
    }

    private func field(_ title: String, _ value: Binding<String>) -> some View {
        HStack {
            Text(title).font(Theme.Font.heading).foregroundStyle(Theme.ink).frame(width: 90, alignment: .leading)
            TextField("", text: value).textFieldStyle(.roundedBorder).font(Theme.Font.body)
        }
    }

    private func load() {
        guard let data = AppStoreConnectKey.read(), let saved = try? JSONSerialization.jsonObject(with: data) as? [String: String] else { return }
        keyID = saved["keyId"] ?? ""; issuerID = saved["issuerId"] ?? ""; teamID = saved["teamId"] ?? ""; p8 = saved["p8"] ?? ""
        if !p8.isEmpty { p8Name = L("Key saved") }
    }

    private func save() {
        let key = ["keyId": keyID, "issuerId": issuerID, "teamId": teamID, "p8": p8].mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        do {
            let data = try JSONSerialization.data(withJSONObject: key, options: [.sortedKeys])
            guard AppStoreConnectKey.save(data) else { note = L("Couldn't save the key to the Keychain."); return }
            note = L("Saved. Sending to your hosts…")
            Task { await hosts.syncVault(); note = L("Saved.") }
        } catch {
            note = error.localizedDescription
        }
    }
}

private struct SettingRow<Control: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(Theme.Font.heading).foregroundStyle(Theme.ink)
                Text(detail).font(Theme.Font.caption).foregroundStyle(Theme.inkMuted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control
        }
    }
}

/// A toggle whose fill is its state: filled in the accent when on.
private struct FilledToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Chip(title: isOn ? L("On") : L("Off"), isOn: isOn) { isOn.toggle() }
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct Chip: View {
    let title: String
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { action() } } label: {
            Text(title)
                .font(Theme.Font.label)
                .foregroundStyle(isOn ? Theme.onAccent : Theme.ink)
                .frame(minWidth: 28)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(isOn ? Theme.accent : Theme.surfaceDeep, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// The App Store Connect key, in the login Keychain as a generic password: never a file agents
/// could read. The core reads it with `security find-generic-password` under the same names
/// (`KEYCHAIN_SERVICE`, `KEYCHAIN_ACCOUNT` in core/crates/orchestration/src/build_sign.rs), and
/// the vault carries it to hosts' data folders (`Vault.local`).
enum AppStoreConnectKey {
    static let service = "AgentBoard App Store Connect"
    static let account = "app-store-connect"
    private static var item: [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account] }

    static func read() -> Data? {
        var found: CFTypeRef?
        let query = item.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        return SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess ? found as? Data : nil
    }

    /// The saved key, or nil when there is none or a part is blank.
    static func load() -> AppStoreKey? {
        guard let data = read(), let key = try? JSONDecoder().decode(AppStoreKey.self, from: data) else { return nil }
        return [key.keyId, key.issuerId, key.teamId, key.p8].contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ? nil : key
    }

    static func save(_ data: Data) -> Bool {
        SecItemDelete(item as CFDictionary)
        let new = item.merging([kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]) { $1 }
        return SecItemAdd(new as CFDictionary, nil) == errSecSuccess
    }
}
