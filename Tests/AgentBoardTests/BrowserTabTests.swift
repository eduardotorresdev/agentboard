import AppKit
import Testing
@testable import AgentBoard

/// The browser tab's pure parts: key names, typed addresses, a remote host's loopback, URL globs.
struct BrowserTabTests {
    @Test @MainActor func keyNamesBecomeMacKeystrokes() {
        #expect(BrowserTab.keystroke("Enter") == .init(code: 36, characters: "\r", unmodified: "\r", flags: []))
        #expect(BrowserTab.keystroke("Shift+a") == .init(code: 0, characters: "A", unmodified: "A", flags: .shift))
        #expect(BrowserTab.keystroke("Meta+c")?.flags == .command)
        #expect(BrowserTab.keystroke("Control+Alt+ArrowDown")?.flags == [.control, .option])
        #expect(BrowserTab.keystroke("ArrowDown")?.code == 125)
        #expect(BrowserTab.keystroke("z")?.code == 6)
        #expect(BrowserTab.keystroke("F5")?.code == 96)
        #expect(BrowserTab.keystroke("Shift++")?.characters == "+")
        #expect(BrowserTab.keystroke("Nonsense") == nil)
    }

    @Test @MainActor func charactersMapToTheirUSKeyWithShift() {
        #expect(BrowserTab.keystroke("!") == .init(code: 18, characters: "!", unmodified: "!", flags: .shift))
        #expect(BrowserTab.keystroke("@") == .init(code: 19, characters: "@", unmodified: "@", flags: .shift))
        #expect(BrowserTab.keystroke("Shift+1") == .init(code: 18, characters: "!", unmodified: "!", flags: .shift))
        #expect(BrowserTab.keystroke("Shift+/")?.characters == "?")
        #expect(BrowserTab.keystroke("A") == .init(code: 0, characters: "A", unmodified: "A", flags: .shift))
        #expect(BrowserTab.keystroke("1") == .init(code: 18, characters: "1", unmodified: "1", flags: []))
        #expect(BrowserTab.keystroke("~")?.code == 50)
        // No US key types it: inserted as text, never sent as the A key.
        #expect(BrowserTab.keystroke("é") == .init(code: BrowserTab.noKey, characters: "é", unmodified: "é", flags: []))
    }

    @Test @MainActor func typedAddressesGetAScheme() {
        #expect(BrowserTab.address("example.com") == "https://example.com")
        #expect(BrowserTab.address("localhost:3000") == "http://localhost:3000")
        #expect(BrowserTab.address(" http://a.b/c ") == "http://a.b/c")
        #expect(BrowserTab.address("about:blank") == "about:blank")
    }

    @Test @MainActor func aRemoteHostsLoopbackOpensUnderItsAlias() {
        #expect(BrowserTab.onHost("http://localhost:5173/x?y=1", alias: "builder.localhost") == "http://builder.localhost:5173/x?y=1")
        #expect(BrowserTab.onHost("http://127.0.0.1/", alias: "builder.localhost") == "http://builder.localhost/")
        #expect(BrowserTab.onHost("http://builder.localhost:1/", alias: "builder.localhost") == "http://builder.localhost:1/")
        #expect(BrowserTab.onHost("https://example.com/", alias: "builder.localhost") == "https://example.com/")
        #expect(BrowserTab.onHost("http://localhost/", alias: nil) == "http://localhost/")
    }

    @Test @MainActor func urlGlobs() {
        #expect(BrowserTab.matches("https://a.com/x", "https://a.com/x"))
        #expect(BrowserTab.matches("https://a.com/x/y", "**/y"))
        #expect(BrowserTab.matches("https://a.com/x", "https://a.com/*"))
        #expect(!BrowserTab.matches("https://a.com/x/y", "https://a.com/*"))
    }
}
