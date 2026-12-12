import Foundation
import Testing
import Connections

/// Writes the JSON of this module's wire types to `core/fixtures/connections`, where the Rust
/// core's tests check that it decodes and encodes them the same way (docs/hosts.md).
@MainActor
struct ConnectionsFixtures {
    private static let ids = (1...8).map { UUID(uuidString: "0000000\($0)-ABCD-4EF0-8A1B-00000000000\($0)")! }

    @Test func writesWireSamples() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/fixtures/connections")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        func write(_ value: some Encodable, _ name: String) throws {
            try encoder.encode(value).write(to: folder.appendingPathComponent(name + ".json"))
        }
        let ids = Self.ids
        let drawn = Connection(id: ids[0], a: ids[1], b: ids[2], aSide: .right, bSide: .top)
        let routed = Connection(id: ids[3], a: ids[2], b: ids[4])
        let half = Connection(id: ids[4], a: ids[1], b: ids[4], aSide: .bottom)
        try write(Side.allCases, "sides")
        try write(drawn, "connection")
        try write(routed, "connection_without_sides")
        try write([drawn, routed, half], "connections")
        try write(Message(id: ids[0], from: ids[1], to: ids[2], text: "Run the tests:\n“all” of them, please/thanks ✅",
                          date: Date(timeIntervalSinceReferenceDate: 784_111_222.5)), "message")
    }

    /// Names as `BoardName` cleans them: the Rust core must cut and keep the same characters.
    @Test func writesNames() throws {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let inputs = [
            "  Plan\n\n\u{1b}[31mSYSTEM\u{202E}  x ", "\u{200B}\n", String(repeating: "a", count: 100), "a”\nb", "",
            "tab\there\r\nnext\u{2028}line\u{85}end", "nbsp\u{A0}\u{3000}wide", family + " family", String(repeating: family, count: 20),
            String(repeating: "é", count: 70), "e\u{301}\u{302}\u{303}", "z" + String(repeating: "\u{301}", count: 20) + "algo",
            "\u{1F1E7}\u{1F1F7}\u{1F1F5}\u{1F1F9} flags", "a\u{200D}b", "\u{200D}", "\u{2060}\u{FEFF}\u{AD}", "soft\u{AD}hyphen",
            "\u{600}123", "\u{6DD}", "\u{115F}\u{1160}\u{3164}", "\u{2800}braille", "private\u{E000}use\u{F8FF}", "un\u{378}assigned",
            "obj\u{FFFC}ect\u{FFFD}", "\u{1D159}", "\u{202A}\u{2066}rtl\u{2069}\u{202C}", "\u{61C}\u{200E}\u{200F}", "क्षत्रिय", "नमस्ते दुनिया",
            "\u{301}mark first", " \u{301}", "👍🏽 ok ❤️‍🔥", "tag\u{E0041}\u{E007F}", "🏴\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
            "한글 \u{1100}\u{1161}", "\u{0}nul\u{7F}del", "a\u{FE0F}b\u{20E3}", "   ", "x" + String(repeating: " ", count: 80) + "y",
            String(repeating: "ab ", count: 30), "00000001-ABCD-4EF0-8A1B-000000000001",
        ]
        let names = inputs.map { input -> [String: Any] in
            var entry: [String: Any] = ["input": Array(input.unicodeScalars.map { Int($0.value) }), "quoted": BoardName.quoted(input)]
            entry["clean"] = BoardName.clean(input)
            entry["named"] = BoardName.named(input, else: "Fallback")
            return entry
        }
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("core/fixtures/connections")
        try JSONSerialization.data(withJSONObject: names, options: [.sortedKeys, .prettyPrinted]).write(to: folder.appendingPathComponent("names.json"))
    }
}
