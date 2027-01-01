import Foundation

enum AppConfig {
    static let apiBaseURL = "https://123.57.24.43:28101/api/v1"
    static let feedbackBaseURL = "https://123.57.24.43:28402"
    static let feedbackProject = "zx"
    static let trustedSelfSignedHosts: Set<String> = [
        "123.57.24.43",
        "www.wangmax.online",
    ]
    static let webScheme = "zhixing"
    static let webHost = "app"
    static let entryURL = URL(string: "\(webScheme)://\(webHost)/index.html")!

    static var appVersionName: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "2.1.0"
    }

    static var appVersionCode: Int {
        Int((Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "1") ?? 1
    }
}
