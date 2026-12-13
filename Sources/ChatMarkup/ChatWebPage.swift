import SwiftUI
import WebKit

#if os(macOS)
typealias WebPageRepresentable = NSViewRepresentable
#else
typealias WebPageRepresentable = UIViewRepresentable
#endif

/// An HTML page an agent sent as a file, shown live as a browser would: its styles and scripts
/// run. The same WebKit view on the Mac and the phone. It keeps nothing after it goes, reads no
/// file but its own, and a link in it opens in the browser, not in its place.
public struct ChatWebPage: WebPageRepresentable {
    let url: URL
    /// How tall the page lays out, as it tells: a message grows to show it whole.
    let height: Binding<CGFloat>?

    public init(url: URL, height: Binding<CGFloat>? = nil) {
        self.url = url
        self.height = height
    }

    public func makeCoordinator() -> Coordinator { Coordinator(height: height) }

    private func make(_ coordinator: Coordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if height != nil {
            configuration.userContentController.add(coordinator, name: "height")
            configuration.userContentController.addUserScript(WKUserScript(source: """
                new ResizeObserver(() => webkit.messageHandlers.height.postMessage(
                    Math.ceil(document.documentElement.getBoundingClientRect().height))).observe(document.documentElement)
                """, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.loadFileURL(url, allowingReadAccessTo: url)
        return view
    }

    #if os(macOS)
    public func makeNSView(context: Context) -> WKWebView { make(context.coordinator) }
    public func updateNSView(_ view: WKWebView, context: Context) {}
    #else
    public func makeUIView(context: Context) -> WKWebView { make(context.coordinator) }
    public func updateUIView(_ view: WKWebView, context: Context) {}
    #endif

    public final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let height: Binding<CGFloat>?

        init(height: Binding<CGFloat>?) { self.height = height }

        public func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let value = message.body as? Double, value > 0 { height?.wrappedValue = value }
        }

        public func webView(_ view: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return .allow }
            // Its own anchors move within it; any other file is out of reach.
            if url.isFileURL { return url.path == view.url?.path ? .allow : .cancel }
            guard url.scheme == "http" || url.scheme == "https" else { return .cancel }
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            await UIApplication.shared.open(url)
            #endif
            return .cancel
        }
    }
}
