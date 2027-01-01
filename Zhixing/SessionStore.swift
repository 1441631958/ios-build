import Foundation

struct UserSession: Codable {
    let token: String
    let userId: Int
    let nickname: String
}

final class SessionStore {
    static let shared = SessionStore()

    private let defaults = UserDefaults.standard
    private let sessionKey = "zhixing_ios_session_v1"
    private let clientIdKey = "zhixing_ios_feedback_client_id_v1"

    var currentSession: UserSession? {
        guard let data = defaults.data(forKey: sessionKey) else { return nil }
        return try? JSONDecoder().decode(UserSession.self, from: data)
    }

    func save(token: String, userId: Int, nickname: String) {
        let session = UserSession(token: token, userId: userId, nickname: nickname)
        if let data = try? JSONEncoder().encode(session) {
            defaults.set(data, forKey: sessionKey)
        }
    }

    func clear() {
        defaults.removeObject(forKey: sessionKey)
    }

    func sessionJSONString() -> String {
        guard let session = currentSession,
              let data = try? JSONEncoder().encode(session),
              let raw = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return raw
    }

    var feedbackClientId: String {
        if let existing = defaults.string(forKey: clientIdKey), !existing.isEmpty {
            return existing
        }
        let generated = "ios-\(UUID().uuidString.lowercased())"
        defaults.set(generated, forKey: clientIdKey)
        return generated
    }
}
