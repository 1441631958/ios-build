import Foundation
import UIKit

struct FeedbackUploadAttachment {
    let filename: String
    let contentType: String
    let data: Data
}

final class FeedbackClient {
    static let shared = FeedbackClient()
    static let maxAttachmentCount = 10
    static let maxAttachmentSize = 10 * 1024 * 1024

    private var baseProjectURL: String {
        "\(AppConfig.feedbackBaseURL)/api/v1/projects/\(AppConfig.feedbackProject)"
    }

    private var clientId: String {
        SessionStore.shared.feedbackClientId
    }

    private func contextDict() -> [String: Any] {
        [
            "app_version": AppConfig.appVersionName,
            "version_code": AppConfig.appVersionCode,
            "device": UIDevice.current.model,
            "ios": UIDevice.current.systemVersion,
            "platform": "ios",
        ]
    }

    func handle(action: String, params: [String: Any], completion: @escaping (Result<String, Error>) -> Void) {
        switch action {
        case "capabilities":
            let obj: [String: Any] = [
                "attachments": true,
                "maxFiles": Self.maxAttachmentCount,
                "maxFileSize": Self.maxAttachmentSize,
            ]
            completion(.success(jsonString(obj)))

        case "list":
            guard var comps = URLComponents(string: "\(baseProjectURL)/tickets") else {
                completion(.failure(err("反馈地址无效")))
                return
            }
            comps.queryItems = [
                URLQueryItem(name: "client_id", value: clientId),
                URLQueryItem(name: "limit", value: "50"),
            ]
            executeRaw(URLRequest(url: comps.url!), completion: completion)

        case "detail":
            let ticketId = parseInt64(params["ticketId"]) ?? parseInt64(params["issueNumber"]) ?? 0
            guard ticketId > 0, var comps = URLComponents(string: "\(baseProjectURL)/tickets/\(ticketId)") else {
                completion(.failure(err("缺少工单 ID")))
                return
            }
            comps.queryItems = [URLQueryItem(name: "client_id", value: clientId)]
            executeRaw(URLRequest(url: comps.url!), completion: completion)

        case "create":
            do {
                let files = try parseAttachments(params)
                let category = (params["category"] as? String) ?? "功能异常"
                let title = ((params["title"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let detail = ((params["detail"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: "\(baseProjectURL)/tickets") else {
                    completion(.failure(err("反馈地址无效")))
                    return
                }
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                if files.isEmpty {
                    req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                    let payload: [String: Any] = [
                        "client_id": clientId,
                        "category": category,
                        "title": title,
                        "body": detail,
                        "context": contextDict(),
                    ]
                    req.httpBody = try JSONSerialization.data(withJSONObject: payload)
                } else {
                    let boundary = "Boundary-\(UUID().uuidString)"
                    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                    let ctxStr = jsonString(contextDict())
                    req.httpBody = buildMultipartBody(
                        boundary: boundary,
                        fields: [
                            ("client_id", clientId),
                            ("category", category),
                            ("title", title),
                            ("body", detail),
                            ("context", ctxStr),
                        ],
                        files: files
                    )
                }
                executeRaw(req, completion: completion)
            } catch {
                completion(.failure(error))
            }

        case "reply":
            let ticketId = parseInt64(params["ticketId"]) ?? parseInt64(params["issueNumber"]) ?? 0
            guard ticketId > 0, let url = URL(string: "\(baseProjectURL)/tickets/\(ticketId)/messages") else {
                completion(.failure(err("缺少工单 ID")))
                return
            }
            do {
                let files = try parseAttachments(params)
                let content = ((params["content"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                var req = URLRequest(url: url)
                req.httpMethod = "POST"
                if files.isEmpty {
                    req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
                    req.httpBody = try JSONSerialization.data(withJSONObject: [
                        "client_id": clientId,
                        "content": content,
                    ])
                } else {
                    let boundary = "Boundary-\(UUID().uuidString)"
                    req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
                    req.httpBody = buildMultipartBody(
                        boundary: boundary,
                        fields: [
                            ("client_id", clientId),
                            ("content", content),
                        ],
                        files: files
                    )
                }
                executeRaw(req) { result in
                    switch result {
                    case .failure(let e):
                        completion(.failure(e))
                    case .success(let raw):
                        if let data = raw.data(using: .utf8),
                           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let messages = obj["messages"] as? [[String: Any]],
                           let lastUser = messages.last(where: { ($0["role"] as? String) == "user" }) {
                            completion(.success(self.jsonString(lastUser)))
                        } else {
                            completion(.success(raw))
                        }
                    }
                }
            } catch {
                completion(.failure(error))
            }

        case "attachment":
            let attId = parseInt64(params["attachmentId"]) ?? 0
            guard attId > 0, var comps = URLComponents(string: "\(baseProjectURL)/attachments/\(attId)") else {
                completion(.failure(err("缺少附件 ID")))
                return
            }
            comps.queryItems = [URLQueryItem(name: "client_id", value: clientId)]
            NetworkClient.session.dataTask(with: URLRequest(url: comps.url!)) { data, resp, error in
                if let error {
                    completion(.failure(error))
                    return
                }
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(code), let data else {
                    let msg = NetworkClient.extractErrorDetail(data: data ?? Data(), statusCode: code)
                    completion(.failure(self.err(msg)))
                    return
                }
                let out: [String: Any] = [
                    "id": attId,
                    "size": data.count,
                    "data": data.base64EncodedString(),
                ]
                completion(.success(self.jsonString(out)))
            }.resume()

        default:
            completion(.failure(err("未知反馈操作：\(action)")))
        }
    }

    private func parseAttachments(_ params: [String: Any]) throws -> [FeedbackUploadAttachment] {
        guard let arr = params["attachments"] as? [[String: Any]], !arr.isEmpty else { return [] }
        if arr.count > Self.maxAttachmentCount {
            throw err("单条消息最多上传 \(Self.maxAttachmentCount) 个文件")
        }
        var result: [FeedbackUploadAttachment] = []
        for (idx, item) in arr.enumerated() {
            let filename = ((item["filename"] as? String)?.isEmpty == false) ? (item["filename"] as! String) : "attachment_\(idx + 1)"
            let contentType = ((item["contentType"] as? String)?.isEmpty == false) ? (item["contentType"] as! String) : "application/octet-stream"
            let raw = (item["data"] as? String) ?? ""
            let b64 = raw.hasPrefix("data:") ? String(raw.split(separator: ",", maxSplits: 1).last ?? "") : raw
            guard let decoded = Data(base64Encoded: b64, options: .ignoreUnknownCharacters), !decoded.isEmpty else {
                throw err("附件解码失败：\(filename)")
            }
            if decoded.count > Self.maxAttachmentSize {
                throw err("附件 \(filename) 超过 10MB 限制")
            }
            result.append(FeedbackUploadAttachment(filename: filename, contentType: contentType, data: decoded))
        }
        return result
    }

    private func buildMultipartBody(
        boundary: String,
        fields: [(String, String)],
        files: [FeedbackUploadAttachment]
    ) -> Data {
        var body = Data()
        for (name, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }
        for file in files {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"files\"; filename=\"\(file.filename)\"\r\n".data(using: .utf8)!)
            body.append("Content-Type: \(file.contentType)\r\n\r\n".data(using: .utf8)!)
            body.append(file.data)
            body.append("\r\n".data(using: .utf8)!)
        }
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)
        return body
    }

    private func executeRaw(_ req: URLRequest, completion: @escaping (Result<String, Error>) -> Void) {
        NetworkClient.session.dataTask(with: req) { data, resp, error in
            if let error {
                completion(.failure(error))
                return
            }
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let rawData = data ?? Data()
            if (200...299).contains(code) {
                let raw = String(data: rawData, encoding: .utf8) ?? "{}"
                completion(.success(raw.isEmpty ? "{}" : raw))
            } else {
                let msg = NetworkClient.extractErrorDetail(data: rawData, statusCode: code)
                completion(.failure(self.err(msg)))
            }
        }.resume()
    }

    private func parseInt64(_ value: Any?) -> Int64? {
        if let v = value as? Int64 { return v }
        if let v = value as? Int { return Int64(v) }
        if let v = value as? String { return Int64(v) }
        return nil
    }

    private func jsonString(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let raw = String(data: data, encoding: .utf8)
        else {
            return "{}"
        }
        return raw
    }

    private func err(_ message: String) -> NSError {
        NSError(domain: "FeedbackClient", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
