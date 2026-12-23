import SwiftUI

/// The field the user writes to agents in, the same for an agent and a chat, on the Mac and the
/// phone: `@` mentions board elements, `@@` agents of other worktrees. It floats on glass over
/// what is behind it and grows upward with the text, then scrolls. On the Mac Return sends and
/// Shift-Return breaks the line; on the phone Return breaks it.
public struct Composer<Attach: View, Header: View>: View {
    let target: ComposerTarget
    let maxLines: Int
    let attach: Attach
    let header: Header

    /// `attach`: the app's way to pick files, its face a `ComposerButton`. `header`: rows of the
    /// card's own above the text.
    public init(target: ComposerTarget, maxLines: Int = 8, @ViewBuilder attach: () -> Attach, @ViewBuilder header: () -> Header) {
        (self.target, self.maxLines, self.attach, self.header) = (target, maxLines, attach(), header())
    }

    public var body: some View {
        let style = ComposerStyle.shared
        let model = ComposerDrafts.model(target.id)
        let empty = model.isEmpty && model.files.isEmpty
        // A file still on its way holds the message.
        let off = empty || target.blocker != nil || model.isSending
        let notice = model.notice ?? target.notice ?? (empty ? nil : target.blocker)
        VStack(alignment: .leading, spacing: 6) {
            header.padding(.horizontal, ComposerButton.inset)
            if let suggestions = target.suggestions, suggestions.id != model.answered { chips(suggestions, model) }
            if !model.files.isEmpty { files(model) }
            if let notice {
                Text(notice).font(style.caption).foregroundStyle(style.ink).lineLimit(2)
                    .padding(.horizontal, 13).padding(.top, 6)
                    .help(notice)
            }
            HStack(alignment: .bottom, spacing: 0) {
                attach
                    .help(L("Attaches pictures, videos or other files to the message."))
                    .accessibilityLabel(L("Attach"))
                ComposerField(target: target, maxHeight: ComposerTextView.height(lines: maxLines))
                    .frame(height: min(model.textHeight, ComposerTextView.height(lines: maxLines)))
                    .background(alignment: .leading) {
                        if model.isBlank {
                            Text(target.placeholder).font(.system(size: style.textSize)).foregroundStyle(style.muted).lineLimit(1)
                                .padding(.horizontal, ComposerTextView.padding)
                                .accessibilityHidden(true)
                        }
                    }
                if !off && target.working {
                    Button { model.view?.submit(now: true) } label: {
                        Text(L("Send now")).font(style.label).foregroundStyle(style.ink).lineLimit(1)
                            .padding(.horizontal, 10).frame(height: ComposerButton.size)
                            .background(style.accentSoft, in: Capsule())
                            .padding(.vertical, ComposerButton.inset)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help(L("An agent is working. Interrupts it so it reads this now."))
                    .accessibilityHint(L("An agent is working. Interrupts it so it reads this now."))
                    .transition(.opacity)
                }
                Button { model.view?.submit() } label: { ComposerButton(symbol: "arrow.up", on: !off) }
                    .buttonStyle(.plain)
                    .disabled(off)
                    .help(target.blocker ?? (model.isSending ? L("Sends once the files get there.") : target.working ? L("The agent is working: it reads this once its turn ends.")
                                                            : L("Sends the message to the agent (↩). Shift-Return breaks the line.")))
                    .accessibilityLabel(L("Send"))
            }
            ForEach(target.uploads) { UploadRow(upload: $0) }
        }
        .modifier(ComposerGlass())
        .dropDestination(for: URL.self) { urls, _ in
            target.attachFiles(urls)
            return true
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.height = $0 }
        #if os(iOS)
        // Over what is above the composer, which stays as tall as it was.
        .overlay(alignment: .top) {
            if !model.picker.matches.isEmpty {
                MentionList(model: model.picker)
                    .offset(y: -MentionList.height(rows: CGFloat(model.picker.matches.count)) - 6).transition(.opacity)
            }
        }
        .animation(.snappy, value: model.picker.matches.isEmpty)
        #endif
        .animation(.snappy, value: notice)
        .animation(.snappy, value: off)
        .animation(.snappy, value: target.uploads.count)
        .animation(.snappy, value: target.suggestions?.id)
    }

    /// The answers an agent offers to its message, one tap each; the draft stays as it is.
    private func chips(_ suggestions: ComposerTarget.Suggestions, _ model: ComposerModel) -> some View {
        let style = ComposerStyle.shared
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(suggestions.texts, id: \.self) { text in
                    Button {
                        // Gone at once: a second tap would answer twice.
                        if let reason = suggestions.send(text) { model.notice = reason } else { withAnimation(.snappy) { model.answered = suggestions.id } }
                    } label: {
                        Text(text).font(style.label).foregroundStyle(style.ink).lineLimit(1)
                            .padding(.horizontal, 12).frame(height: ComposerButton.size)
                            .background(style.accentSoft, in: Capsule())
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .disabled(target.blocker != nil)
                    .help(L("Sends this answer."))
                }
            }
            .padding(.horizontal, ComposerButton.inset)
        }
        .padding(.top, ComposerButton.inset)
        .transition(.opacity)
    }

    /// The files going with the next message.
    private func files(_ model: ComposerModel) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(model.files) { file in
                    AttachmentCard(file: file) {
                        withAnimation(.snappy) { model.files.removeAll { $0.id == file.id } }
                        ComposerDrafts.changed()
                    }
                }
            }
            .padding(.horizontal, ComposerButton.inset)
        }
        .padding(.top, ComposerButton.inset)
    }
}

/// A round button face, filled with the accent when it can act, in the square one line takes.
public struct ComposerButton: View {
    static let inset: CGFloat = 5
    static var size: CGFloat { ComposerStyle.shared.height - inset * 2 }
    let symbol: String
    let on: Bool

    public init(symbol: String, on: Bool = false) { (self.symbol, self.on) = (symbol, on) }

    public var body: some View {
        let style = ComposerStyle.shared
        Image(systemName: symbol).font(style.label).foregroundStyle(on ? style.onAccent : style.ink)
            .frame(width: Self.size, height: Self.size)
            .background(on ? style.accent : style.control, in: Circle())
            .padding(Self.inset)
            .contentShape(.rect)
    }
}

/// Liquid Glass, tinted so the text stays readable over any terminal; a solid well before macOS 26.
private struct ComposerGlass: ViewModifier {
    func body(content: Content) -> some View {
        let style = ComposerStyle.shared
        let shape = RoundedRectangle(cornerRadius: style.radius, style: .continuous)
        if #available(macOS 26, iOS 26, *) {
            content.glassEffect(.regular.tint(style.well.opacity(0.8)), in: shape)
        } else {
            content.background(style.well, in: shape)
        }
    }
}

/// A file pasted into the terminal, on its way to the host: "Sending name", a bar that eases toward its share, the percent.
private struct UploadRow: View {
    let upload: Upload

    var body: some View {
        let style = ComposerStyle.shared
        HStack(spacing: 8) {
            Text(L("Sending \(upload.name)")).font(style.caption).foregroundStyle(style.ink)
                .lineLimit(1).truncationMode(.middle)
            if let progress = upload.progress {
                GeometryReader { box in
                    ZStack(alignment: .leading) {
                        Capsule().fill(style.control)
                        Capsule().fill(style.accent).frame(width: box.size.width * progress)
                    }
                }
                .frame(height: 5)
                .animation(.smooth(duration: 0.6), value: progress)
                Text("\(Int(progress * 100))%").font(style.caption).monospacedDigit().foregroundStyle(style.muted)
                    .frame(width: 34, alignment: .trailing)
            } else {
                Spacer(minLength: 0)
                ProgressView().controlSize(.mini)
            }
        }
        .frame(height: 20)
        .padding(.horizontal, 8).padding(.bottom, 4)
        .accessibilityElement(children: .combine)
    }
}
