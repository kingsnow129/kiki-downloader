import Foundation

struct PikPakRefreshResult {
    let accessToken: String
    let refreshToken: String?
}

final class PikPakRefreshClient {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = NetworkProxy.configuration()) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func refresh(_ credential: PikPakCredential) async throws -> PikPakRefreshResult {
        guard let token = credential.refreshToken, Self.valid(token), Self.valid(credential.deviceID) else {
            throw CloudError.requestFailed("PikPak 缺少可用的刷新凭证，请重新登录原账号。")
        }
        var request = URLRequest(url: URL(string: "https://user.mypikpak.com/v1/auth/token")!)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(PikPakProvider().userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://mypikpak.com", forHTTPHeaderField: "Origin")
        request.setValue("https://mypikpak.com/", forHTTPHeaderField: "Referer")
        request.setValue(PikPakDriveService.webClientID, forHTTPHeaderField: "X-Client-Id")
        request.setValue(credential.deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue("8.1.4", forHTTPHeaderField: "X-Sdk-Version")
        request.setValue("301", forHTTPHeaderField: "X-Protocol-Version")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token", "client_id": PikPakDriveService.webClientID, "refresh_token": token
        ])
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("PikPak 登录令牌续期失败（HTTP \(http.statusCode)）。")
        }
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = (body["access_token"] ?? body["accessToken"]) as? String, Self.valid(access) else {
            throw CloudError.requestFailed("PikPak 返回的续期结果不完整。")
        }
        if let userID = (body["sub"] ?? body["user_id"]) as? String, !userID.isEmpty {
            guard userID == credential.userID else {
                throw CloudError.requestFailed("PikPak 返回的续期账号与原账号不一致。")
            }
        } else {
            var verify = URLRequest(url: URL(string: "https://user.mypikpak.com/v1/user/me")!)
            verify.httpShouldHandleCookies = false
            verify.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
            verify.setValue(PikPakDriveService.webClientID, forHTTPHeaderField: "X-Client-Id")
            verify.setValue(credential.deviceID, forHTTPHeaderField: "X-Device-Id")
            verify.setValue(PikPakProvider().userAgent, forHTTPHeaderField: "User-Agent")
            verify.setValue("https://mypikpak.com", forHTTPHeaderField: "Origin")
            verify.setValue("https://mypikpak.com/", forHTTPHeaderField: "Referer")
            let (identityData, identityResponse) = try await session.diagnosticData(for: verify)
            guard let identityHTTP = identityResponse as? HTTPURLResponse, (200..<300).contains(identityHTTP.statusCode),
                  let identity = try JSONSerialization.jsonObject(with: identityData) as? [String: Any],
                  (identity["sub"] as? String ?? identity["user_id"] as? String) == credential.userID else {
                throw CloudError.requestFailed("无法确认 PikPak 续期账号，请重新登录原账号。")
            }
        }
        let next = (body["refresh_token"] ?? body["refreshToken"]) as? String
        guard next.map(Self.valid) ?? true else {
            throw CloudError.requestFailed("PikPak 返回的刷新凭证无效。")
        }
        return PikPakRefreshResult(accessToken: access, refreshToken: next ?? token)
    }

    private static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }
    }
}

@MainActor
final class PikPakRenewal {
    static var shared: PikPakRenewal?

    private struct Running {
        let id: UUID
        let task: Task<CloudAccount, Error>
    }
    private weak var accounts: CloudAccounts?
    private var running: [String: Running] = [:]
    private let refresh: @MainActor (PikPakCredential) async throws -> PikPakRefreshResult

    init(accounts: CloudAccounts, refresh: @escaping @MainActor (PikPakCredential) async throws -> PikPakRefreshResult = {
        try await PikPakRefreshClient().refresh($0)
    }) {
        self.accounts = accounts
        self.refresh = refresh
    }

    static func renewCurrent(accountID: String, expected: PikPakCredential) async throws -> CloudAccount {
        guard let shared else { throw CloudError.requestFailed("PikPak 自动续期不可用，请重新登录原账号。") }
        return try await shared.renew(accountID: accountID, expected: expected)
    }

    func renew(accountID: String, expected: PikPakCredential) async throws -> CloudAccount {
        guard let accounts,
              let account = accounts.accounts.first(where: { $0.id == accountID && $0.cloud == .pikpak }),
              let previous = account.pikPakCredential, previous.userID == expected.userID,
              previous.deviceID == expected.deviceID else {
            throw CloudError.requestFailed("PikPak 原账号或设备已变更，请重新登录原账号。")
        }
        if let existing = running[accountID] {
            return try await existing.task.value
        }
        if previous != expected {
            guard previous.refreshPending != true, previous.accessToken != expected.accessToken else {
                throw CloudError.requestFailed("PikPak 账号凭证已变更，请重新登录原账号。")
            }
            return account
        }
        guard previous.refreshPending != true else {
            throw CloudError.requestFailed("上次 PikPak 续期结果不确定，请重新登录原账号。")
        }
        guard previous.refreshToken?.isEmpty == false else {
            throw CloudError.requestFailed("PikPak 未保存刷新凭证，请重新登录原账号以启用自动续期。")
        }
        let id = UUID()
        let task = Task { @MainActor in
            let pendingAccount = try accounts.beginPikPakRefresh(accountID: accountID, expected: previous)
            guard let pending = pendingAccount.pikPakCredential else { throw CloudError.invalidResponse }
            let result = try await refresh(pending)
            return try accounts.finishPikPakRefresh(accountID: accountID, expected: pending,
                                                    accessToken: result.accessToken,
                                                    refreshToken: result.refreshToken)
        }
        running[accountID] = Running(id: id, task: task)
        defer { if running[accountID]?.id == id { running[accountID] = nil } }
        return try await task.value
    }
}
