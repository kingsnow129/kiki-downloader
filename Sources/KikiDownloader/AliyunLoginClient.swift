import Foundation

struct AliyunLoginResult {
    let userID: String
    let name: String
    let accessToken: String
    let defaultDriveID: String
    let resourceDriveID: String?
    let domainID: String?
}

private struct AliyunUserResponse: Decodable {
    let userID: String
    let nickname: String?
    let name: String?
    let defaultDriveID: String?
    let resourceDriveID: String?
    let domainID: String?

    enum CodingKeys: String, CodingKey {
        case userID = "user_id", nickname = "nick_name", name
        case defaultDriveID = "default_drive_id", resourceDriveID = "resource_drive_id", domainID = "domain_id"
    }
}

final class AliyunLoginClient {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = NetworkProxy.configuration()) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func verify(accessToken: String) async throws -> AliyunLoginResult {
        guard !accessToken.isEmpty,
              accessToken.unicodeScalars.allSatisfy({ !CharacterSet.whitespacesAndNewlines.contains($0)
                  && !CharacterSet.controlCharacters.contains($0) }) else {
            throw CloudError.requestFailed("未检测到阿里云盘登录凭证，请先完成登录。")
        }
        var request = URLRequest(url: URL(string: "https://api.aliyundrive.com/v2/user/get")!)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(CloudProvider.aliyun.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("https://www.aliyundrive.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.aliyundrive.com", forHTTPHeaderField: "Origin")
        request.httpBody = Data("{}".utf8)
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw CloudError.requestFailed("阿里云盘登录状态不可用，请重新登录。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("验证阿里云盘账号失败（HTTP \(http.statusCode)）。")
        }
        let user: AliyunUserResponse
        do {
            user = try JSONDecoder().decode(AliyunUserResponse.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
        let defaultDriveID = user.defaultDriveID.flatMap { $0.isEmpty ? nil : $0 }
        let resourceDriveID = user.resourceDriveID.flatMap { $0.isEmpty ? nil : $0 }
        guard !user.userID.isEmpty, let driveID = defaultDriveID ?? resourceDriveID else {
            throw CloudError.invalidResponse
        }
        let name = [user.nickname, user.name].compactMap { $0 }.first { !$0.isEmpty } ?? "阿里云盘用户"
        return AliyunLoginResult(userID: user.userID, name: name, accessToken: accessToken,
                                 defaultDriveID: driveID,
                                 resourceDriveID: resourceDriveID,
                                 domainID: user.domainID.flatMap { $0.isEmpty ? nil : $0 })
    }
}
