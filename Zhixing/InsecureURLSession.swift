import Foundation

final class SelfSignedSessionDelegate: NSObject, URLSessionDelegate, URLSessionDataDelegate {
    typealias ChunkHandler = (Data) -> Void
    typealias CompletionHandler = (HTTPURLResponse?, Error?) -> Void

    private let lock = NSLock()
    private var chunkHandlers: [Int: ChunkHandler] = [:]
    private var completionHandlers: [Int: CompletionHandler] = [:]
    private var responses: [Int: HTTPURLResponse] = [:]

    func registerStream(
        task: URLSessionDataTask,
        onChunk: @escaping ChunkHandler,
        onComplete: @escaping CompletionHandler
    ) {
        lock.lock()
        chunkHandlers[task.taskIdentifier] = onChunk
        completionHandlers[task.taskIdentifier] = onComplete
        lock.unlock()
    }

    func unregisterStream(taskId: Int) {
        lock.lock()
        chunkHandlers.removeValue(forKey: taskId)
        completionHandlers.removeValue(forKey: taskId)
        responses.removeValue(forKey: taskId)
        lock.unlock()
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           AppConfig.trustedSelfSignedHosts.contains(challenge.protectionSpace.host),
           let trust = challenge.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let http = response as? HTTPURLResponse {
            lock.lock()
            responses[dataTask.taskIdentifier] = http
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        let handler = chunkHandlers[dataTask.taskIdentifier]
        lock.unlock()
        handler?(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let resp = responses.removeValue(forKey: task.taskIdentifier)
        let handler = completionHandlers.removeValue(forKey: task.taskIdentifier)
        chunkHandlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        handler?(resp, error)
    }
}

enum NetworkClient {
    static let delegate = SelfSignedSessionDelegate()
    static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 45
        cfg.timeoutIntervalForResource = 300
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }()

    static func authorizedRequest(url: URL, method: String, body: Data? = nil, contentType: String? = "application/json; charset=utf-8") -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method.uppercased()
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let token = SessionStore.shared.currentSession?.token, !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body
        return req
    }

    static func extractErrorDetail(data: Data, statusCode: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let detail = obj["detail"] as? String, !detail.isEmpty {
                return detail
            }
            if let detailArr = obj["detail"] as? [[String: Any]] {
                let msgs = detailArr.compactMap { $0["msg"] as? String }
                if !msgs.isEmpty { return msgs.joined(separator: "；") }
            }
        }
        return "请求失败（HTTP \(statusCode)）"
    }
}
