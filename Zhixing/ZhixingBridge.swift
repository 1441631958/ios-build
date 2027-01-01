import AudioToolbox
import Foundation
import UIKit
import WebKit

final class ZhixingBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "zhixingNative"

    weak var webView: WKWebView?
    var onReloadWebView: (() -> Void)?

    private let lock = NSLock()
    private var activeStreams: [String: URLSessionDataTask] = [:]

    /// 注入到 WKWebView 的 `window.ZhixingBridge` 垫片：
    /// 同步方法直接读取原生启动时同步下来的缓存，异步方法通过 `webkit.messageHandlers.zhixingNative` 调用原生。
    func bootstrapUserScript() -> WKUserScript {
        let sessionJSON = jsQuote(SessionStore.shared.sessionJSONString())
        let appInfoJSON = jsQuote(currentAppInfoJSON())
        let notifJSON = jsQuote(ReminderManager.shared.statusJSONString())

        let source = """
        (function() {
          var _session = \(sessionJSON);
          var _appInfo = \(appInfoJSON);
          var _notifStatus = \(notifJSON);
          window.__zhixingSyncCache = function(key, val) {
            if (key === 'session') _session = val || '';
            else if (key === 'appInfo') _appInfo = val || '{}';
            else if (key === 'notifStatus') _notifStatus = val || '{}';
          };
          function post(cmd, payload) {
            try {
              window.webkit.messageHandlers.\(Self.handlerName).postMessage({ cmd: cmd, payload: payload || {} });
            } catch (e) {}
          }
          window.ZhixingBridge = {
            getSession: function() { return _session; },
            saveSession: function(token, userId, nickname) {
              _session = JSON.stringify({ token: token, userId: userId, nickname: nickname });
              post('saveSession', { token: token, userId: userId, nickname: nickname });
            },
            clearSession: function() {
              _session = '';
              post('clearSession', {});
            },
            getAppInfo: function() { return _appInfo; },
            httpRequest: function(reqId, method, path, bodyJson) {
              post('httpRequest', { reqId: reqId, method: method, path: path, bodyJson: bodyJson || '' });
            },
            httpStream: function(reqId, path, bodyJson) {
              post('httpStream', { reqId: reqId, path: path, bodyJson: bodyJson || '' });
            },
            cancelStream: function(reqId) {
              post('cancelStream', { reqId: reqId });
            },
            feedback: function(reqId, action, payloadJson) {
              post('feedback', { reqId: reqId, action: action, payloadJson: payloadJson || '{}' });
            },
            giteeFeedback: function(reqId, action, payloadJson) {
              post('feedback', { reqId: reqId, action: action, payloadJson: payloadJson || '{}' });
            },
            checkHotUpdate: function(reqId) {
              post('checkHotUpdate', { reqId: reqId });
            },
            applyHotUpdate: function() {
              post('applyHotUpdate', {});
            },
            playSound: function(kind) {
              post('playSound', { kind: kind || 'tap' });
            },
            haptic: function(kind) {
              post('haptic', { kind: kind || 'tap' });
            },
            syncLocalReminders: function(itemsJson) {
              post('syncLocalReminders', { itemsJson: itemsJson || '[]' });
            },
            syncEveningReminder: function(enabled, remindFrom, remindUntil, intervalMinutes) {
              post('syncEveningReminder', {
                enabled: !!enabled,
                remindFrom: remindFrom || '',
                remindUntil: remindUntil || '',
                intervalMinutes: intervalMinutes || 0
              });
            },
            getNotificationStatus: function() { return _notifStatus; },
            requestNotificationPermission: function() {
              post('requestNotificationPermission', {});
            },
            openExactAlarmSettings: function() {},
            openFullScreenIntentSettings: function() {},
            captureScreen: function(reqId) {
              post('captureScreen', { reqId: reqId });
            }
          };
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }

    func currentAppInfoJSON() -> String {
        let bm = WebBundleManager.shared
        var dict: [String: Any] = [
            "apkVersionName": AppConfig.appVersionName,
            "apkVersionCode": AppConfig.appVersionCode,
            "webBundleVersion": bm.currentActiveVersion(),
            "deviceInfo": "\(UIDevice.current.model) (iOS \(UIDevice.current.systemVersion))",
        ]
        if let pv = bm.pendingVersion { dict["pendingWebVersion"] = pv }
        if let pn = bm.pendingNotes { dict["pendingWebNotes"] = pn }
        guard let data = try? JSONSerialization.data(withJSONObject: dict),
              let raw = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return raw
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String
        else { return }
        let payload = (body["payload"] as? [String: Any]) ?? [:]

        switch cmd {
        case "saveSession":
            let token = (payload["token"] as? String) ?? ""
            let userId = (payload["userId"] as? Int) ?? 0
            let nickname = (payload["nickname"] as? String) ?? ""
            SessionStore.shared.save(token: token, userId: userId, nickname: nickname)

        case "clearSession":
            SessionStore.shared.clear()
            ReminderManager.shared.clearAll()

        case "httpRequest":
            let reqId = (payload["reqId"] as? String) ?? ""
            let method = (payload["method"] as? String) ?? "GET"
            let path = (payload["path"] as? String) ?? ""
            let bodyJson = (payload["bodyJson"] as? String) ?? ""
            handleHttpRequest(reqId: reqId, method: method, path: path, bodyJson: bodyJson)

        case "httpStream":
            let reqId = (payload["reqId"] as? String) ?? ""
            let path = (payload["path"] as? String) ?? "chat/stream"
            let bodyJson = (payload["bodyJson"] as? String) ?? "{}"
            handleHttpStream(reqId: reqId, path: path, bodyJson: bodyJson)

        case "cancelStream":
            let reqId = (payload["reqId"] as? String) ?? ""
            cancelStream(reqId: reqId)

        case "feedback":
            let reqId = (payload["reqId"] as? String) ?? ""
            let action = (payload["action"] as? String) ?? ""
            let payloadJson = (payload["payloadJson"] as? String) ?? "{}"
            let params = (try? JSONSerialization.jsonObject(with: Data(payloadJson.utf8)) as? [String: Any]) ?? [:]
            FeedbackClient.shared.handle(action: action, params: params) { [weak self] result in
                switch result {
                case .success(let raw):
                    self?.resolveJS(reqId: reqId, ok: true, payloadJSON: raw)
                case .failure(let error):
                    self?.resolveJS(reqId: reqId, ok: false, payloadJSON: self?.errorJSON(error.localizedDescription) ?? "{}")
                }
            }

        case "checkHotUpdate":
            let reqId = (payload["reqId"] as? String) ?? ""
            WebBundleManager.shared.checkAndDownloadHotUpdate { [weak self] outcome in
                guard let self else { return }
                self.syncCache("appInfo", value: self.currentAppInfoJSON())
                self.resolveJS(reqId: reqId, ok: true, payloadJSON: outcome.toJSONString())
            }

        case "applyHotUpdate":
            WebBundleManager.shared.clearPendingFlag()
            DispatchQueue.main.async { [weak self] in
                self?.onReloadWebView?()
            }

        case "playSound":
            let kind = (payload["kind"] as? String) ?? "tap"
            AudioServicesPlaySystemSound(kind == "success" ? 1104 : 1104)

        case "haptic":
            let kind = (payload["kind"] as? String) ?? "tap"
            DispatchQueue.main.async {
                if kind == "success" {
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }

        case "syncLocalReminders":
            let itemsJson = (payload["itemsJson"] as? String) ?? "[]"
            ReminderManager.shared.syncLocalReminders(itemsJSON: itemsJson)

        case "syncEveningReminder":
            let enabled = (payload["enabled"] as? Bool) ?? false
            let from = (payload["remindFrom"] as? String) ?? ""
            let until = (payload["remindUntil"] as? String) ?? ""
            let interval = (payload["intervalMinutes"] as? Int) ?? 0
            ReminderManager.shared.syncEveningReminder(enabled: enabled, remindFrom: from, remindUntil: until, intervalMinutes: interval)

        case "requestNotificationPermission":
            ReminderManager.shared.requestPermission()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                self?.syncCache("notifStatus", value: ReminderManager.shared.statusJSONString())
            }

        case "captureScreen":
            let reqId = (payload["reqId"] as? String) ?? ""
            handleCaptureScreen(reqId: reqId)

        default:
            break
        }
    }

    func notifyHotUpdateReady(version: String, notes: String) {
        let js = "window.__zhixingHotUpdateReady && window.__zhixingHotUpdateReady(\(jsQuote(version)), \(jsQuote(notes)));"
        evalJS(js)
    }

    private func handleHttpRequest(reqId: String, method: String, path: String, bodyJson: String) {
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(AppConfig.apiBaseURL)/\(cleanPath)") else {
            resolveJS(reqId: reqId, ok: false, payloadJSON: errorJSON("无效请求地址"))
            return
        }
        let upper = method.uppercased()
        var bodyData: Data?
        if upper != "GET" && upper != "HEAD" {
            if !bodyJson.isEmpty {
                bodyData = Data(bodyJson.utf8)
            } else if upper != "DELETE" {
                bodyData = Data("{}".utf8)
            }
        }
        let req = NetworkClient.authorizedRequest(url: url, method: upper, body: bodyData)
        NetworkClient.session.dataTask(with: req) { [weak self] data, resp, error in
            guard let self else { return }
            if let error {
                self.resolveJS(reqId: reqId, ok: false, payloadJSON: self.errorJSON(error.localizedDescription))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let rawData = data ?? Data()
            if (200...299).contains(code) {
                let raw = String(data: rawData, encoding: .utf8) ?? "{}"
                self.resolveJS(reqId: reqId, ok: true, payloadJSON: raw.isEmpty ? "{}" : raw)
            } else {
                let detail = NetworkClient.extractErrorDetail(data: rawData, statusCode: code)
                self.resolveJS(reqId: reqId, ok: false, payloadJSON: self.errorJSON(detail))
            }
        }.resume()
    }

    private func handleHttpStream(reqId: String, path: String, bodyJson: String) {
        cancelStream(reqId: reqId)
        let cleanPath = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: "\(AppConfig.apiBaseURL)/\(cleanPath)") else {
            emitStreamEvent(reqId: reqId, eventType: "error", payload: "无效流式请求地址")
            return
        }
        var req = NetworkClient.authorizedRequest(url: url, method: "POST", body: Data(bodyJson.utf8))
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let task = NetworkClient.session.dataTask(with: req)

        var buffer = ""
        var eventName = "message"
        var dataLines: [String] = []
        var receivedDone = false

        NetworkClient.delegate.registerStream(
            task: task,
            onChunk: { [weak self] chunk in
                guard let self, let text = String(data: chunk, encoding: .utf8) else { return }
                buffer.append(text.replacingOccurrences(of: "\r\n", with: "\n"))
                while let range = buffer.range(of: "\n") {
                    let line = String(buffer[..<range.lowerBound])
                    buffer.removeSubrange(..<range.upperBound)
                    if line.isEmpty {
                        if !dataLines.isEmpty {
                            let joined = dataLines.joined(separator: "\n")
                            if eventName == "done" { receivedDone = true }
                            self.dispatchSseChunk(reqId: reqId, eventName: eventName, data: joined)
                            dataLines.removeAll()
                        }
                        eventName = "message"
                    } else if line.hasPrefix("event:") {
                        eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:") {
                        dataLines.append(line.dropFirst(5).trimmingCharacters(in: .whitespaces))
                    }
                }
            },
            onComplete: { [weak self] httpResp, error in
                guard let self else { return }
                self.lock.lock()
                self.activeStreams.removeValue(forKey: reqId)
                self.lock.unlock()

                if let error = error as NSError?, error.code == NSURLErrorCancelled {
                    return
                }
                if let httpResp, !(200...299).contains(httpResp.statusCode) {
                    self.emitStreamEvent(reqId: reqId, eventType: "error", payload: "流式请求失败（HTTP \(httpResp.statusCode)）")
                    return
                }
                if let error {
                    self.emitStreamEvent(reqId: reqId, eventType: "error", payload: error.localizedDescription)
                    return
                }
                if !dataLines.isEmpty {
                    let joined = dataLines.joined(separator: "\n")
                    if eventName == "done" { receivedDone = true }
                    self.dispatchSseChunk(reqId: reqId, eventName: eventName, data: joined)
                }
                if !receivedDone {
                    self.emitStreamEvent(reqId: reqId, eventType: "done", payload: "")
                }
            }
        )

        lock.lock()
        activeStreams[reqId] = task
        lock.unlock()
        task.resume()
    }

    private func cancelStream(reqId: String) {
        lock.lock()
        let task = activeStreams.removeValue(forKey: reqId)
        lock.unlock()
        if let task {
            NetworkClient.delegate.unregisterStream(taskId: task.taskIdentifier)
            task.cancel()
        }
    }

    private func dispatchSseChunk(reqId: String, eventName: String, data: String) {
        switch eventName {
        case "meta":
            emitStreamEvent(reqId: reqId, eventType: "meta", payload: data)
        case "delta":
            if let obj = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
               let text = obj["text"] as? String {
                emitStreamEvent(reqId: reqId, eventType: "delta", payload: text)
            } else {
                emitStreamEvent(reqId: reqId, eventType: "delta", payload: data)
            }
        case "error":
            if let obj = try? JSONSerialization.jsonObject(with: Data(data.utf8)) as? [String: Any],
               let detail = obj["detail"] as? String {
                emitStreamEvent(reqId: reqId, eventType: "error", payload: detail)
            } else {
                emitStreamEvent(reqId: reqId, eventType: "error", payload: data)
            }
        case "done":
            emitStreamEvent(reqId: reqId, eventType: "done", payload: "")
        default:
            break
        }
    }

    private func handleCaptureScreen(reqId: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let webView = self.webView else {
                self?.resolveJS(reqId: reqId, ok: false, payloadJSON: self?.errorJSON("页面尚未就绪") ?? "{}")
                return
            }
            let config = WKSnapshotConfiguration()
            webView.takeSnapshot(with: config) { image, error in
                guard let image, error == nil else {
                    self.resolveJS(reqId: reqId, ok: false, payloadJSON: self.errorJSON("截屏失败，请重试"))
                    return
                }
                DispatchQueue.global(qos: .userInitiated).async {
                    let maxSide: CGFloat = 2000
                    let size = image.size
                    let longest = max(size.width * image.scale, size.height * image.scale)
                    let targetImage: UIImage
                    if longest > maxSide {
                        let ratio = maxSide / longest
                        let newSize = CGSize(width: size.width * image.scale * ratio, height: size.height * image.scale * ratio)
                        let renderer = UIGraphicsImageRenderer(size: newSize)
                        targetImage = renderer.image { _ in
                            image.draw(in: CGRect(origin: .zero, size: newSize))
                        }
                    } else {
                        targetImage = image
                    }
                    guard let jpeg = targetImage.jpegData(compressionQuality: 0.8) else {
                        self.resolveJS(reqId: reqId, ok: false, payloadJSON: self.errorJSON("截屏编码失败"))
                        return
                    }
                    let payload: [String: Any] = [
                        "width": Int(targetImage.size.width * targetImage.scale),
                        "height": Int(targetImage.size.height * targetImage.scale),
                        "contentType": "image/jpeg",
                        "data": jpeg.base64EncodedString(),
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: payload),
                       let str = String(data: data, encoding: .utf8) {
                        self.resolveJS(reqId: reqId, ok: true, payloadJSON: str)
                    } else {
                        self.resolveJS(reqId: reqId, ok: false, payloadJSON: self.errorJSON("截屏序列化失败"))
                    }
                }
            }
        }
    }

    private func syncCache(_ key: String, value: String) {
        evalJS("window.__zhixingSyncCache && window.__zhixingSyncCache(\(jsQuote(key)), \(jsQuote(value)));")
    }

    private func resolveJS(reqId: String, ok: Bool, payloadJSON: String) {
        let js = "window.__zhixingResolve && window.__zhixingResolve(\(jsQuote(reqId)), \(ok ? "true" : "false"), \(jsQuote(payloadJSON)));"
        evalJS(js)
    }

    private func emitStreamEvent(reqId: String, eventType: String, payload: String) {
        let js = "window.__zhixingStreamEvent && window.__zhixingStreamEvent(\(jsQuote(reqId)), \(jsQuote(eventType)), \(jsQuote(payload)));"
        evalJS(js)
    }

    private func evalJS(_ js: String) {
        DispatchQueue.main.async { [weak self] in
            self?.webView?.evaluateJavaScript(js, completionHandler: nil)
        }
    }

    private func errorJSON(_ message: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: ["message": message])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{\"message\":\"请求失败\"}"
    }

    private func jsQuote(_ str: String) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: [str]),
           let arrStr = String(data: data, encoding: .utf8),
           arrStr.count >= 2 {
            return String(arrStr.dropFirst().dropLast())
        }
        return "\"\""
    }
}
