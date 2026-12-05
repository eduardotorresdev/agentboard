import SwiftUI

/// A script from a folder's package.json, with the command that runs it, as the Mac's
/// `PackageScript` (Sources/AgentBoard/Runners/RunnerDialog.swift).
struct PackageScript: Identifiable, Hashable {
    let name: String
    let body: String
    let command: String
    var id: String { name }

    static let lockfiles = [("pnpm-lock.yaml", "pnpm"), ("yarn.lock", "yarn"), ("bun.lockb", "bun"), ("bun.lock", "bun")]

    /// Every script of `folder`'s package.json on the host, run with the project's package manager.
    @MainActor static func read(in folder: String, on link: HostLink) async -> [PackageScript] {
        let limit = 1024 * 1024
        guard let result = try? await link.ask("fs.read", ["path": folder + "/package.json", "range": ["offset": 0, "length": limit + 1]]),
              let data = (result["data"] as? String).flatMap({ Data(base64Encoded: $0) }), data.count <= limit else { return [] }
        var folders = [folder]
        while let last = folders.last, last != "/", !last.isEmpty { folders.append((last as NSString).deletingLastPathComponent) }
        let paths = folders.flatMap { folder in (lockfiles.map(\.0) + [".git"]).map { (folder as NSString).appendingPathComponent($0) } }
        let entries = (try? await link.ask("fs.stat", ["paths": paths]))?["entries"] as? [[String: Any]] ?? []
        let present = Set(entries.filter { $0["kind"] as? String != "missing" }.compactMap { $0["name"] as? String })
        return scripts(in: data, manager: manager(in: folders, present: present.contains))
    }

    /// The first lockfile from the first folder up, stopping at the repository's root; npm when none.
    static func manager(in folders: [String], present: (String) -> Bool) -> String {
        for folder in folders {
            if let match = lockfiles.first(where: { present((folder as NSString).appendingPathComponent($0.0)) }) { return match.1 }
            if present((folder as NSString).appendingPathComponent(".git")) { break }
        }
        return "npm"
    }

    static func scripts(in data: Data, manager: String) -> [PackageScript] {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let scripts = json["scripts"] as? [String: String] else { return [] }
        return scripts.keys.sorted().map { name in
            PackageScript(name: name, body: scripts[name] ?? "", command: manager == "npm" ? "npm run \(name)" : "\(manager) \(name)")
        }
    }

    /// The script that most likely starts the project: `dev`, then `start`, `serve`…
    static func likeliest(in scripts: [PackageScript]) -> PackageScript? {
        ["dev", "start", "serve", "watch", "preview", "storybook"].lazy.compactMap { name in scripts.first { $0.name == name } }.first ?? scripts.first
    }
}

/// What a new runner runs, as the Mac's runner dialog: its name, a script of the folder's
/// package.json or a typed command, and the folder (the worktree's, or one inside it).
struct RunnerSheet: View {
    let link: HostLink
    let worktree: String
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var command = ""
    @State private var folder = ""
    @State private var scripts: [PackageScript] = []

    private var directory: String { CanvasTemplate.Card.resolve(folder.trimmingCharacters(in: .whitespaces), in: worktree) }
    private var trimmed: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("Name", text: $name, prompt: Text("Named after the command")) } header: { Text("Name") }
                if !scripts.isEmpty {
                    Section {
                        Picker("Script", selection: Binding(get: { scripts.first { $0.command == command }?.name ?? "" },
                                                            set: { picked in command = scripts.first { $0.name == picked }?.command ?? command })) {
                            Text("Typed command").tag("")
                            ForEach(scripts) { Text($0.name).tag($0.name) }
                        }
                    } footer: { Text("Fills in the command from the folder's package.json.") }
                }
                Section {
                    TextField("Command", text: $command, prompt: Text("npm run dev")).font(Theme.Font.mono)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Command") } footer: { Text(trimmed.isEmpty ? "Empty: opens a plain shell to type into." : "Runs in the folder below.") }
                Section {
                    TextField("Folder", text: $folder, prompt: Text("The worktree's folder")).font(Theme.Font.mono)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                } header: { Text("Folder") } footer: { Text("A path inside the worktree, or a full path on the host.") }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.surface)
            .navigationTitle("New runner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(trimmed.isEmpty ? "Open terminal" : "Start runner") {
                        link.addRunner(trimmed, to: worktree, named: name.trimmingCharacters(in: .whitespaces), in: directory)
                        dismiss()
                    }
                }
            }
            .task(id: directory) {
                let found = await PackageScript.read(in: directory, on: link)
                let previous = scripts.first { $0.command == command }
                scripts = found
                // A typed command stays; one taken from the old folder's scripts follows the new folder.
                if command.isEmpty || previous != nil {
                    command = (found.first { $0.name == previous?.name } ?? PackageScript.likeliest(in: found))?.command ?? command
                }
            }
        }
        .tint(Theme.accentText)
    }
}
