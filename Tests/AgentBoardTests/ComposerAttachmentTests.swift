import AppKit
import Foundation
import Testing
@testable import ComposerKit

struct ComposerAttachmentTests {
    @Test func aLongNameKeepsItsExtension() {
        #expect(Attachment.short("notes.pdf") == "notes.pdf")
        #expect(Attachment.short("arquivo-fulano-de-tal-2026.pdf") == "arquivo-fulano-d….pdf")
        #expect(Attachment.short("a-very-long-name-without-one") == "a-very-long-name…")
    }

    @Test func everyKindHasASymbolThatExists() {
        #expect(Attachment.symbol(for: "a.PDF") == "doc.richtext")
        #expect(Attachment.symbol(for: "a.png") == "photo")
        #expect(Attachment.symbol(for: "a.csv") == "tablecells")
        #expect(Attachment.symbol(for: "a.ts") == "chevron.left.forwardslash.chevron.right")
        #expect(Attachment.symbol(for: "a.swift") == "chevron.left.forwardslash.chevron.right")
        #expect(Attachment.symbol(for: "a.zip") == "doc.zipper")
        #expect(Attachment.symbol(for: "Makefile") == "doc")
        for symbol in Attachment.symbols.map(\.symbol) + Attachment.types.map(\.symbol) {
            #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil, "\(symbol)")
        }
    }

    /// A file shows at once and holds the message until it is on the agent's machine.
    @MainActor @Test func aFileOnItsWayHoldsTheMessage() {
        var sent: [[String]] = []
        let target = ComposerTarget(id: UUID(), placeholder: "") { _, files, _ in sent.append(files); return nil }
        defer { ComposerDrafts.forget(target.id) }
        let view = ComposerTextView(), model = ComposerDrafts.model(target.id)
        view.target = target
        let files = ComposerDrafts.attach(["a.pdf", "gone.txt"], sending: true, to: target.id)
        #expect(model.files.map(\.progress) == [0, 0])
        view.submit()
        #expect(sent.isEmpty)
        ComposerDrafts.progress(0.5, of: files[0], in: target.id)
        #expect(model.files[0].progress == 0.5)
        ComposerDrafts.attached(files[0], at: "/host/a.pdf", in: target.id)
        #expect(model.isSending)
        // It couldn't get there: its card goes, and the message is free.
        ComposerDrafts.attached(files[1], at: nil, in: target.id)
        view.submit()
        #expect(sent == [["/host/a.pdf"]])
        #expect(model.files.isEmpty)
        // One the user took out meanwhile stays out.
        let removed = ComposerDrafts.attach(["b.pdf"], sending: true, to: target.id)
        model.files = []
        ComposerDrafts.attached(removed[0], at: "/host/b.pdf", in: target.id)
        #expect(model.files.isEmpty)
    }
}
