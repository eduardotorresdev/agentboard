import SwiftUI

/// What a host said of its last `agentboard vault pull`, as the Mac's `Vault.Report`: the last
/// line of its output, one JSON object.
struct VaultReport: Equatable {
    var version = 0, files = 0, removed = 0
    var servers: [String] = []
    /// Servers whose program the host lacks, and the program.
    var lacking: [String: String] = [:]
    var github = false

    init?(_ output: Data) {
        guard let line = String(decoding: output, as: UTF8.self).split(separator: "\n").last,
              let report = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let version = report["version"] as? Int else { return nil }
        self.version = version
        files = report["files"] as? Int ?? 0
        removed = report["removed"] as? Int ?? 0
        servers = report["servers"] as? [String] ?? []
        for entry in report["lacking"] as? [[String: Any]] ?? [] {
            if let server = entry["server"] as? String { lacking[server] = entry["command"] as? String ?? "" }
        }
        github = report["github"] as? Bool ?? false
    }

    var working: [String] { servers.filter { lacking[$0] == nil } }

    var summary: String {
        guard version > 0 else { return "Nothing is kept in your account yet. Sync from a Mac first." }
        return files + removed == 0 ? "Up to date." : "Synced: \(files) files written, \(removed) removed."
    }
}

/// A host's skills and MCP servers: has it apply what the account keeps (the vault, written from
/// a Mac), then lists the servers that run there and the ones whose program it lacks.
struct HostSkillsSync: View {
    let link: HostLink
    @State private var report: VaultReport?
    @State private var problem: String?
    @State private var syncing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SKILLS AND MCP SERVERS").font(Theme.Font.eyebrow).tracking(Theme.Font.eyebrowTracking).foregroundStyle(Theme.inkMuted)
            VStack(alignment: .leading, spacing: 8) {
                Text("Copies the skills, MCP servers and GitHub login your account keeps to \(link.host.name).")
                    .font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                if let problem { Text(problem).font(Theme.Font.caption).foregroundStyle(Theme.danger) }
                if let report {
                    Text(report.summary).font(Theme.Font.body).foregroundStyle(Theme.ink)
                    ForEach(report.working, id: \.self) { server in
                        Label(server, systemImage: "server.rack").font(Theme.Font.body).foregroundStyle(Theme.ink)
                    }
                    ForEach(report.lacking.sorted { $0.key < $1.key }, id: \.key) { server, command in
                        Text("\(server) won't start: \(command) isn't installed there.").font(Theme.Font.caption).foregroundStyle(Theme.danger)
                    }
                    Text(report.github ? "GitHub: signed in." : "GitHub: not signed in there.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
                }
                Button(syncing ? "Syncing…" : "Sync now") { Task { await sync() } }
                    .buttonStyle(SolidButton())
                    .disabled(syncing || link.phase != .connected)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        }
    }

    private func sync() async {
        withAnimation(.snappy) { syncing = true; problem = nil }
        defer { withAnimation(.snappy) { syncing = false } }
        guard let ran = await link.run("agentboard", ["vault", "pull"]) else {
            return problem = "Couldn't reach \(link.host.name). It may be offline."
        }
        guard ran.status == 0, let parsed = VaultReport(ran.output) else {
            return problem = "Not synced. Open the hosts menu on a Mac for details."
        }
        withAnimation(.smooth) { report = parsed }
    }
}
