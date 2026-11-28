import AgentRuntime
import SwiftUI

/// The Mac's `DecisionMetrics`, in board points.
enum DecisionMetrics {
    static let width: CGFloat = 640
    static let evidenceAspect: CGFloat = 640 / 360
    static let wedge = CGSize(width: 22, height: 20)
    static let wedgeTop: CGFloat = 10
    static let band: CGFloat = 40
    /// Between the wedge's tip and the card.
    static let gap: CGFloat = 6
}

/// The Mac's balloon on the board: a surface panel with dialog corners under an accent-soft
/// band, and the band's wedge at its side, pointing right at the agent's card.
struct BalloonShape<Band: View, Content: View>: View {
    @ViewBuilder let band: Band
    @ViewBuilder let content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                BalloonBand { band }
                content
            }
            .frame(width: DecisionMetrics.width)
            .background(Theme.surface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.dialog, style: .continuous))
            Wedge().fill(Theme.accentSoft)
                .frame(width: DecisionMetrics.wedge.width, height: DecisionMetrics.wedge.height)
                .padding(.top, DecisionMetrics.wedgeTop)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct Wedge: Shape {
        func path(in rect: CGRect) -> Path {
            Path { path in
                path.move(to: rect.origin)
                path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
                path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                path.closeSubpath()
            }
        }
    }
}

/// The accent-soft strip at the top of a balloon or a decision sheet.
struct BalloonBand<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { content }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: DecisionMetrics.band, alignment: .leading)
            .background(Theme.accentSoft)
    }
}

/// An agent's decisions on the canvas, as the Mac's balloon lays them out. Tapping it opens the
/// decision as a sheet at full size, where it is answered.
struct DecisionBalloon: View {
    let link: HostLink
    let sequence: HostLink.DecisionSequence
    let name: String
    let place: String
    @State private var reading = false

    var body: some View {
        BalloonShape {
            DecisionBandContent(sequence: sequence, name: name, place: place)
        } content: {
            DecisionBody(link: link, decision: sequence.shown, name: name, interactive: false)
        }
        .contentShape(Rectangle())
        .onTapGesture { reading = true }
        .sheet(isPresented: $reading) { DecisionSheet(link: link, agent: sequence.shown.agent, name: name, place: place) }
        #if DEBUG
        // `-readDecision YES`: opens the sheet as a tap would, for screenshots.
        .task { if UserDefaults.standard.bool(forKey: "readDecision") { reading = true } }
        #endif
    }
}

/// A decision at reading size: the balloon's band, then its evidence and its ask, live.
struct DecisionSheet: View {
    let link: HostLink
    let agent: UUID
    let name: String
    let place: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let sequence = link.decisionSequence(of: agent)
        ScrollView {
            if let sequence {
                VStack(alignment: .leading, spacing: 0) {
                    BalloonBand { DecisionBandContent(sequence: sequence, name: name, place: place) }
                    DecisionBody(link: link, decision: sequence.shown, name: name, interactive: true)
                }
            }
        }
        .background(Theme.surface)
        .presentationDetents([.large, .medium])
        .presentationCornerRadius(Theme.Radius.dialog)
        // Nothing left to show (answered with OK, or the agent closed it): the sheet goes too.
        .onChange(of: sequence == nil) { _, gone in if gone { withAnimation(.snappy) { dismiss() } } }
    }
}

/// Family, place, agent and where this question is in the agent's run.
struct DecisionBandContent: View {
    let sequence: HostLink.DecisionSequence
    let name: String
    let place: String

    var body: some View {
        if !sequence.shown.family.isEmpty {
            Text(sequence.shown.family.capitalized)
                .font(Theme.Font.caption.weight(.semibold))
                .foregroundStyle(Theme.deep)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Theme.accentTint, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
        }
        if !place.isEmpty {
            Text(place).font(Theme.Font.label).foregroundStyle(Theme.deep).lineLimit(1).truncationMode(.middle).layoutPriority(1)
        }
        Text(name).font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.ink).lineLimit(1)
        Spacer(minLength: 0)
        if sequence.total > 1 {
            Text("\(sequence.position) of \(sequence.total)")
                .font(Theme.Font.label)
                .foregroundStyle(Theme.ink)
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(sequence.position)))
                .animation(.snappy, value: sequence.position)
                .accessibilityLabel("Question \(sequence.position) of \(sequence.total)")
        }
    }
}

/// The Mac balloon's head, evidence and ask. On the canvas it only shows (`interactive` false);
/// in the sheet the user picks, writes a redirect, sends and undoes.
struct DecisionBody: View {
    let link: HostLink
    let decision: Decision
    let name: String
    let interactive: Bool

    @State private var card = 0
    @State private var picked: Int?
    @State private var text = ""
    @FocusState private var typing: Bool

    private var variants: [Decision.Variant] { decision.ask.variants }
    private var isChoice: Bool { !variants.isEmpty }
    private var typed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The answer in its undo window: the link keeps it, so it is sent whatever happens to this view.
    private var pending: HostLink.PendingAnswer? {
        link.pendingAnswers[decision.agent].flatMap { $0.decision == decision.id ? $0 : nil }
    }
    private var secondsLeft: Int { pending?.secondsLeft ?? 0 }
    private var answered: Decision.Answer? { pending?.answer ?? decision.answer }
    /// The alternative a redirect is about: one is picked and there are words too.
    private var about: Decision.Variant? {
        guard !typed.isEmpty, let picked, picked < variants.count else { return nil }
        return variants[picked]
    }
    private var canSend: Bool { !isChoice || picked != nil || !typed.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            head
            if !decision.cards.isEmpty { evidence }
            ask
        }
        .allowsHitTesting(interactive)
        // The next question starts clean.
        .onChange(of: decision.id) {
            card = 0
            picked = nil
            text = ""
        }
    }

    // MARK: Head

    private var head: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(decision.framing)
                .font(Theme.Font.headline)
                .tracking(Theme.Font.headlineTracking)
                .foregroundStyle(Theme.ink)
            Text(decision.blocking ? "Blocking: the agent waits for your answer."
                : "Provisional: the agent continues with this version until you answer.")
                .font(Theme.Font.label.weight(.regular))
                .foregroundStyle(Theme.inkMuted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    // MARK: Evidence

    private var evidence: some View {
        let cards = decision.cards
        let current = cards[min(card, cards.count - 1)]
        return VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .aspectRatio(DecisionMetrics.evidenceAspect, contentMode: .fit)
                .overlay { shown(current) }
                .background(Theme.surfaceDeep)
                .task(id: card) { for id in [current.evidence.image?.after, current.evidence.image?.before].compactMap({ $0 }) { media(id).map { link.fetch($0.file) } } }
            if !current.pins.isEmpty || current.reference != nil {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(current.pins.enumerated()), id: \.offset) { index, pin in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            PinMark(number: index + 1)
                            Text(pin.question).font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.ink)
                        }
                    }
                    if let reference = current.reference {
                        Text(reference).font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.inkMuted)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 9)
                .background(Theme.surfaceDeep)
            }
            HStack(spacing: 8) {
                ForEach(Array(cards.enumerated()), id: \.offset) { index, each in
                    let on = index == min(card, cards.count - 1)
                    Button { withAnimation(.snappy) { card = index } } label: {
                        Text("\(index + 1) - \(each.claim)")
                            .font(Theme.Font.caption.weight(on ? .semibold : .regular))
                            .foregroundStyle(on ? Theme.deep : Theme.ink)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                            .background(on ? Theme.accentTint : Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(cards.count == 1)
                }
            }
            .padding(.horizontal, 16).padding(.top, 10)
        }
    }

    @ViewBuilder private func shown(_ current: Decision.Card) -> some View {
        if let image = current.evidence.image {
            if let after = picture(image.after) {
                BeforeAfter(before: image.before.flatMap(picture(_:)).map { AnyView(fitted($0)) }, after: AnyView(fitted(after)),
                            aspect: after.size, pins: current.pins)
            } else {
                unavailable(media(image.after) == nil ? "This image is no longer on the board." : "")
            }
        } else if let diagram = current.evidence.diagram {
            BeforeAfter(before: diagram.before.map { AnyView(DiagramPicture(svg: $0)) }, after: AnyView(DiagramPicture(svg: diagram.svg)),
                        aspect: (try? SVGDiagram(diagram.svg))?.viewBox.size ?? .zero, pins: current.pins)
                .padding(12)
        } else {
            let id = current.evidence.browser?.id ?? current.evidence.video?.id
            let card = media(id).map(\.name) ?? link.elements.first { $0.id == id }?.name ?? "Browser"
            unavailable("The evidence is the card “\(card)”, connected to this agent.")
        }
    }

    private func media(_ id: UUID?) -> Media? { link.media.first { $0.id == id } }

    private func picture(_ id: UUID) -> UIImage? {
        guard let item = media(id), let data = link.files[item.file] else { return nil }
        return Thumbnails.image(item.file, data: data, width: DecisionMetrics.width)
    }

    private func fitted(_ image: UIImage) -> some View {
        Image(uiImage: image).resizable().aspectRatio(contentMode: .fit)
    }

    private func unavailable(_ text: String) -> some View {
        Text(text).font(Theme.Font.body).foregroundStyle(Theme.inkMuted).multilineTextAlignment(.center).padding(24)
    }

    // MARK: Ask

    private var ask: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(decision.ask.question).font(Theme.Font.heading).foregroundStyle(Theme.ink)
            let chosen = chosenRow
            if isChoice, answered == nil || chosen != nil {
                VStack(spacing: 6) {
                    ForEach(Array(variants.enumerated()), id: \.offset) { index, variant in
                        row(index, title: variant.title, detail: variant.detail, chosen: chosen)
                    }
                    row(variants.count, title: "Use Recommended", detail: "The agent picks now and tells you which.", chosen: chosen)
                }
            }
            if let answered {
                done(answered, namesAnswer: chosen == nil)
            } else {
                field
                Text(hint).font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16).padding(.vertical, 14)
        .animation(.snappy, value: answered)
        .animation(.snappy, value: decision.echo)
    }

    /// The row the answer picked, once answered; a redirect picks none.
    private var chosenRow: Int? {
        switch answered {
        case .option(let letter): variants.firstIndex { $0.letter == letter }
        case .useRecommended: variants.count
        default: nil
        }
    }

    private func row(_ index: Int, title: String, detail: String?, chosen: Int?) -> some View {
        let on = (answered == nil ? picked : chosen) == index
        return Button { pick(index) } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Theme.Font.label).foregroundStyle(on ? Theme.deep : Theme.ink)
                if let detail {
                    Text(detail).font(Theme.Font.label.weight(.regular)).foregroundStyle(on ? Theme.deep : Theme.inkMuted)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 9).padding(.vertical, 7)
            .frame(minHeight: interactive ? 44 : 0)
            .background(on ? Theme.accentTint : Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(answered != nil)
        .opacity(answered != nil && !on ? 0.45 : 1)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("decisionRow-\(index)")
    }

    private var field: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                if let about {
                    Button { picked = nil } label: {
                        Text("About \(about.letter) ×")
                            .font(Theme.Font.caption.weight(.semibold))
                            .foregroundStyle(Theme.deep)
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .background(Theme.accentTint, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Drop this from the redirect")
                }
                TextField("Tell the agent what to change…", text: $text)
                    .font(Theme.Font.body)
                    .foregroundStyle(Theme.ink)
                    .focused($typing)
                    .submitLabel(.send)
                    .onSubmit(send)
                    .accessibilityLabel("Redirect")
                    .accessibilityIdentifier("decisionRedirect")
            }
            .padding(.horizontal, 8)
            .frame(height: 44)
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                    .strokeBorder(typing ? Theme.accent : Theme.line.opacity(0.28), lineWidth: typing ? 2 : 1)
            }
            if canSend {
                Button(action: send) {
                    Text(typed.isEmpty ? "OK" : "Redirect").contentTransition(.interpolate)
                        .font(Theme.Font.label)
                        .foregroundStyle(Theme.onAccent)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .transition(.scale(scale: 0.8, anchor: .trailing).combined(with: .opacity))
                .accessibilityIdentifier("decisionSend")
            }
        }
        .animation(.snappy, value: canSend)
        .animation(.snappy, value: typed.isEmpty)
    }

    private var hint: String {
        if !typed.isEmpty {
            return about.map { "Redirect: sends your words about \($0.title); no alternative is picked." }
                ?? "Redirect: sends your words; the agent reworks this."
        }
        guard isChoice else { return "OK: keeps this version; the agent carries on." }
        guard let picked else { return "Pick an alternative, or tell the agent what to change." }
        return picked == variants.count ? "OK: the agent picks now and tells you which."
            : "OK: goes with \(variants[picked].title); the agent carries on."
    }

    @ViewBuilder private func done(_ answer: Decision.Answer, namesAnswer: Bool) -> some View {
        HStack(spacing: 10) {
            if namesAnswer {
                Text("You answered: \(decision.title(of: answer))").font(Theme.Font.heading).foregroundStyle(Theme.ink)
            }
            Spacer(minLength: 0)
            if pending != nil, secondsLeft > 0 {
                HStack(spacing: 3) {
                    ForEach(0 ..< HostLink.undoSeconds, id: \.self) { second in
                        Rectangle().fill(second < secondsLeft ? Theme.accent : Theme.surfaceDeep).frame(width: 14, height: 4)
                    }
                }
                Text("Sends in \(secondsLeft)s").font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.inkMuted).monospacedDigit()
                Button { withAnimation(.snappy) { link.undoAnswer(of: decision.agent) } } label: {
                    Text("Undo")
                        .font(Theme.Font.label)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 12)
                        .frame(height: 44)
                        .background(Theme.surfaceDeep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("decisionUndo")
            } else if decision.echo == nil {
                Text("Sent").font(Theme.Font.label.weight(.regular)).foregroundStyle(Theme.inkMuted)
            }
        }
        if let echo = decision.echo {
            Text("\(name) - \(echo)")
                .font(Theme.Font.label.weight(.regular))
                .foregroundStyle(Theme.deep)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10).padding(.vertical, 9)
                .background(Theme.accentSoft, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                .transition(.opacity)
        }
    }

    // MARK: Answering

    private func pick(_ index: Int) {
        guard isChoice, answered == nil, index <= variants.count else { return }
        withAnimation(.snappy) { picked = picked == index ? nil : index }
    }

    /// Text wins: a redirect carries the picked alternative's letter and picks nothing.
    private func send() {
        guard canSend, answered == nil else { return }
        let answer: Decision.Answer
        if !typed.isEmpty {
            answer = .redirect(about.map { "About \($0.title): \(typed)" } ?? typed)
        } else if !isChoice {
            answer = .ok
        } else if let picked {
            answer = picked == variants.count ? .useRecommended : .option(variants[picked].letter)
        } else { return }
        typing = false
        withAnimation(.snappy) { link.answer(decision, answer) }
    }
}

/// The before and after of one screen (pictures or diagrams) behind a divider the user drags.
private struct BeforeAfter: View {
    let before: AnyView?
    let after: AnyView
    /// The evidence's own size, to place pins where it lands once fitted.
    let aspect: CGSize
    let pins: [Decision.Pin]
    /// Where the divider stands, 0 to 1 from the left: before on its left, after on its right.
    @State private var position: CGFloat = 0.5

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack(alignment: .topLeading) {
                if let before {
                    before.frame(width: size.width, height: size.height)
                        .mask(alignment: .leading) { Rectangle().frame(width: size.width * position) }
                    after.frame(width: size.width, height: size.height)
                        .mask(alignment: .trailing) { Rectangle().frame(width: size.width * (1 - position)) }
                    Rectangle().fill(Theme.accent).frame(width: 2, height: size.height).offset(x: size.width * position - 1)
                    Image(systemName: "chevron.left.chevron.right")
                        .font(Theme.Font.caption.weight(.bold))
                        .foregroundStyle(Theme.onAccent)
                        .frame(width: 28, height: 56)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .offset(x: size.width * position - 14, y: size.height - 64)
                    label("Before").opacity(position < 0.14 ? 0 : 1).padding(8)
                    label("After").opacity(position > 0.86 ? 0 : 1).padding(8)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                } else {
                    after.frame(width: size.width, height: size.height)
                }
                let shown = Self.fit(aspect, in: size)
                ForEach(Array(pins.enumerated()), id: \.offset) { index, pin in
                    PinMark(number: index + 1)
                        .position(x: shown.minX + shown.width * pin.x, y: shown.minY + shown.height * pin.y)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                guard before != nil else { return }
                position = min(1, max(0, drag.location.x / size.width))
            }, isEnabled: before != nil)
        }
        .clipped()
        .accessibilityElement()
        .accessibilityLabel(before == nil ? "Evidence" : "Before and after")
        .accessibilityValue(before == nil ? "" : "\(Int(position * 100))%")
        .accessibilityAdjustableAction { direction in
            guard before != nil else { return }
            withAnimation(.snappy) { position = min(1, max(0, position + (direction == .increment ? 0.1 : -0.1))) }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(Theme.Font.caption.weight(.semibold))
            .foregroundStyle(Theme.ink)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.thumb, style: .continuous))
    }

    /// Where a picture of `image` size lands when fitted in `size`.
    static func fit(_ image: CGSize, in size: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0 else { return CGRect(origin: .zero, size: size) }
        let scale = min(size.width / image.width, size.height / image.height)
        let fitted = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2, width: fitted.width, height: fitted.height)
    }
}

private struct PinMark: View {
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(Theme.Font.caption.weight(.bold))
            .foregroundStyle(Theme.onDeep)
            .frame(width: 20, height: 20)
            .background(Theme.deep, in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }
}

/// A decision's diagram, drawn from its vector at the screen's pixel density.
struct DiagramPicture: View {
    let svg: String
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        if let diagram = try? SVGDiagram(svg) {
            GeometryReader { proxy in
                if let image = diagram.image(size: proxy.size, scale: displayScale) {
                    Image(uiImage: UIImage(cgImage: image, scale: displayScale, orientation: .up))
                }
            }
            .aspectRatio(diagram.viewBox.width / diagram.viewBox.height, contentMode: .fit)
            .accessibilityIdentifier("decisionDiagram")
        } else {
            Text("This diagram can't be drawn.").font(Theme.Font.caption).foregroundStyle(Theme.inkMuted)
        }
    }
}
