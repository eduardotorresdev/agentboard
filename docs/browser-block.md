# Browser cards

A board element that is a real web page: a `WKWebView` in the app's own process, shown live on
the canvas, usable with mouse and keyboard, and driven by any agent connected to it by a line,
through the board's MCP tools.

Messaging, tools and lines come from the bridge in `Sources/Connections` (`ToolCatalog`,
`MessageBus`, `BoardElement`). The tools' definitions are in `Sources/Orchestration/BrowserRelay.swift`
and `core/crates/orchestration/src/browser_relay.rs` (keep the two in step); the core hands each
call to the board, which runs it in `BrowserTools` → `BrowserStore.call` → `BrowserTab.call`.

## For the developer

- **Add a browser** from the canvas toolbar. Devices: Phone (iPhone 17 size, 402 × 681),
  Tablet (iPad Pro 11, 834 × 1194), Desktop (1280 × 720), or Custom… (a size and a user agent,
  starting from one of those). Phone and tablet are an approximation: the viewport's size and a
  mobile Safari user agent on desktop WebKit, with no touch events, no mobile viewport meta
  handling and the Mac's own pixel density. Their menu lines and the device dialog say so.
- **The card** shows the page at its device size, scaled to the card; zooming the board is a
  layer transform and never re-renders the page. Title bar: name, device chip, back, forward,
  reload, address (click to edit, ⌘L).
- **Using it**: click the card to focus it. Mouse, trackpad scroll, keys and committed text
  (IME included) go to the page; ⌘C copies the page's selection, ⌘V pastes text, ⌘R reloads,
  ⌘[ / ⌘] go back and forward.
- **Profiles**: a card browses with a profile (Default, or named ones for separate logins).
  Cookies and storage are WebKit's own per-profile store and survive relaunches. Cookies can be
  imported from an installed Chromium browser or a cookie JSON file (Playwright `storageState`
  or a bare array); a file's local storage is not imported.

## How it works

### One page: `BrowserTab` (`Sources/AgentBoard/Browsers/BrowserTab.swift`)

Each open card has a `BrowserTab`: a `BrowserWebView` (a `WKWebView` that never opens a context
menu) as the content of a `BrowserPageWindow`, a borderless window at (−30000, −30000). The
window is ordered in, so the window server gives it a Core Animation context, but it is on no
screen, ignores the mouse, stays out of the Window menu and window cycling, and claims to be key
so WebKit treats the page as focused. Occlusion detection is off on the view, or WebKit would
consider the page hidden and stop drawing.

`BrowserTab.contextID` reads that context's id (private: the content layer's `context`, then
its `contextId`, as WebKit itself does). `BrowserStore` puts it in `BrowserPage.contextID`, and
`BrowserCardLayer.hostPage` shows it with a `CALayerHost`: the card composites the page's own
layers, with no pixels copied, clipped and scaled by the card like any other layer.

### Input

The board turns its events into page points and calls `BrowserStore.input` (`move`, `down`,
`up`, `wheel`, `key`, `text`). The tab makes real `NSEvent`s from them and hands them straight
to the web view (`mouseDown`, `mouseDragged`, `keyDown`…; the window would drop them, being on
no screen). A wheel is a `CGEvent` scroll event placed so its location reads as the window
point. Keys come by their Playwright names (`Enter`, `Shift+Tab`, `Meta+a`) and are mapped to
Mac key codes and characters (`BrowserTab.keystroke`); ⌘ chords go through
`performKeyEquivalent` first. Text is `insertText`. IME composition shows in the board, not the
page; the committed text arrives as `text`.

### Tools

Every tool call on a page runs after the previous one finished. Results start with a short
report: what was done, the page's address and title, console errors and dialogs since the
caller's last call.

| Tool | Now |
|---|---|
| `browser_open`, `browser_list`, `browser_close` | The card itself (`BrowserTools`) |
| `browser_navigate` | `load`, `goBack`, `goForward`, `reload`; waits for the navigation delegate's finish (commit with `waitUntil: commit/domcontentloaded`), 30 s at most |
| `browser_snapshot` | `browser-agent.js` walks the DOM in the `agentboard` content world (the page can't see it): roles (explicit or implied by the tag), names, states, a ref per element. Each iframe that loaded the script is listed after the page as `frame f1 <url>` with refs `f1e3`. `target`, `depth` |
| `browser_click` | Scrolls the element into view, then a real mouse move, down and up at its middle. Elements in iframes are clicked through the DOM (`element.click()`) |
| `browser_type` | Focuses (and selects the value of) the target, then `insertText`; `mode: keys` presses each character as a key; `submit` presses Enter |
| `browser_press` | A real key event (focusing `target` first) |
| `browser_scroll` | A real wheel event in the viewport's middle, or `scrollIntoView` on `target` |
| `browser_wait` | Polls every 100 ms: `text`, `textGone`, `target` (`state`: visible, hidden, attached, detached), `url` (exact, or a glob with `*` and `**`), or `ms` |
| `browser_evaluate` | `callAsyncJavaScript` in the page's world: an expression, or a function called with `arg`; the result as JSON |
| `browser_console` | A document-start script in every frame forwards `console.*`, uncaught errors and rejections through a script message handler |
| `browser_screenshot` | `takeSnapshot`; `target` captures the element's box; `fullPage` grows the view to the document's height for the capture (the card shows that for a moment). Saved under `Browsers/<card>/screenshots/` |

Targets are refs from the latest snapshot or CSS selectors; Playwright's own selectors
(`role=`, `text=`) are gone. Dialogs are accepted at once and reported; a popup opens in the
card instead of a new window.

### Remote hosts

A card of a worktree on another host browses through `HostProxy`: its profile's store for that
host (a store of its own, so its logins are apart from the same profile's on this Mac) gets
`proxyConfigurations` with an HTTP CONNECT proxy on this Mac's loopback, with the host in its
credentials. Navigations to `localhost`, 127.x, `[::1]` or 0.0.0.0 are rewritten to the host's
alias (`builder.localhost`), which WebKit always sends to the proxy. Subresource requests to a
bare `localhost` are not rewritten (there is no request routing in WKWebView): pages that call
`localhost` explicitly for an API on another port reach this Mac, not the host.

### Streams

A card stream (docs/streams.md) gets H.264 from the tab while someone watches it: `takeSnapshot`
up to 30 times a second through `VideoEncoder` (shared with simulator-host, in
`Sources/AgentRuntime`). Nothing is captured while nobody watches.

## Tests

`BrowserTabTests` covers the pure parts: key names, typed addresses, the remote loopback
rewrite and URL globs. Nothing drives a live page in tests.
