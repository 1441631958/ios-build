import Foundation
import WebKit

struct HotUpdateOutcome {
    let status: String
    let currentVersion: String
    let latestVersion: String?
    let notes: String?
    let message: String?

    func toJSONString() -> String {
        var dict: [String: Any] = [
            "status": status,
            "currentVersion": currentVersion,
        ]
        if let latestVersion { dict["latestVersion"] = latestVersion }
        if let notes { dict["notes"] = notes }
        if let message { dict["message"] = message }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let raw = String(data: data, encoding: .utf8)
        else {
            return "{\"status\":\"error\",\"currentVersion\":\"\(currentVersion)\"}"
        }
        return raw
    }
}

final class WebBundleManager: NSObject, WKURLSchemeHandler {
    static let shared = WebBundleManager()

    private let fm = FileManager.default
    private let defaultVersion = "2.0.0"
    private let lock = NSLock()

    private(set) var pendingVersion: String?
    private(set) var pendingNotes: String?

    private var bundlesRoot: URL {
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("web_bundles", isDirectory: true)
    }

    private var activePointerFile: URL {
        bundlesRoot.appendingPathComponent("active_version.txt")
    }

    private var builtInDir: URL? {
        Bundle.main.url(forResource: "web-bundle", withExtension: nil)
    }

    func builtInVersion() -> String {
        guard let dir = builtInDir,
              let data = try? Data(contentsOf: dir.appendingPathComponent("version.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let ver = obj["version"] as? String,
              !ver.isEmpty
        else {
            return defaultVersion
        }
        return ver
    }

    func activeDownloadedDir() -> URL? {
        guard let raw = try? String(contentsOf: activePointerFile, encoding: .utf8) else { return nil }
        let version = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !version.isEmpty else { return nil }
        if isNewer(builtInVersion(), than: version) { return nil }
        let dir = bundlesRoot.appendingPathComponent(version, isDirectory: true)
        let index = dir.appendingPathComponent("index.html")
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue,
           fm.fileExists(atPath: index.path) {
            return dir
        }
        return nil
    }

    func currentActiveVersion() -> String {
        activeDownloadedDir()?.lastPathComponent ?? builtInVersion()
    }

    func clearPendingFlag() {
        lock.lock()
        pendingVersion = nil
        pendingNotes = nil
        lock.unlock()
    }

    func isNewer(_ candidate: String, than baseline: String) -> Bool {
        let a = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(separator: ".").map { Int($0) ?? 0 }
        let b = baseline.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
            .split(separator: ".").map { Int($0) ?? 0 }
        let maxLen = max(a.count, b.count)
        for idx in 0..<maxLen {
            let va = idx < a.count ? a[idx] : 0
            let vb = idx < b.count ? b[idx] : 0
            if va != vb { return va > vb }
        }
        return false
    }

    func checkAndDownloadHotUpdate(completion: @escaping (HotUpdateOutcome) -> Void) {
        let current = currentActiveVersion()
        guard let latestURL = URL(string: "\(AppConfig.apiBaseURL)/app/web-bundle/latest") else {
            completion(HotUpdateOutcome(status: "error", currentVersion: current, latestVersion: nil, notes: nil, message: "热更新地址无效"))
            return
        }
        let req = URLRequest(url: latestURL)
        NetworkClient.session.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let error {
                completion(HotUpdateOutcome(status: "error", currentVersion: current, latestVersion: nil, notes: nil, message: error.localizedDescription))
                return
            }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let latestVer = json["version"] as? String, !latestVer.isEmpty
            else {
                completion(HotUpdateOutcome(status: "up_to_date", currentVersion: current, latestVersion: current, notes: nil, message: "当前已是最新热更包 v\(current)"))
                return
            }
            if !self.isNewer(latestVer, than: current) {
                completion(HotUpdateOutcome(status: "up_to_date", currentVersion: current, latestVersion: latestVer, notes: nil, message: "当前已是最新热更包 v\(current)"))
                return
            }
            let notes = (json["notes"] as? String) ?? ""
            guard let rawDownload = (json["download_url"] as? String) ?? (json["url"] as? String),
                  let downloadURL = self.resolveDownloadURL(rawDownload)
            else {
                completion(HotUpdateOutcome(status: "error", currentVersion: current, latestVersion: latestVer, notes: notes, message: "缺少热更新包下载地址"))
                return
            }

            NetworkClient.session.downloadTask(with: downloadURL) { tempURL, dlResp, dlErr in
                if let dlErr {
                    completion(HotUpdateOutcome(status: "error", currentVersion: current, latestVersion: latestVer, notes: notes, message: dlErr.localizedDescription))
                    return
                }
                guard let dlHttp = dlResp as? HTTPURLResponse, (200...299).contains(dlHttp.statusCode),
                      let tempURL
                else {
                    completion(HotUpdateOutcome(status: "error", currentVersion: current, latestVersion: latestVer, notes: notes, message: "下载热更新包失败"))
                    return
                }
                let stagingDir = self.bundlesRoot.appendingPathComponent("\(latestVer).staging", isDirectory: true)
                let targetDir = self.bundlesRoot.appendingPathComponent(latestVer, isDirectory: true)
                do {
                    try self.fm.createDirectory(at: self.bundlesRoot, withIntermediateDirectories: true)
                    if self.fm.fileExists(atPath: stagingDir.path) {
                        try self.fm.removeItem(at: stagingDir)
                    }
                    try ZipExtractor.extract(zipURL: tempURL, to: stagingDir)
                    let stagedIndex = stagingDir.appendingPathComponent("index.html")
                    guard self.fm.fileExists(atPath: stagedIndex.path) else {
                        throw NSError(domain: "WebBundle", code: 1, userInfo: [NSLocalizedDescriptionKey: "热更包缺少 index.html"])
                    }
                    if self.fm.fileExists(atPath: targetDir.path) {
                        try self.fm.removeItem(at: targetDir)
                    }
                    try self.fm.moveItem(at: stagingDir, to: targetDir)
                    try latestVer.write(to: self.activePointerFile, atomically: true, encoding: .utf8)
                    self.cleanupOldBundles(keepVersion: latestVer)

                    self.lock.lock()
                    self.pendingVersion = latestVer
                    self.pendingNotes = notes
                    self.lock.unlock()

                    completion(HotUpdateOutcome(
                        status: "ready",
                        currentVersion: current,
                        latestVersion: latestVer,
                        notes: notes,
                        message: "热更包 v\(latestVer) 已下载完成，点击立即生效或下次启动自动生效"
                    ))
                } catch {
                    try? self.fm.removeItem(at: stagingDir)
                    completion(HotUpdateOutcome(
                        status: "error",
                        currentVersion: current,
                        latestVersion: latestVer,
                        notes: notes,
                        message: error.localizedDescription
                    ))
                }
            }.resume()
        }.resume()
    }

    private func resolveDownloadURL(_ raw: String) -> URL? {
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            return URL(string: raw)
        }
        let baseRoot = AppConfig.apiBaseURL.replacingOccurrences(of: "/api/v1", with: "")
        let clean = raw.hasPrefix("/") ? raw : "/\(raw)"
        return URL(string: "\(baseRoot)\(clean)")
    }

    private func cleanupOldBundles(keepVersion: String) {
        guard let items = try? fm.contentsOfDirectory(at: bundlesRoot, includingPropertiesForKeys: nil) else { return }
        for item in items {
            let name = item.lastPathComponent
            if name != keepVersion && name != "active_version.txt" {
                try? fm.removeItem(at: item)
            }
        }
    }

    // MARK: - WKURLSchemeHandler

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        let reqURL = urlSchemeTask.request.url ?? AppConfig.entryURL
        let rawPath = reqURL.path
        let cleanPath = sanitizePath(rawPath)

        guard let fileURL = resolveAssetFile(cleanPath),
              let data = try? Data(contentsOf: fileURL)
        else {
            let err = NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist, userInfo: nil)
            urlSchemeTask.didFailWithError(err)
            return
        }

        let mime = mimeType(for: fileURL.lastPathComponent)
        let response = URLResponse(
            url: reqURL,
            mimeType: mime,
            expectedContentLength: data.count,
            textEncodingName: mime.hasPrefix("text/") || mime.contains("javascript") || mime.contains("json") ? "utf-8" : nil
        )
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didReceive(data)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {}

    private func resolveAssetFile(_ relativePath: String) -> URL? {
        if let activeDir = activeDownloadedDir() {
            if let f = safeFile(in: activeDir, relative: relativePath) { return f }
            if let idx = safeFile(in: activeDir, relative: "index.html") { return idx }
        }
        if let dir = builtInDir {
            if let f = safeFile(in: dir, relative: relativePath) { return f }
            if let idx = safeFile(in: dir, relative: "index.html") { return idx }
        }
        return nil
    }

    private func safeFile(in root: URL, relative: String) -> URL? {
        let canonicalRoot = root.standardizedFileURL.path
        let candidate = root.appendingPathComponent(relative).standardizedFileURL
        guard candidate.path.hasPrefix(canonicalRoot + "/") || candidate.path == canonicalRoot else {
            return nil
        }
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue {
            return candidate
        }
        return nil
    }

    private func sanitizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty || trimmed.contains("..") { return "index.html" }
        return trimmed
    }

    private func mimeType(for name: String) -> String {
        let lower = name.lowercased()
        if lower.hasSuffix(".html") { return "text/html" }
        if lower.hasSuffix(".js") || lower.hasSuffix(".mjs") { return "application/javascript" }
        if lower.hasSuffix(".css") { return "text/css" }
        if lower.hasSuffix(".json") { return "application/json" }
        if lower.hasSuffix(".svg") { return "image/svg+xml" }
        if lower.hasSuffix(".png") { return "image/png" }
        if lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg") { return "image/jpeg" }
        if lower.hasSuffix(".webp") { return "image/webp" }
        if lower.hasSuffix(".woff2") { return "font/woff2" }
        return "application/octet-stream"
    }
}
