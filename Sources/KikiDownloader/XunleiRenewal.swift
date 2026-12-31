import Foundation

@MainActor
final class XunleiRenewal {
    static var shared: XunleiRenewal?

    private enum Kind {
        case verification, access
    }
    private struct Running {
        let id: UUID
        let kind: Kind
        let task: Task<CloudAccount, Error>
    }

    private weak var accounts: CloudAccounts?
    private var running: [String: Running] = [:]
    private var blockedUntil: [String: Date] = [:]
    private var accessBlockedUntil: [String: Date] = [:]
    private let obtain: @MainActor (UUID, XunleiCredential) async throws -> XunleiCredential
    private let obtainAccess: @MainActor (UUID, XunleiCredential) async throws -> XunleiCredential
    private let refresh: @MainActor (XunleiCredential) async throws -> XunleiRefreshResult
    private let verify: @MainActor (CloudAccount) async throws -> Void

    init(accounts: CloudAccounts,
         obtain: @escaping @MainActor (UUID, XunleiCredential) async throws -> XunleiCredential =
            XunleiRenewal.obtainCredential,
         obtainAccess: @escaping @MainActor (UUID, XunleiCredential) async throws -> XunleiCredential =
            XunleiRenewal.obtainAccessCredential,
         refresh: @escaping @MainActor (XunleiCredential) async throws -> XunleiRefreshResult = {
            try await XunleiRefreshClient().refresh($0)
         },
         verify: @escaping @MainActor (CloudAccount) async throws -> Void = {
            try await XunleiDriveService(account: $0, configuration: NetworkProxy.configuration()).verify()
         }) {
        self.accounts = accounts
        self.obtain = obtain
        self.obtainAccess = obtainAccess
        self.refresh = refresh
        self.verify = verify
    }

    static func renewCurrent(accountID: String, expected: XunleiCredential) async throws -> CloudAccount {
        guard let shared else {
            throw CloudError.requestFailed("迅雷验证信息更新不可用，请重新登录原账号。")
        }
        return try await shared.renew(accountID: accountID, expected: expected)
    }

    static func renewAccessCurrent(accountID: String, expected: XunleiCredential) async throws -> CloudAccount {
        guard let shared else {
            throw CloudError.requestFailed("迅雷登录信息更新不可用，请重新登录原账号。")
        }
        return try await shared.renewAccess(accountID: accountID, expected: expected)
    }

    func renew(accountID: String, expected: XunleiCredential) async throws -> CloudAccount {
        try await renew(accountID: accountID, expected: expected, kind: .verification)
    }

    func renewAccess(accountID: String, expected: XunleiCredential) async throws -> CloudAccount {
        try await renew(accountID: accountID, expected: expected, kind: .access)
    }

    private func renew(accountID: String, expected: XunleiCredential, kind: Kind) async throws -> CloudAccount {
        guard let accounts,
              let account = accounts.accounts.first(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = account.xunleiCredential else {
            throw CloudError.requestFailed("原迅雷账号不可用，请重新登录。")
        }
        if previous != expected {
            guard previous.userID == expected.userID, previous.deviceID == expected.deviceID,
                  previous.webSessionID == expected.webSessionID else { return account }
            if kind == .access, previous.accessToken != expected.accessToken { return account }
            if kind == .verification, previous.captchaToken != expected.captchaToken { return account }
        }
        if let existing = running[accountID] {
            let result = try await existing.task.value
            if running[accountID]?.id == existing.id { running[accountID] = nil }
            if existing.kind == kind { return result }
            return try await renew(accountID: accountID, expected: previous, kind: kind)
        }
        guard previous.refreshPending != true else {
            throw CloudError.requestFailed("上次迅雷令牌或网页验证更新结果不确定，为避免重复使用旧凭证，请重新登录原账号。")
        }
        if previous.webSessionStale == true, previous.refreshToken == nil {
            throw CloudError.requestFailed("迅雷网页登录会话需要重新建立，请重新登录原账号。")
        }
        let directRefresh = kind == .access && previous.refreshToken?.isEmpty == false
        if !directRefresh {
            guard #available(macOS 14.0, *), previous.webSessionID != nil else {
                throw CloudError.requestFailed("此迅雷账号没有保存网页会话，请重新登录原账号以启用自动更新。")
            }
        }
        let deadline = kind == .access ? accessBlockedUntil[accountID] : blockedUntil[accountID]
        if let deadline, deadline > Date() {
            throw CloudError.requestFailed("迅雷自动更新暂不可用，请稍后重试或重新登录原账号。")
        }
        let id = UUID()
        let task = Task { @MainActor in
            if directRefresh {
                let pendingAccount = try accounts.beginXunleiRefresh(accountID: accountID, expected: previous)
                guard let pending = pendingAccount.xunleiCredential else { throw CloudError.invalidResponse }
                let result = try await refresh(pending)
                let updated = try accounts.finishXunleiRefresh(accountID: accountID, expected: pending,
                                                                accessToken: result.accessToken,
                                                                refreshToken: result.refreshToken)
                guard let saved = updated.xunleiCredential else { throw CloudError.invalidResponse }
                if saved.accessToken != result.accessToken { return updated }
                guard result.refreshToken != nil else {
                    throw CloudError.requestFailed("迅雷已更新登录信息，但未返回下次续期凭证，请重新登录原账号。")
                }
                do {
                    try await verify(updated)
                } catch let error as XunleiVerificationError where error.canRenew {
                    return updated
                }
                return updated
            }
            guard let sessionID = previous.webSessionID else { throw CloudError.invalidResponse }
            let protectedWebRead = kind == .verification && previous.refreshToken?.isEmpty == false
            let pending = protectedWebRead
                ? try accounts.beginXunleiWebVerification(accountID: accountID, expected: previous).xunleiCredential
                : nil
            var fresh = try await (kind == .access ? obtainAccess(sessionID, previous) :
                                   obtain(sessionID, previous))
            guard fresh.userID == previous.userID, fresh.deviceID == previous.deviceID else {
                throw CloudError.requestFailed("迅雷网页账号或设备已变更，请重新登录原账号。")
            }
            if kind == .verification {
                guard let token = fresh.captchaToken, !token.isEmpty, token != previous.captchaToken else {
                    throw CloudError.requestFailed("网页未提供可用的新迅雷验证信息，请在网页完成可能出现的验证后重新登录。")
                }
            } else {
                guard !fresh.accessToken.isEmpty, fresh.accessToken != previous.accessToken else {
                    throw CloudError.requestFailed("网页未提供新的迅雷登录信息，请重新登录原账号。")
                }
            }
            fresh.webSessionID = sessionID
            if let pending {
                let updated = try accounts.finishXunleiWebVerification(accountID: accountID,
                                                                         expected: pending, observed: fresh)
                guard updated.xunleiCredential?.captchaToken == fresh.captchaToken else { return updated }
                try Task.checkCancellation()
                try await verify(updated)
                return updated
            }
            try Task.checkCancellation()
            if kind == .verification, fresh.accessToken != previous.accessToken {
                throw CloudError.requestFailed("迅雷网页登录信息已变化，请重新登录原账号。")
            }
            var candidate = account
            candidate.xunleiCredential = fresh
            try await verify(candidate)
            try Task.checkCancellation()
            if kind == .access {
                return try accounts.updateXunleiAccessCredential(fresh, accountID: accountID, expected: previous)
            }
            return try accounts.updateXunleiCredential(fresh, accountID: accountID, expected: previous)
        }
        running[accountID] = Running(id: id, kind: kind, task: task)
        defer { if running[accountID]?.id == id { running[accountID] = nil } }
        do {
            let result = try await task.value
            if kind == .access { accessBlockedUntil[accountID] = nil } else { blockedUntil[accountID] = nil }
            return result
        } catch {
            if !(error is CancellationError) {
                if kind == .access { accessBlockedUntil[accountID] = Date().addingTimeInterval(60) }
                else { blockedUntil[accountID] = Date().addingTimeInterval(60) }
            }
            throw error
        }
    }

    private static func obtainCredential(sessionID: UUID, previous: XunleiCredential) async throws -> XunleiCredential {
        try await readCredential(sessionID: sessionID, previous: previous, access: false)
    }

    private static func obtainAccessCredential(sessionID: UUID, previous: XunleiCredential) async throws -> XunleiCredential {
        try await readCredential(sessionID: sessionID, previous: previous, access: true)
    }

    private static func readCredential(sessionID: UUID, previous: XunleiCredential,
                                       access: Bool) async throws -> XunleiCredential {
        let model = CloudWebLoginModel(provider: .xunlei, webSessionID: sessionID)
        defer { model.close() }
        model.start()
        let deadline = Date().addingTimeInterval(20)
        var missingCredentials = false
        var reloaded = false
        while Date() < deadline {
            try Task.checkCancellation()
            if let error = model.error { throw CloudError.requestFailed(error) }
            if model.pageLoaded {
                do {
                    let credential = try await model.readXunleiCredential()
                    missingCredentials = false
                    guard credential.userID == previous.userID, credential.deviceID == previous.deviceID else {
                        throw CloudError.requestFailed("迅雷网页账号或设备已变更，请重新登录原账号。")
                    }
                    if access && credential.accessToken != previous.accessToken {
                        return credential
                    }
                    if !access, let token = credential.captchaToken, !token.isEmpty, token != previous.captchaToken {
                        return credential
                    }
                    if !access, !reloaded {
                        reloaded = true
                        if try await model.clearRejectedXunleiVerification(previous.captchaToken) {
                            model.webView.reload()
                        }
                    }
                } catch is XunleiWebCredentialError {
                    missingCredentials = true
                }
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        let message = missingCredentials ? "无法从保存的网页会话读取迅雷登录信息，请重新登录原账号。"
            : access ? "网页未提供新的迅雷登录信息，请重新登录原账号。"
            : "网页未提供新的迅雷验证信息，请在网页完成可能出现的验证后重新登录。"
        throw CloudError.requestFailed(message)
    }
}
