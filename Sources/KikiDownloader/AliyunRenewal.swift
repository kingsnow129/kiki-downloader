import Foundation

@MainActor
final class AliyunRenewal {
    static var shared: AliyunRenewal?

    private weak var accounts: CloudAccounts?
    private var running: [String: Task<CloudAccount, Error>] = [:]
    private var blockedUntil: [String: Date] = [:]
    private let obtain: @MainActor (UUID, String, Bool) async throws -> AliyunLoginResult

    init(accounts: CloudAccounts,
         obtain: @escaping @MainActor (UUID, String, Bool) async throws -> AliyunLoginResult = AliyunRenewal.obtainLogin) {
        self.accounts = accounts
        self.obtain = obtain
    }

    static func renewCurrent(accountID: String, previousToken: String,
                             manual: Bool = false) async throws -> CloudAccount {
        guard let shared else {
            throw CloudError.requestFailed("阿里自动续期不可用，请重新登录原账号。")
        }
        return try await shared.renew(accountID: accountID, previousToken: previousToken, manual: manual)
    }

    func renew(accountID: String, previousToken: String, manual: Bool = false) async throws -> CloudAccount {
        guard let accounts,
              let account = accounts.accounts.first(where: { $0.id == accountID && $0.cloud == .aliyun }),
              let credential = account.aliyunCredential else {
            throw CloudError.requestFailed("原阿里云盘账号不可用，请重新登录。")
        }
        if credential.accessToken != previousToken { return account }
        guard #available(macOS 14.0, *) else {
            throw CloudError.requestFailed("此 macOS 版本不支持隔离网页会话，请重新登录原账号。")
        }
        guard let sessionID = credential.webSessionID else {
            throw CloudError.requestFailed("此账号没有可续期的网页会话，请重新登录原账号。")
        }
        if !manual, let deadline = blockedUntil[accountID], deadline > Date() {
            throw CloudError.requestFailed("阿里自动续期暂时冷却，请稍后重试或手动续期。")
        }
        let task: Task<CloudAccount, Error>
        let ownsTask: Bool
        if let existing = running[accountID] {
            task = existing
            ownsTask = false
        } else {
            task = Task { @MainActor in
                let login = try await obtain(sessionID, previousToken, manual)
                try Task.checkCancellation()
                return try accounts.updateAliyunCredential(login, accountID: accountID,
                                                           expectedToken: previousToken, sessionID: sessionID)
            }
            running[accountID] = task
            ownsTask = true
        }
        defer { if ownsTask { running[accountID] = nil } }
        do {
            let result = try await task.value
            if ownsTask { blockedUntil[accountID] = nil }
            return result
        } catch {
            if ownsTask, !(error is CancellationError) {
                blockedUntil[accountID] = Date().addingTimeInterval(60)
            }
            throw error
        }
    }

    private static func obtainLogin(sessionID: UUID, previousToken: String,
                                    manual: Bool) async throws -> AliyunLoginResult {
        let model = CloudWebLoginModel(provider: .aliyun, webSessionID: sessionID)
        defer { model.close() }
        model.start()
        let deadline = Date().addingTimeInterval(30)
        var existingToken: String?
        while Date() < deadline {
            try Task.checkCancellation()
            if let error = model.error { throw CloudError.requestFailed(error) }
            if model.pageLoaded, let token = try await model.readAliyunToken(excluding: previousToken), !token.isEmpty {
                if token != previousToken {
                    return try await AliyunLoginClient().verify(accessToken: token)
                }
                existingToken = token
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        if manual, let existingToken {
            return try await AliyunLoginClient().verify(accessToken: existingToken)
        }
        throw CloudError.requestFailed("无法从已保存的阿里网页会话获取新凭证，请重新登录原账号。")
    }
}
