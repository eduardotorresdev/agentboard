import AgentRuntime
import Foundation
import SwiftUI

/// Whom a composer writes to, an agent or a chat by its `id`, and what its app does for it.
@MainActor
public struct ComposerTarget {
    public let id: UUID
    public let placeholder: String
    /// Why nothing can be sent now, or nil.
    public var blocker: String?
    /// Someone it reaches is in the middle of a turn: Send now interrupts.
    public var working = false
    /// What the app has to say about the last message, until the text changes.
    public var notice: String?
    public var clearNotice: () -> Void = {}
    public var uploads: [Upload] = []
    /// A chat's agents: offered first after `@`.
    public var members: [UUID] = []
    /// The board's elements, for `@`.
    public var elements: () -> [BoardMention] = { [] }
    /// The agents elsewhere that fit a query, for `@@`.
    public var remote: (_ query: String) -> [PickerItem] = { _ in [] }
    /// The commands `/` offers; asked only when a draft starts with one.
    public var commands: () -> [AgentCommand] = { [] }
    /// Whether the pasteboard holds something to attach rather than text to paste, and attaching it.
    public var takes: (PlatformPasteboard) -> Bool = { _ in false }
    public var attach: (PlatformPasteboard) -> Void = { _ in }
    public var attachFiles: ([URL]) -> Void = { _ in }
    /// A command went: it may have opened a menu that wants the keys.
    public var sentCommand: ((PlatformView) -> Void)?
    /// Sends the draft with its files (paths on the agent's machine), now or once the turn ends.
    /// Answers why it couldn't, and the draft stays; nil when it went.
    public let send: (_ draft: NSAttributedString, _ files: [String], _ now: Bool) -> String?

    public init(id: UUID, placeholder: String, send: @escaping (_ draft: NSAttributedString, _ files: [String], _ now: Bool) -> String?) {
        (self.id, self.placeholder, self.send) = (id, placeholder, send)
    }

    var mentionables: [BoardMention] {
        let all = elements()
        return all.filter { members.contains($0.id) } + all.filter { !members.contains($0.id) }
    }
}

/// A file on its way to a host, and the share of it sent; nil when that isn't known.
public struct Upload: Identifiable, Sendable {
    public let id = UUID()
    public let name: String
    public var progress: Double?

    public init(name: String, progress: Double? = nil) { (self.name, self.progress) = (name, progress) }
}

/// What a composer shows besides its text, kept while its view comes and goes.
@MainActor
@Observable
public final class ComposerModel {
    /// Files going with the next message, as their paths on the agent's machine.
    public var files: [String] = []
    /// Why the last send didn't go, shown until the text changes.
    var notice: String?
    /// Nothing but spaces.
    var isEmpty = true
    /// Nothing at all: the placeholder shows.
    var isBlank = true
    /// The whole text's height at the field's width.
    var textHeight = ComposerTextView.height(lines: 1)
    /// The composer's height on screen, rows above and below the text included.
    @ObservationIgnored public internal(set) var height = ComposerTextView.height(lines: 1)
    let picker = MentionPickerModel()
    @ObservationIgnored weak var view: ComposerTextView?
}

/// Unsent composer text by card: kept while its view comes and goes, and across launches.
@MainActor
public enum ComposerDrafts {
    private static var models: [UUID: ComposerModel] = [:]
    /// Serialized drafts, read from the data folder once and written back on each change.
    private static var saved: [String: String] = {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }()
    private static var file: URL {
        #if os(macOS)
        DataFolder.url.appendingPathComponent("composer-drafts.json")
        #else
        URL.applicationSupportDirectory.appendingPathComponent("composer-drafts.json")
        #endif
    }
    private static var pendingWrite: DispatchWorkItem?

    public static func model(_ id: UUID) -> ComposerModel {
        if let model = models[id] { return model }
        let model = ComposerModel()
        models[id] = model
        return model
    }

    /// Puts the cursor in the card's composer; false when it has none on screen.
    @discardableResult
    public static func focus(_ id: UUID) -> Bool {
        guard let view = models[id]?.view, let window = view.window else { return false }
        #if os(macOS)
        return window.makeFirstResponder(view)
        #else
        _ = window
        return view.becomeFirstResponder()
        #endif
    }

    public static func text(_ id: UUID) -> String { saved[id.uuidString] ?? "" }

    public static func save(_ text: String, for id: UUID) {
        guard self.text(id) != text else { return }
        saved[id.uuidString] = text.isEmpty ? nil : text
        changed()
    }

    /// Adds files to the next message, by their paths on the agent's machine.
    public static func add(_ paths: [String], to id: UUID) {
        let model = model(id)
        withAnimation(.snappy) { model.files += paths.filter { !model.files.contains($0) } }
        changed()
    }

    /// The card is gone: so is its draft.
    public static func forget(_ id: UUID) {
        models[id] = nil
        save("", for: id)
    }

    /// A prompt the core gave back: in front of whatever the user wrote since.
    public static func restore(_ text: String, for id: UUID) {
        let current = self.text(id)
        save(current.isEmpty ? text : text + " " + current, for: id)
        models[id]?.view?.load(self.text(id))
    }

    /// Written once the typing pauses: a file write on every key stalls the field.
    static func changed() {
        pendingWrite?.cancel()
        let write = DispatchWorkItem { flush() }
        pendingWrite = write
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: write)
    }

    /// Writes the drafts still waiting to be written; the app calls it as it leaves.
    public static func flush() {
        guard let write = pendingWrite else { return }
        write.cancel()
        pendingWrite = nil
        // Attached files come back as paths in the text after a relaunch.
        var drafts = saved
        for (id, model) in models where !model.files.isEmpty {
            drafts[id.uuidString] = [text(id), typed(model.files)].filter { !$0.isEmpty }.joined(separator: " ")
        }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(drafts).write(to: file, options: [.atomic])
    }

    /// Paths as a shell takes them, the way a terminal types a dropped file: special
    /// characters escaped, separated by spaces.
    public nonisolated static func typed(_ paths: [String]) -> String {
        paths.map { path in
            path.unicodeScalars.map { " \\'\"()[]{}&;|<>$`!*?#~".unicodeScalars.contains($0) ? "\\" + String($0) : String($0) }.joined()
        }.joined(separator: " ") + (paths.isEmpty ? "" : " ")
    }
}
