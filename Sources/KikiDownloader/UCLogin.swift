import Foundation

final class UCLoginClient {
    private let session: URLSession

    init(session: URLSession = URLSession(configuration: .ephemeral)) {
        self.session = session
    }

    func verifyWebLogin(cookies: [HTTPCookie]) async throws -> CloudAccount {
        guard let storage = session.configuration.httpCookieStorage else {
            throw CloudError.requestFailed("无法创建 UC 登录会话。")
        }
        func isUCCookie(_ cookie: HTTPCookie) -> Bool {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (domain == "uc.cn" || domain.hasSuffix(".uc.cn"))
                && (cookie.expiresDate == nil || cookie.expiresDate! > Date())
        }
        cookies.filter(isUCCookie).forEach { storage.setCookie($0) }
        let apiURL = URL(string: "https://pc-api.uc.cn/")!
        guard (storage.cookies(for: apiURL) ?? []).contains(where: {
            ($0.name == "__pus" || $0.name == "__puus") && !$0.value.isEmpty
        }) else {
            throw CloudError.requestFailed("未检测到可用于 UC 网盘的登录凭证，请先完成登录。")
        }
        var request = URLRequest(url: URL(string: "https://drive.uc.cn/account/info")!)
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
                         + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let status = (response as? HTTPURLResponse).map { "（HTTP \($0.statusCode)）" } ?? ""
            throw CloudError.requestFailed("无法连接 UC\(status)。")
        }
        let result: CommonCloudAccountResponse
        do {
            result = try JSONDecoder().decode(CommonCloudAccountResponse.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
        guard result.success, let info = result.data else {
            throw CloudError.requestFailed("未能验证 UC 账号，请确认登录后重试。")
        }
        let verifiedCookies = (storage.cookies ?? []).filter(isUCCookie)
        let responseID = [info.id, info.accountID, info.uid, info.userID]
            .compactMap { $0?.value }.first { !$0.isEmpty }
        guard responseID != nil || info.nickname?.isEmpty == false else {
            throw CloudError.requestFailed("未能验证 UC 账号，请确认登录后重试。")
        }
        let id = responseID ?? verifiedCookies.first(where: { $0.name == "__uid" && !$0.value.isEmpty })?.value
        guard let id, !id.isEmpty else {
            throw CloudError.requestFailed("UC 未返回账号标识，无法安全保存账号。")
        }
        return CloudAccount(id: "uc:" + id, name: info.nickname.flatMap { $0.isEmpty ? nil : $0 } ?? "UC 用户",
                            cookies: verifiedCookies.map(CloudCookie.init), provider: .uc)
    }
}
