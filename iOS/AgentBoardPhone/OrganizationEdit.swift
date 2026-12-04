import Foundation

/// Makes and renames organizations on a Mac host, as the Mac's `ProjectStore.addOrganization` and
/// `updateOrganization` do: a row in its database, then the notification its ProjectStore reloads on
/// (and from there its catalog reaches the phone). The organization's own folder is made when an
/// agent first starts in it.
enum OrganizationEdit {
    /// `$1` the id, `$2` the name, `$3` the palette color; an existing one keeps its color and icon.
    static let saveScript = #"""
    f=$(agentboard data-folder 2>/dev/null) || exit 3
    command -v sqlite3 >/dev/null || exit 3
    q() { printf %s "$1" | sed "s/'/''/g"; }
    sqlite3 "${f%/}/agentboard.sqlite" ".timeout 3000" "INSERT INTO organizations (id, name, color) VALUES ('$(q "$1")', '$(q "$2")', $3) ON CONFLICT(id) DO UPDATE SET name = excluded.name" >/dev/null || exit 5
    notifyutil -p dev.agentboard.workspaces 2>/dev/null; true
    """#

    /// The name as the Mac takes it: trimmed, and never empty.
    static func clean(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Saves `id` with `name` (a new one takes `color`); false when the host couldn't.
    @MainActor static func save(_ id: UUID, name: String, color: Int, on link: HostLink) async -> Bool {
        guard let name = clean(name) else { return false }
        return await link.run("sh", ["-c", saveScript, "sh", id.uuidString, name, String(color)])?.status == 0
    }
}
