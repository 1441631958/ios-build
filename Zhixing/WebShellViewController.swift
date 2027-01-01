import SwiftUI
import UIKit
import WebKit

final class WebShellViewController: UIViewController, WKNavigationDelegate, WKUIDelegate {
    private var webView: WKWebView!
    private let bridge = ZhixingBridge()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.96, green: 0.97, blue: 0.98, alpha: 1)
        setupWebView()
        loadEntry()
        checkHotUpdateSilently()
    }

    private func setupWebView() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.setURLSchemeHandler(WebBundleManager.shared, forURLScheme: AppConfig.webScheme)

        let controller = WKUserContentController()
        controller.add(bridge, name: ZhixingBridge.handlerName)
        controller.addUserScript(bridge.bootstrapUserScript())
        config.userContentController = controller

        webView = WKWebView(frame: .zero, configuration: config)
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.isOpaque = false
        webView.backgroundColor = view.backgroundColor

        bridge.webView = webView
        bridge.onReloadWebView = { [weak self] in
            self?.loadEntry()
        }

        view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func loadEntry() {
        webView.load(URLRequest(url: AppConfig.entryURL))
    }

    private func checkHotUpdateSilently() {
        WebBundleManager.shared.checkAndDownloadHotUpdate { [weak self] outcome in
            guard outcome.status == "ready", let latest = outcome.latestVersion else { return }
            self?.bridge.notifyHotUpdateReady(version: latest, notes: outcome.notes ?? "")
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

struct WebShellRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> WebShellViewController {
        WebShellViewController()
    }

    func updateUIViewController(_ uiViewController: WebShellViewController, context: Context) {}
}
