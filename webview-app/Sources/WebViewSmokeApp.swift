import SwiftUI
import WebKit

@main
struct WebViewSmokeApp: App {
    private var initialURL: URL {
        let configured = ProcessInfo.processInfo.environment["WEBVIEW_START_URL"]
        let raw = (configured?.isEmpty == false) ? configured! : "https://pla-cole.wedding/"
        return URL(string: raw) ?? URL(string: "https://pla-cole.wedding/")!
    }

    var body: some Scene {
        WindowGroup {
            WebViewContainer(url: initialURL)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }
}

private struct WebViewContainer: UIViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        let webView = WKWebView(frame: .zero, configuration: configuration)
        if #available(iOS 16.4, *) {
            webView.isInspectable = true
        }
        webView.uiDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKUIDelegate {
        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if navigationAction.targetFrame == nil {
                webView.load(navigationAction.request)
            }
            return nil
        }
    }
}
