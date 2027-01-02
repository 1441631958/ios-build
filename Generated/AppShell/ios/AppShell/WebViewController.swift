import LocalAuthentication
import UIKit
import UserNotifications
import WebKit

private struct ShellRuntimeConfig: Decodable {
    let slug: String
    let appName: String
    let scheme: String
    let themeColor: String
    let channel: String
    let hotUpdateEnabled: Bool
    let feedbackFloating: Bool
    let feedbackBaseUrl: String
    let feedbackProject: String
    let hotUpdateBaseUrl: String
    var hotUpdateManifestUrl: String? = nil

    static func load() -> (ShellRuntimeConfig, String) {
        let fallback = ShellRuntimeConfig(
            slug: "appshell",
            appName: "AppShell",
            scheme: "appshell",
            themeColor: "#2f6fed",
            channel: "adhoc",
            hotUpdateEnabled: false,
            feedbackFloating: false,
            feedbackBaseUrl: "https://123.57.24.43:28402",
            feedbackProject: "appshell",
            hotUpdateBaseUrl: ""
        )
        guard let url = Bundle.main.url(forResource: "shell-config", withExtension: "json", subdirectory: "Resources")
            ?? Bundle.main.url(forResource: "shell-config", withExtension: "json"),
            let data = try? Data(contentsOf: url),
            let raw = String(data: data, encoding: .utf8),
            let cfg = try? JSONDecoder().decode(ShellRuntimeConfig.self, from: data)
        else {
            return (fallback, "{}")
        }
        return (cfg, raw)
    }
}

private final class AdhocTLSDelegate: NSObject, URLSessionDelegate {
    let allowSelfSigned: Bool
    init(allowSelfSigned: Bool) { self.allowSelfSigned = allowSelfSigned }
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if allowSelfSigned,
           (host == "123.57.24.43" || host == "www.wangmax.online"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

private final class HotUpdateStore {
    let slug: String
    init(slug: String) { self.slug = slug }

    var rootDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("\(slug)-hot-update", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var activeVersionFile: URL { rootDir.appendingPathComponent("active_version.txt") }

    func currentVersion() -> String {
        (try? String(contentsOf: activeVersionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "builtin"
    }

    func activeDir() -> URL? {
        let ver = currentVersion()
        guard !ver.isEmpty, ver != "builtin" else { return nil }
        let dir = rootDir.appendingPathComponent(ver, isDirectory: true)
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent("index.html").path) ? dir : nil
    }

    func activate(version: String) throws {
        try version.write(to: activeVersionFile, atomically: true, encoding: .utf8)
    }
}

private final class AppShellSchemeHandler: NSObject, WKURLSchemeHandler {
    let rootDir: URL?

    init(sessionBundle: URL?) {
        rootDir = sessionBundle
            ?? Bundle.main.resourceURL?.appendingPathComponent("web-bundle", isDirectory: true)
    }

    private func mimeType(for path: String) -> String {
        let lower = path.lowercased()
        if lower.hasSuffix(".html") { return "text/html; charset=utf-8" }
        if lower.hasSuffix(".js") || lower.hasSuffix(".mjs") { return "application/javascript; charset=utf-8" }
        if lower.hasSuffix(".css") { return "text/css; charset=utf-8" }
        if lower.hasSuffix(".json") || lower.hasSuffix(".webmanifest") { return "application/json; charset=utf-8" }
        if lower.hasSuffix(".png") { return "image/png" }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
        if lower.hasSuffix(".svg") { return "image/svg+xml" }
        return "application/octet-stream"
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        var rel = url.path
        if rel.hasPrefix("/") { rel.removeFirst() }
        if rel.isEmpty { rel = "index.html" }

        guard let baseDir = rootDir else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        var fileURL = baseDir.appendingPathComponent(rel)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            fileURL = baseDir.appendingPathComponent("index.html")
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": mimeType(for: fileURL.path)]
        )!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}
}

final class WebViewController: UIViewController, WKNavigationDelegate, WKScriptMessageHandler, UNUserNotificationCenterDelegate {
    private var webView: WKWebView!
    private let loaded = ShellRuntimeConfig.load()
    private lazy var config: ShellRuntimeConfig = loaded.0
    private lazy var hotStore = HotUpdateStore(slug: config.slug)

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        UNUserNotificationCenter.current().delegate = self

        let wkConfig = WKWebViewConfiguration()
        let scheme = config.scheme.isEmpty ? "appshell" : config.scheme
        let sessionBundle = config.hotUpdateEnabled ? hotStore.activeDir() : nil
        wkConfig.setURLSchemeHandler(AppShellSchemeHandler(sessionBundle: sessionBundle), forURLScheme: scheme)
        wkConfig.userContentController.add(self, name: "appShellBridge")

        var rawConfig = loaded.1
        if let sessionBundle,
           let configData = rawConfig.data(using: .utf8),
           var values = (try? JSONSerialization.jsonObject(with: configData)) as? [String: Any] {
            values["webBundleVersion"] = sessionBundle.lastPathComponent
            if let updated = try? JSONSerialization.data(withJSONObject: values),
               let serialized = String(data: updated, encoding: .utf8) {
                rawConfig = serialized
            }
        }
        let escaped = rawConfig.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let bridgeJS = """
        window.__APP_SHELL_CONFIG__ = JSON.parse('\(escaped)');
        window.AppShellNative = {
          getConfig: function() { return '\(escaped)'; },
          haptic: function() { window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'haptic' }); },
          requestNotificationPermission: function() {
            return new Promise(function(resolve) {
              window.__appShellNotifPermResolve = resolve;
              window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'requestNotificationPermission' });
            });
          },
          scheduleNotification: function(payload) {
            var data = typeof payload === 'string' ? JSON.parse(payload) : (payload || {});
            window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'scheduleNotification', payload: data });
            return true;
          },
          cancelNotification: function(id) {
            window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'cancelNotification', id: String(id || '') });
            return true;
          },
          cancelAllNotifications: function() {
            window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'cancelAllNotifications' });
            return true;
          },
          saveImageToPhotos: function(dataUrlOrBase64) {
            return new Promise(function(resolve) {
              window.__appShellSavePhotoResolve = resolve;
              window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'saveImageToPhotos', data: String(dataUrlOrBase64 || '') });
            });
          },
          share: function(payload) {
            var data = typeof payload === 'string' ? JSON.parse(payload) : (payload || {});
            window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'share', payload: data });
            return true;
          },
          authenticateBiometric: function(reason) {
            return new Promise(function(resolve) {
              window.__appShellBioResolve = resolve;
              window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'authenticateBiometric', reason: String(reason || '请验证身份以继续') });
            });
          },
          captureScreen: function() {
            return new Promise(function(resolve) {
              window.__appShellShotResolve = resolve;
              window.webkit.messageHandlers.appShellBridge.postMessage({ action: 'captureScreen' });
            });
          }
        };
        """
        wkConfig.userContentController.addUserScript(
            WKUserScript(source: bridgeJS, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        )

        webView = WKWebView(frame: view.bounds, configuration: wkConfig)
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        webView.navigationDelegate = self
        view.addSubview(webView)

        if let entry = URL(string: "\(scheme)://local/index.html") {
            webView.load(URLRequest(url: entry))
        }
        if config.hotUpdateEnabled, config.hotUpdateManifestUrl != nil || !config.hotUpdateBaseUrl.isEmpty {
            checkHotUpdateAsync()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        let flag = config.feedbackFloating ? "true" : "false"
        webView.evaluateJavaScript(
            "if (window.FeedbackSDK) { window.FeedbackSDK.setFloatingVisible(\(flag)); }",
            completionHandler: nil
        )
    }

    func webView(
        _ webView: WKWebView,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if config.channel == "adhoc",
           (host == "123.57.24.43" || host == "www.wangmax.online"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        if action == "haptic" {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } else if action == "requestNotificationPermission" {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { [weak self] granted, _ in
                DispatchQueue.main.async {
                    self?.webView.evaluateJavaScript(
                        "if(window.__appShellNotifPermResolve){window.__appShellNotifPermResolve(\(granted ? "true" : "false"));window.__appShellNotifPermResolve=null;}",
                        completionHandler: nil
                    )
                }
            }
        } else if action == "scheduleNotification", let payload = body["payload"] as? [String: Any] {
            let id = (payload["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "default"
            let content = UNMutableNotificationContent()
            content.title = (payload["title"] as? String) ?? config.appName
            content.body = (payload["body"] as? String) ?? ""
            content.sound = .default

            let repeatDaily = (payload["repeatDaily"] as? Bool) ?? false
            let trigger: UNNotificationTrigger
            if let hour = payload["hour"] as? Int {
                var date = DateComponents()
                date.hour = hour
                date.minute = (payload["minute"] as? Int) ?? 0
                trigger = UNCalendarNotificationTrigger(dateMatching: date, repeats: repeatDaily)
            } else if let triggerAtMs = payload["triggerAtMs"] as? Double {
                let interval = max(1, triggerAtMs / 1000.0 - Date().timeIntervalSince1970)
                trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            } else {
                trigger = UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)
            }
            let req = UNNotificationRequest(identifier: id, content: content, trigger: trigger)
            UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        } else if action == "cancelNotification", let id = body["id"] as? String, !id.isEmpty {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [id])
        } else if action == "cancelAllNotifications" {
            UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        } else if action == "saveImageToPhotos", let raw = body["data"] as? String {
            let b64 = raw.components(separatedBy: "base64,").last ?? raw
            if let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), let image = UIImage(data: data) {
                UIImageWriteToSavedPhotosAlbum(image, self, #selector(handleSavePhoto(_:didFinishSavingWithError:contextInfo:)), nil)
            } else {
                resolvePhotoSave(false)
            }
        } else if action == "share", let payload = body["payload"] as? [String: Any] {
            var items: [Any] = []
            if let text = payload["text"] as? String, !text.isEmpty { items.append(text) }
            if let urlStr = payload["url"] as? String, let url = URL(string: urlStr) { items.append(url) }
            if let imgStr = payload["imageDataUrl"] as? String, !imgStr.isEmpty {
                let b64 = imgStr.components(separatedBy: "base64,").last ?? imgStr
                if let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), let image = UIImage(data: data) {
                    items.append(image)
                }
            }
            if !items.isEmpty {
                let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
                vc.popoverPresentationController?.sourceView = view
                present(vc, animated: true)
            }
        } else if action == "authenticateBiometric" {
            let reason = (body["reason"] as? String) ?? "请验证身份以继续"
            let ctx = LAContext()
            var error: NSError?
            if ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
                ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { [weak self] success, _ in
                    DispatchQueue.main.async {
                        self?.webView.evaluateJavaScript(
                            "if(window.__appShellBioResolve){window.__appShellBioResolve(\(success ? "true" : "false"));window.__appShellBioResolve=null;}",
                            completionHandler: nil
                        )
                    }
                }
            } else {
                webView.evaluateJavaScript(
                    "if(window.__appShellBioResolve){window.__appShellBioResolve(false);window.__appShellBioResolve=null;}",
                    completionHandler: nil
                )
            }
        } else if action == "captureScreen" {
            webView.takeSnapshot(with: nil) { [weak self] image, _ in
                guard let self = self else { return }
                let b64 = image?.jpegData(compressionQuality: 0.82)?.base64EncodedString() ?? ""
                let dataUrl = b64.isEmpty ? "" : "data:image/jpeg;base64,\(b64)"
                self.webView.evaluateJavaScript(
                    "if(window.__appShellShotResolve){window.__appShellShotResolve('\(dataUrl)');window.__appShellShotResolve=null;}",
                    completionHandler: nil
                )
            }
        }
    }

    @objc private func handleSavePhoto(_ image: UIImage, didFinishSavingWithError error: Error?, contextInfo: UnsafeRawPointer) {
        resolvePhotoSave(error == nil)
    }

    private func resolvePhotoSave(_ ok: Bool) {
        DispatchQueue.main.async {
            self.webView.evaluateJavaScript(
                "if(window.__appShellSavePhotoResolve){window.__appShellSavePhotoResolve(\(ok ? "true" : "false"));window.__appShellSavePhotoResolve=null;}",
                completionHandler: nil
            )
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .badge])
    }

    private func checkHotUpdateAsync() {
        let base = config.hotUpdateBaseUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let manifestURL = URL(string: config.hotUpdateManifestUrl ?? "\(base)/api/v1/web-bundle/manifest") else { return }
        let session = URLSession(configuration: .default, delegate: AdhocTLSDelegate(allowSelfSigned: config.channel == "adhoc"), delegateQueue: nil)
        session.dataTask(with: manifestURL) { [weak self] data, _, _ in
            guard let self = self,
                  let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let remoteVer = obj["version"] as? String,
                  remoteVer.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", options: .regularExpression) != nil,
                  remoteVer != self.hotStore.currentVersion(),
                  let urlPath = obj["url"] as? String,
                  !urlPath.isEmpty,
                  let dlURL = URL(string: urlPath, relativeTo: manifestURL)?.absoluteURL,
                  dlURL.scheme == manifestURL.scheme, dlURL.host == manifestURL.host,
                  dlURL.port == manifestURL.port
            else { return }

            session.downloadTask(with: dlURL) { tmpURL, _, _ in
                guard let tmpURL = tmpURL else { return }
                let destDir = self.hotStore.rootDir.appendingPathComponent(remoteVer, isDirectory: true)
                do {
                    try ZipExtractor.extract(zipURL: tmpURL, to: destDir)
                    if FileManager.default.fileExists(atPath: destDir.appendingPathComponent("index.html").path) {
                        try self.hotStore.activate(version: remoteVer)
                    }
                } catch {}
            }.resume()
        }.resume()
    }
}

public enum AppShell {
    public static func makeViewController() -> UIViewController {
        WebViewController()
    }
}
