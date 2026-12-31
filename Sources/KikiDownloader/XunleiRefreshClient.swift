import Foundation

struct XunleiRefreshResult {
    let accessToken: String
    let refreshToken: String?
}

final class XunleiRefreshClient {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = NetworkProxy.configuration()) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func refresh(_ credential: XunleiCredential) async throws -> XunleiRefreshResult {
        guard let token = credential.refreshToken, !token.isEmpty, !credential.deviceID.isEmpty else {
            throw CloudError.requestFailed("迅雷缺少可用的刷新凭证，请重新登录原账号。")
        }
        var request = URLRequest(url: URL(string: "https://xluser-ssl.xunlei.com/v1/auth/token")!)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("https://pan.xunlei.com", forHTTPHeaderField: "Origin")
        request.setValue("https://pan.xunlei.com/", forHTTPHeaderField: "Referer")
        request.setValue(XunleiDriveService.clientID, forHTTPHeaderField: "X-Client-Id")
        request.setValue(credential.deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        request.setValue("\"Google Chrome\";v=\"131\", \"Chromium\";v=\"131\", \"Not_A Brand\";v=\"24\"",
                         forHTTPHeaderField: "Sec-CH-UA")
        request.setValue("?0", forHTTPHeaderField: "Sec-CH-UA-Mobile")
        request.setValue("\"Windows\"", forHTTPHeaderField: "Sec-CH-UA-Platform")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token", "client_id": XunleiDriveService.clientID, "refresh_token": token
        ])
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("迅雷登录令牌续期失败（HTTP \(http.statusCode)）。")
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = (body["access_token"] ?? body["accessToken"]) as? String,
              Self.validToken(access) else {
            throw CloudError.requestFailed("迅雷返回的续期结果不完整。")
        }
        if let userID = body["sub"] as? String, !userID.isEmpty, userID != credential.userID {
            throw CloudError.requestFailed("迅雷返回的续期账号与原账号不一致。")
        }
        let next = (body["refresh_token"] ?? body["refreshToken"]) as? String
        guard next.map(Self.validToken) ?? true else {
            throw CloudError.requestFailed("迅雷返回的刷新凭证无效。")
        }
        return XunleiRefreshResult(accessToken: access, refreshToken: next)
    }

    private static func validToken(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }
    }
}
