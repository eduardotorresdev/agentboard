import AgentRuntime
import Foundation

/// Simulator cards: the same devices the board and the agents drive.
extension SimulatorStore: StreamSource {
    func stream(_ card: UUID, to sink: @escaping StreamTaps.Sink) -> (() -> Void)? {
        switch record(card)?.platform {
        case .ios: ios.stream(card, to: sink)
        case .android: android.stream(card, to: sink)
        case nil: nil
        }
    }

    func input(_ card: UUID, _ event: StreamWire.Input) {
        switch event {
        case .touch(let phase, let x, let y): touch(card, phase, at: CGPoint(x: x, y: y))
        case .scroll(let x, let y, let dx, let dy): scroll(card, at: CGPoint(x: x, y: y), by: CGSize(width: dx, height: dy))
        case .key(let usage?, _, let down, let characters): key(card, usage: usage, down: down, characters: characters)
        case .key(nil, let name?, true, _): Task { try? await press(card, name) }
        case .key: break
        case .text(let text): type(card, text)
        case .button(let name): button(card, name)
        }
    }

    func requestKeyFrame(_ card: UUID) {
        switch record(card)?.platform {
        case .ios: ios.requestKeyFrame(card)
        case .android: android.requestKeyFrame(card)
        case nil: break
        }
    }
}

/// Browser cards: the page as H.264 (encoded here only while someone watches), input as the
/// card's own.
extension BrowserStore: StreamSource {
    func stream(_ card: UUID, to sink: @escaping StreamTaps.Sink) -> (() -> Void)? {
        guard pages[card] != nil else { return nil }
        let first = !taps.watched(card)
        // A stale header from an earlier stream would reach the first watcher before the new one.
        if first { taps.reset(card) }
        let id = taps.add(card, sink)
        // A later watcher got the cached header from `add`; it only needs a key frame.
        if first { resumeStream(card) } else { requestKeyFrame(card) }
        return { [weak self] in
            guard let self, self.taps.remove(card, id) else { return }
            self.tabs[card]?.stopStream()
        }
    }

    func input(_ card: UUID, _ event: StreamWire.Input) {
        switch event {
        case .touch(let phase, let x, let y): input(card, ["kind": phase, "x": x, "y": y])
        // The stream's deltas are how far the content moves; a wheel's, how far the page scrolls.
        case .scroll(let x, let y, let dx, let dy): input(card, ["kind": "wheel", "x": x, "y": y, "dx": -dx, "dy": -dy])
        case .key(_, let name?, true, _): input(card, ["kind": "key", "key": name])
        case .key: break
        case .text(let text): input(card, ["kind": "text", "text": text])
        case .button: break
        }
    }

    func requestKeyFrame(_ card: UUID) { tabs[card]?.requestKeyFrame() }

    /// A watched page that failed (it crashed) opens again by itself, whether or not the Mac
    /// board shows the card; `resumeStream` then restarts its stream.
    func recoverStream(_ card: UUID) {
        guard taps.watched(card), case .failed = pages[card]?.phase else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard taps.watched(card) else { return }
            reopen(card)
        }
    }

    /// The card's page is open (again: its profile or device changed): a stream watching it
    /// starts over on it, header first.
    func resumeStream(_ card: UUID) {
        guard taps.watched(card), let tab = tabs[card], pages[card]?.phase == .open else { return }
        taps.reset(card)
        taps.send(card, .header(.init(kind: "h264", width: tab.size.width, height: tab.size.height, units: "points")))
        let taps = taps
        tab.startStream { taps.send(card, .video($0)) }
    }
}
