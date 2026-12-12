import AgentRuntime
import Foundation
import notify

/// What the phone asks of this Mac's board that only the Mac can do, such as adding a browser or a
/// simulator card (they run here). The phone writes one JSON file per request into
/// `<data folder>/phone-requests/` over its host link, then posts `changed`; each file is done once
/// and removed.
@MainActor
final class PhoneRequests {
    static let changed = "dev.agentboard.phone-requests"
    static var folder: URL { DataFolder.url.appendingPathComponent("phone-requests") }
    /// The app's one listener, kept for its lifetime.
    static var running: PhoneRequests?

    struct Request: Decodable {
        /// `browser` or `simulator`.
        let kind: String
        let worktree: String
        let organization: UUID?
        /// The card's top left on the board.
        let x: Double
        let y: Double
        /// Browser: `desktop`, `phone` or `tablet`; simulator: `ios` or `android`.
        let device: String?
        let url: String?
    }

    private let browsers: BrowserStore
    private let simulators: SimulatorStore
    private var token: Int32 = 0

    init(browsers: BrowserStore, simulators: SimulatorStore) {
        self.browsers = browsers
        self.simulators = simulators
        notify_register_dispatch(Self.changed, &token, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.run() }
        }
        run()
    }

    private func run() {
        let files = FileManager.default
        let names = (try? files.contentsOfDirectory(atPath: Self.folder.path)) ?? []
        for name in names.sorted() where name.hasSuffix(".json") {
            let file = Self.folder.appendingPathComponent(name)
            defer { try? files.removeItem(at: file) }
            guard let data = try? Data(contentsOf: file), let request = try? JSONDecoder().decode(Request.self, from: data) else { continue }
            perform(request)
        }
    }

    private func perform(_ request: Request) {
        let origin = CGPoint(x: request.x, y: request.y)
        switch request.kind {
        case "browser":
            let device: BrowserDevice = switch request.device {
            case "phone": .phone
            case "tablet": .tablet
            default: .desktop
            }
            let record = browsers.add(device, to: request.worktree, at: origin, organization: request.organization)
            if let url = request.url, !url.isEmpty { browsers.navigate(record.id, to: url) }
        case "simulator":
            _ = simulators.add(request.device == "android" ? .android : .ios, to: request.worktree, at: origin, organization: request.organization)
        default:
            break
        }
    }
}
