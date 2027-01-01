import UIKit
import WebKit

private final class SelfSignedSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let host = challenge.protectionSpace.host
        if (host == "123.57.24.43" || host == "www.wangmax.online"),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }
}

private enum HotUpdateStore {
    static var rootDir: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent("yuelv-hot-update", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var activeVersionFile: URL {
        rootDir.appendingPathComponent("active_version.txt")
    }

    static func currentVersion() -> String {
        (try? String(contentsOf: activeVersionFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "builtin"
    }

    static func activeDir() -> URL? {
        let ver = currentVersion()
        guard !ver.isEmpty, ver != "builtin" else { return nil }
        let dir = rootDir.appendingPathComponent(ver, isDirectory: true)
        let idx = dir.appendingPathComponent("index.html")
        return FileManager.default.fileExists(atPath: idx.path) ? dir : nil
    }

    static func activate(version: String) throws {
        try version.write(to: activeVersionFile, atomically: true, encoding: .utf8)
    }
}

private final class BundleSchemeHandler: NSObject, WKURLSchemeHandler {
    private let feedbackBase = "https://123.57.24.43:28402"
    private lazy var proxySession: URLSession = {
        URLSession(configuration: .default, delegate: SelfSignedSessionDelegate(), delegateQueue: nil)
    }()
    private var activeTasks: [ObjectIdentifier: URLSessionDataTask] = [:]
    private let lock = NSLock()

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        var relPath = url.path
        if relPath.hasPrefix("/feedback-proxy/") {
            let remotePath = String(relPath.dropFirst("/feedback-proxy".count))
            let query = url.query.map { "?\($0)" } ?? ""
            guard let remoteURL = URL(string: feedbackBase + remotePath + query) else {
                urlSchemeTask.didFailWithError(URLError(.badURL))
                return
            }
            var req = URLRequest(url: remoteURL, timeoutInterval: 25)
            req.httpMethod = urlSchemeTask.request.httpMethod ?? "GET"
            if let headers = urlSchemeTask.request.allHTTPHeaderFields {
                for (k, v) in headers {
                    let lower = k.lowercased()
                    if lower != "host" && lower != "origin" && lower != "referer" {
                        req.setValue(v, forHTTPHeaderField: k)
                    }
                }
            }
            req.httpBody = urlSchemeTask.request.httpBody
            let taskKey = ObjectIdentifier(urlSchemeTask)
            let task = proxySession.dataTask(with: req) { [weak self] data, response, error in
                guard let self = self else { return }
                self.lock.lock()
                let stillActive = self.activeTasks.removeValue(forKey: taskKey) != nil
                self.lock.unlock()
                guard stillActive else { return }
                if let error = error {
                    urlSchemeTask.didFailWithError(error)
                    return
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 200
                var respHeaders: [String: String] = [
                    "Access-Control-Allow-Origin": "*",
                    "Cache-Control": "no-cache"
                ]
                if let ct = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type") {
                    respHeaders["Content-Type"] = ct
                }
                let body = data ?? Data()
                respHeaders["Content-Length"] = "\(body.count)"
                let httpResp = HTTPURLResponse(
                    url: url,
                    statusCode: status,
                    httpVersion: "HTTP/1.1",
                    headerFields: respHeaders
                )!
                urlSchemeTask.didReceive(httpResp)
                urlSchemeTask.didReceive(body)
                urlSchemeTask.didFinish()
            }
            lock.lock()
            activeTasks[taskKey] = task
            lock.unlock()
            task.resume()
            return
        }
        if relPath.isEmpty || relPath == "/" {
            relPath = "/index.html"
        }
        let cleanRel = relPath.hasPrefix("/") ? String(relPath.dropFirst()) : relPath
        let hotRoot = HotUpdateStore.activeDir()
        guard let bundleRoot = Bundle.main.resourceURL?.appendingPathComponent("web-bundle") else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        var fileURL: URL
        if let hotRoot = hotRoot {
            let candidate = hotRoot.appendingPathComponent(cleanRel)
            if FileManager.default.fileExists(atPath: candidate.path) {
                fileURL = candidate
            } else {
                fileURL = hotRoot.appendingPathComponent("index.html")
            }
        } else {
            let candidate = bundleRoot.appendingPathComponent(cleanRel)
            fileURL = FileManager.default.fileExists(atPath: candidate.path)
                ? candidate
                : bundleRoot.appendingPathComponent("index.html")
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            urlSchemeTask.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let mime = Self.mimeType(for: fileURL.pathExtension.lowercased())
        let resp = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": mime,
                "Content-Length": "\(data.count)",
                "Cache-Control": "no-cache"
            ]
        )!
        urlSchemeTask.didReceive(resp)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskKey = ObjectIdentifier(urlSchemeTask)
        lock.lock()
        let task = activeTasks.removeValue(forKey: taskKey)
        lock.unlock()
        task?.cancel()
    }

    private static func mimeType(for ext: String) -> String {
        switch ext {
        case "html": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "webmanifest": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}

final class WebViewController: UIViewController, WKScriptMessageHandler {
    private var webView: WKWebView!
    private let feedbackBase = "https://123.57.24.43:28402"
    private let hotUpdateBase = "https://123.57.24.43:28102"
    private let feedbackProject = "yuelv"
    private lazy var urlSession: URLSession = {
        URLSession(configuration: .default, delegate: SelfSignedSessionDelegate(), delegateQueue: nil)
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 251/255, green: 247/255, blue: 245/255, alpha: 1)

        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(BundleSchemeHandler(), forURLScheme: "yuelv")
        config.userContentController.add(self, name: "yuelvBridge")
        config.allowsInlineMediaPlayback = true

        let wv = WKWebView(frame: view.bounds, configuration: config)
        wv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        wv.isOpaque = false
        wv.backgroundColor = view.backgroundColor
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(wv)
        webView = wv

        if let entry = URL(string: "yuelv://app/index.html") {
            wv.load(URLRequest(url: entry))
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let action = body["action"] as? String else { return }
        let reqId = body["id"] as? String ?? ""
        let payload = body["payload"] as? [String: Any] ?? [:]

        switch action {
        case "haptic":
            let style = (payload["style"] as? String) == "medium"
                ? UIImpactFeedbackGenerator.FeedbackStyle.medium
                : UIImpactFeedbackGenerator.FeedbackStyle.light
            UIImpactFeedbackGenerator(style: style).impactOccurred()
        case "feedbackList":
            performFeedbackRequest(reqId: reqId, method: "GET", path: "/api/v1/projects/\(feedbackProject)/tickets", jsonBody: nil)
        case "feedbackDetail":
            let ticketId = payload["ticketId"] as? Int ?? 0
            performFeedbackRequest(reqId: reqId, method: "GET", path: "/api/v1/projects/\(feedbackProject)/tickets/\(ticketId)", jsonBody: nil)
        case "feedbackCreate":
            let title = payload["title"] as? String ?? ""
            let content = payload["content"] as? String ?? ""
            let reqBody: [String: Any] = ["title": title, "content": content, "client_info": "iOS Yuelv 1.0.0"]
            performFeedbackRequest(reqId: reqId, method: "POST", path: "/api/v1/projects/\(feedbackProject)/tickets", jsonBody: reqBody)
        case "feedbackReply":
            let ticketId = payload["ticketId"] as? Int ?? 0
            let content = payload["content"] as? String ?? ""
            let reqBody: [String: Any] = ["content": content, "sender": "user"]
            performFeedbackRequest(reqId: reqId, method: "POST", path: "/api/v1/projects/\(feedbackProject)/tickets/\(ticketId)/messages", jsonBody: reqBody)
        case "getAppInfo":
            let appVer = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
            let webVer = HotUpdateStore.currentVersion()
            let infoJson = "{\"platform\":\"ios\",\"appVersion\":\"\(appVer)\",\"webVersion\":\"\(webVer)\"}"
            resolveBridge(reqId: reqId, ok: true, rawJson: infoJson)
        case "checkHotUpdate":
            performCheckHotUpdate(reqId: reqId)
        case "applyHotUpdate":
            DispatchQueue.main.async { [weak self] in
                if let entry = URL(string: "yuelv://app/index.html") {
                    self?.webView.load(URLRequest(url: entry))
                }
            }
            resolveBridge(reqId: reqId, ok: true, rawJson: "{\"ok\":true}")
        default:
            resolveBridge(reqId: reqId, ok: false, rawJson: "\"unknown action\"")
        }
    }

    private func performCheckHotUpdate(reqId: String) {
        guard let url = URL(string: "\(hotUpdateBase)/api/v1/hot-update/latest") else {
            resolveBridge(reqId: reqId, ok: false, rawJson: "\"invalid hot update url\"")
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        urlSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                let msg = error.localizedDescription.replacingOccurrences(of: "\"", with: "'")
                self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"\(msg)\"")
                return
            }
            guard let data = data,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let version = obj["version"] as? String, !version.isEmpty,
                  let zipUrlStr = obj["zip_url"] as? String,
                  let zipUrl = URL(string: zipUrlStr) else {
                self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"热更元数据解析失败\"")
                return
            }
            let notes = (obj["notes"] as? String ?? "").replacingOccurrences(of: "\"", with: "'")
            if version == HotUpdateStore.currentVersion() {
                self.resolveBridge(reqId: reqId, ok: true, rawJson: "{\"updated\":false,\"version\":\"\(version)\",\"notes\":\"\(notes)\"}")
                return
            }
            var zipReq = URLRequest(url: zipUrl, timeoutInterval: 45)
            zipReq.cachePolicy = .reloadIgnoringLocalCacheData
            self.urlSession.dataTask(with: zipReq) { [weak self] zipData, _, zipErr in
                guard let self = self else { return }
                if let zipErr = zipErr {
                    let msg = zipErr.localizedDescription.replacingOccurrences(of: "\"", with: "'")
                    self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"\(msg)\"")
                    return
                }
                guard let zipData = zipData, !zipData.isEmpty else {
                    self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"热更包为空\"")
                    return
                }
                do {
                    let tmpZip = FileManager.default.temporaryDirectory.appendingPathComponent("yuelv-\(version).zip")
                    try zipData.write(to: tmpZip, options: .atomic)
                    let targetDir = HotUpdateStore.rootDir.appendingPathComponent(version, isDirectory: true)
                    try? FileManager.default.removeItem(at: targetDir)
                    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                    try ZipExtractor.extract(zipURL: tmpZip, to: targetDir)
                    try? FileManager.default.removeItem(at: tmpZip)
                    try HotUpdateStore.activate(version: version)
                    self.resolveBridge(reqId: reqId, ok: true, rawJson: "{\"updated\":true,\"version\":\"\(version)\",\"notes\":\"\(notes)\"}")
                } catch {
                    let msg = error.localizedDescription.replacingOccurrences(of: "\"", with: "'")
                    self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"解压失败: \(msg)\"")
                }
            }.resume()
        }.resume()
    }

    private func performFeedbackRequest(reqId: String, method: String, path: String, jsonBody: [String: Any]?) {
        guard let url = URL(string: feedbackBase + path) else {
            resolveBridge(reqId: reqId, ok: false, rawJson: "\"invalid url\"")
            return
        }
        var req = URLRequest(url: url, timeoutInterval: 25)
        req.httpMethod = method
        if let jsonBody = jsonBody, let data = try? JSONSerialization.data(withJSONObject: jsonBody) {
            req.httpBody = data
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        urlSession.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                let msg = (error.localizedDescription).replacingOccurrences(of: "\"", with: "'")
                self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"\(msg)\"")
                return
            }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
            if (200..<300).contains(code) {
                self.resolveBridge(reqId: reqId, ok: true, rawJson: text.isEmpty ? "{}" : text)
            } else {
                self.resolveBridge(reqId: reqId, ok: false, rawJson: "\"HTTP \(code)\"")
            }
        }.resume()
    }

    private func resolveBridge(reqId: String, ok: Bool, rawJson: String) {
        guard !reqId.isEmpty else { return }
        DispatchQueue.main.async {
            let js = "window.__yuelvBridgeResolve && window.__yuelvBridgeResolve(\"\(reqId)\", \(ok ? "true" : "false"), \(rawJson));"
            self.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }
}
