import AgentRuntime
import Foundation
import UIKit

/// The computers a host trusts and those asking to use it, as the Mac's `HostStores.Boards`: a
/// `boards` channel to the host takes one line (`{"list":{}}`, `{"trust":{"key":…}}`,
/// `{"forget":{"key":…}}`) and answers one.
struct HostBoards: Equatable {
    struct Board: Equatable, Identifiable {
        var key: String
        /// What that computer calls itself: anyone's words, shown without control characters.
        var name: String
        var id: String { key }
        var fingerprint: String { HostChannel.fingerprint(of: Data(base64Encoded: key) ?? Data()) }
    }
    var trusted: [Board] = []
    var pending: [Board] = []

    /// From a host's answer to `{"list":{}}`.
    init?(_ answer: Data?) {
        guard let answer, let lists = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
              let trusted = lists["trusted"] as? [[String: Any]], let pending = lists["pending"] as? [[String: Any]] else { return nil }
        let boards = { (entries: [[String: Any]]) in
            entries.compactMap { entry in (entry["key"] as? String).map { Board(key: $0, name: Self.shown(entry["name"] as? String ?? "")) } }
        }
        self.trusted = boards(trusted)
        self.pending = boards(pending)
    }

    /// A name as it may be shown: no control or invisible formatting characters, 64 at most.
    static func shown(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.filter {
            ![.control, .format, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }).prefix(64))
    }

    static func request(_ verb: String, key: String? = nil) -> Data {
        (try? JSONSerialization.data(withJSONObject: [verb: key.map { ["key": $0] } ?? [:]])) ?? Data()
    }
}

extension HostLink {
    /// The host's computers, or nil when it didn't answer.
    func listBoards(account: Account) async -> HostBoards? { HostBoards(await askBoards(HostBoards.request("list"), account: account)) }

    /// Lets the pending computer with `key` use the host, or (`forget`) stops a trusted one; false
    /// when the host didn't do it.
    func changeBoard(_ key: String, forget: Bool = false, account: Account) async -> Bool {
        let answer = await askBoards(HostBoards.request(forget ? "forget" : "trust", key: key), account: account)
        return (answer.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["ok"] as? Bool == true
    }

    /// One line out on a `boards` channel, one line back, 10 seconds at most.
    private func askBoards(_ request: Data, account: Account) async -> Data? {
        guard let id = host.uuid, let key = Data(base64Encoded: host.public_key), let token = account.token else { return nil }
        let board = HostChannel.Board(key: account.boardKey, name: UIDevice.current.name)
        let record = HostRecord(id: id, paths: host.paths ?? [:])
        return await Task.detached {
            guard let channel = HostChannel.open(server: AccountServer.url, token: token, host: record, hostKey: key, board: board, carrying: .boards).channel else { return nil }
            defer { close(channel) }
            var patience = timeval(tv_sec: 10, tv_usec: 0)
            setsockopt(channel, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
            let line = request + Data([10])
            guard line.withUnsafeBytes({ write(channel, $0.baseAddress, $0.count) }) == line.count else { return nil }
            var answer = Data(), buffer = [UInt8](repeating: 0, count: 16 * 1024)
            while answer.last != 10, answer.count < 256 * 1024 {
                let count = read(channel, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { return nil }
                answer.append(contentsOf: buffer[..<count])
            }
            return answer
        }.value
    }
}
