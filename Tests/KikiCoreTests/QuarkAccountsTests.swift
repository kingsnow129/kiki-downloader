import Foundation
import Testing
import WebKit
@testable import KikiDownloader

private final class AccountMemoryStorage: CloudAccountStorage {
    var data: Data?
    var readFails = false
    var writeFails = false

    func read() throws -> Data? {
        if readFails { throw CloudError.invalidKeychainData }
        return data
    }

    func write(_ data: Data) throws {
        if writeFails { throw CloudError.invalidKeychainData }
        self.data = data
    }
}

@Suite
@MainActor
struct QuarkAccountsTests {
    @Test
    func baiduVerifyAndAddRequiresDriveAndNamesAccountsAutomatically() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        func verify(_ html: String) async throws -> Bool {
            let model = CloudWebLoginModel(provider: .baidu, webSessionID: UUID())
            defer { model.close() }
            model.webView.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
            model.webView.loadHTMLString(html, baseURL: URL(string: BaiduProvider.home))
            for _ in 0..<100 where !model.pageLoaded {
                try await Task.sleep(nanoseconds: 30_000_000)
            }
            var added = false
            model.verify(accounts: accounts) { added = true }
            for _ in 0..<100 where model.checking {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            #expect(added || model.error != nil)
            if let id = model.webSessionID {
                CloudWebSessions.scheduleRemoval(id, provider: .baidu)
                if !added { CloudWebSessions.cleanupLater(id, accounts: accounts, provider: .baidu) }
            }
            return added
        }
        #expect(try await verify("<p>扫码登录</p>") == false)
        #expect(accounts.accounts.isEmpty)
        let drive = "<nav>全部文件 回收站</nav>"
        #expect(try await verify(drive + "<span class='user-name'>示例</span>"))
        #expect(accounts.account(for: .baidu)?.name == "示例")
        #expect(try await verify(drive))
        #expect(accounts.account(for: .baidu)?.name == "百度账号 1")
        #expect(try await verify(drive))
        #expect(accounts.account(for: .baidu)?.name == "百度账号 2")
        #expect(accounts.accounts.count == 3)
        for account in accounts.accounts { try accounts.remove(account.id) }
        try await Task.sleep(nanoseconds: 1_500_000_000)
        #expect(accounts.error == nil)
    }

    @Test
    func baiduLoginUsesSharedNavigationRulesButSharesStayOnBaidu() throws {
        let login = CloudWebLoginModel(provider: .baidu)
        let share = CloudWebLoginModel(provider: .baidu, isBackgroundBrowser: true)
        defer { login.close(); share.close() }
        for host in ["open.weixin.qq.com", "graph.qq.com", "api.weibo.com", "login.dingtalk.com", "login.example.org"] {
            let url = try #require(URL(string: "https://\(host)/authorize"))
            #expect(login.allowsNavigation(to: url, mainFrame: true))
            #expect(!share.allowsNavigation(to: url, mainFrame: true))
        }
        let callback = try #require(URL(string: "https://passport.baidu.com/return"))
        #expect(login.allowsNavigation(to: callback, mainFrame: true))
        #expect(share.allowsNavigation(to: callback, mainFrame: true))
        for address in ["http://open.weixin.qq.com/", "file:///tmp/page", "custom://launch"] {
            let url = try #require(URL(string: address))
            #expect(!login.allowsNavigation(to: url, mainFrame: true))
            #expect(!share.allowsNavigation(to: url, mainFrame: true))
        }
    }

    @Test
    func baiduProfilesUseExistingAccountSelectionAndIsolatedStores() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let first = UUID(), second = UUID()
        for id in [first, second] {
            try accounts.add(CloudAccount(id: "baidu-\(id)", name: id.uuidString, cookies: [],
                                          provider: .baidu, baiduWebSessionID: id))
        }
        try accounts.select("baidu-\(first)")
        let restored = CloudAccounts(storage: storage)
        #expect(restored.account(for: .baidu)?.baiduWebSessionID == first)
        do {
            let a = CloudWebLoginModel(provider: .baidu, webSessionID: first)
            let b = CloudWebLoginModel(provider: .baidu, webSessionID: second)
            let guest = CloudWebLoginModel(provider: .baidu)
            defer { a.close(); b.close(); guest.close() }
            #expect(!guest.webView.configuration.websiteDataStore.isPersistent)
            let store = a.webView.configuration.websiteDataStore
            #expect(store !== b.webView.configuration.websiteDataStore)
            #expect(store !== guest.webView.configuration.websiteDataStore)
            if #available(macOS 14, *) {
                #expect(store.identifier == first)
                #expect(b.webView.configuration.websiteDataStore.identifier == second)
            }
        }
        if #available(macOS 14, *) {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            try await WKWebsiteDataStore.remove(forIdentifier: first)
            try await WKWebsiteDataStore.remove(forIdentifier: second)
        }
    }

    @Test
    func xunleiReloginUpdatesOnlyTheMatchingAccount() throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        func account(_ userID: String, _ token: String) -> CloudAccount {
            CloudAccount(id: "xunlei:" + userID, name: userID, cookies: [], provider: .xunlei,
                         xunleiCredential: XunleiCredential(userID: userID, accessToken: token,
                                                            deviceID: "device", captchaToken: nil))
        }
        try accounts.add(account("first", "old"))
        try accounts.add(account("second", "other"))
        try accounts.add(account("first", "new"))
        let restored = CloudAccounts(storage: storage)
        #expect(restored.accounts.count == 2)
        #expect(restored.accounts.first { $0.id == "xunlei:first" }?.xunleiCredential?.accessToken == "new")
        #expect(restored.accounts.first { $0.id == "xunlei:second" }?.xunleiCredential?.accessToken == "other")
    }

    @Test
    func xunleiRenewalSharesRequestAndPersistsVerifiedToken() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let session = UUID()
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                        captchaToken: "old", webSessionID: session)
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: []))
        var obtained = 0
        var verified = 0
        let renewal = XunleiRenewal(accounts: accounts, obtain: { id, previous in
            obtained += 1
            #expect(id == session && previous == original)
            try await Task.sleep(nanoseconds: 20_000_000)
            return XunleiCredential(userID: "u", accessToken: "access", deviceID: "device", captchaToken: "fresh")
        }, verify: { account in
            verified += 1
            #expect(account.xunleiCredential?.captchaToken == "fresh")
        })
        async let first = renewal.renew(accountID: "xunlei:u", expected: original)
        async let second = renewal.renew(accountID: "xunlei:u", expected: original)
        let results = try await [first, second]
        #expect(obtained == 1 && verified == 1)
        #expect(results.allSatisfy { $0.xunleiCredential?.captchaToken == "fresh" })
        #expect(accounts.selectedID == "other")
        let restored = CloudAccounts(storage: storage)
        #expect(restored.account(for: .xunlei)?.xunleiCredential?.captchaToken == "fresh")
        #expect(restored.account(for: .xunlei)?.xunleiCredential?.webSessionID == session)
    }

    @Test
    func xunleiAccessRenewalSharesAndPersistsWithoutChangingSelection() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let session = UUID()
        let original = XunleiCredential(userID: "u", accessToken: "old-access", deviceID: "device",
                                        captchaToken: "old", webSessionID: session)
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: []))
        var obtained = 0
        let renewal = XunleiRenewal(accounts: accounts, obtainAccess: { id, previous in
            obtained += 1
            #expect(id == session && previous == original)
            try await Task.sleep(nanoseconds: 20_000_000)
            return XunleiCredential(userID: "u", accessToken: "new-access", deviceID: "device",
                                    captchaToken: "fresh")
        }, verify: { _ in })
        async let first = renewal.renewAccess(accountID: "xunlei:u", expected: original)
        async let second = renewal.renewAccess(accountID: "xunlei:u", expected: original)
        let results = try await [first, second]
        #expect(obtained == 1)
        #expect(results.allSatisfy { $0.xunleiCredential?.accessToken == "new-access" })
        #expect(accounts.selectedID == "other")
        let restored = CloudAccounts(storage: storage)
        #expect(restored.account(for: .xunlei)?.xunleiCredential?.accessToken == "new-access")
        #expect(restored.account(for: .xunlei)?.xunleiCredential?.webSessionID == session)
    }

    @Test(arguments: ["identity", "device", "unchanged", "failed-verification"])
    func xunleiAccessRenewalRejectsUnsafeOrUnverifiedCredentials(_ kind: String) async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtainAccess: { _, _ in
            XunleiCredential(userID: kind == "identity" ? "other" : "u",
                             accessToken: kind == "unchanged" ? "access" : "new-access",
                             deviceID: kind == "device" ? "other-device" : "device", captchaToken: "fresh")
        }, verify: { _ in
            if kind == "failed-verification" { throw CloudError.invalidResponse }
        })
        await #expect(throws: (any Error).self) {
            try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        }
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func xunleiAccessRenewalDoesNotOverwriteNewerLogin() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var started = false
        let renewal = XunleiRenewal(accounts: accounts, obtainAccess: { _, _ in
            started = true
            try await Task.sleep(nanoseconds: 50_000_000)
            return XunleiCredential(userID: "u", accessToken: "stale", deviceID: "device",
                                    captchaToken: "old")
        }, verify: { _ in })
        let task = Task { try await renewal.renewAccess(accountID: "xunlei:u", expected: original) }
        while !started { await Task.yield() }
        let newer = XunleiCredential(userID: "u", accessToken: "newer", deviceID: "device",
                                     captchaToken: "fresh", webSessionID: original.webSessionID)
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: newer))
        #expect(try await task.value.xunleiCredential == newer)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == newer)
    }

    @Test
    func xunleiAccessAndVerificationRenewalsAreSerialized() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var started = false
        var accessCount = 0
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            started = true
            try await Task.sleep(nanoseconds: 50_000_000)
            return XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                    captchaToken: "fresh")
        }, obtainAccess: { _, previous in
            accessCount += 1
            #expect(previous.captchaToken == "fresh")
            return XunleiCredential(userID: "u", accessToken: "new", deviceID: "device",
                                    captchaToken: "fresh")
        }, verify: { _ in })
        let verification = Task { try await renewal.renew(accountID: "xunlei:u", expected: original) }
        while !started { await Task.yield() }
        let access = Task { try await renewal.renewAccess(accountID: "xunlei:u", expected: original) }
        _ = try await verification.value
        #expect(try await access.value.xunleiCredential?.accessToken == "new")
        #expect(accessCount == 1)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential?.captchaToken == "fresh")
    }

    @Test
    func xunleiDirectRefreshRotatesOnceAndPersistsBeforeVerification() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "captcha", webSessionID: UUID(), refreshToken: "refresh-old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var calls = 0
        let renewal = XunleiRenewal(accounts: accounts, refresh: { pending in
            calls += 1
            #expect(pending.refreshPending == true)
            #expect(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential?.refreshPending == true)
            try await Task.sleep(nanoseconds: 20_000_000)
            return XunleiRefreshResult(accessToken: "new", refreshToken: "refresh-new")
        }, verify: { _ in
            let saved = CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential
            #expect(saved?.refreshToken == "refresh-new")
            #expect(saved?.refreshPending != true)
        })
        async let first = renewal.renewAccess(accountID: "xunlei:u", expected: original)
        async let second = renewal.renewAccess(accountID: "xunlei:u", expected: original)
        let results = try await [first, second]
        #expect(calls == 1)
        #expect(results.allSatisfy { $0.xunleiCredential?.refreshToken == "refresh-new" })
        #expect(accounts.account(for: .xunlei)?.xunleiCredential?.webSessionStale == true)
    }

    @Test
    func xunleiUncertainRefreshIsNotRepeatedAfterRestart() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: nil, refreshToken: "refresh-old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var calls = 0
        let renewal = XunleiRenewal(accounts: accounts, refresh: { _ in
            calls += 1
            throw URLError(.timedOut)
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        }
        let restored = CloudAccounts(storage: storage)
        let pending = try #require(restored.account(for: .xunlei)?.xunleiCredential)
        #expect(pending.refreshPending == true)
        let afterRestart = XunleiRenewal(accounts: restored, refresh: { _ in
            calls += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        do {
            _ = try await afterRestart.renewAccess(accountID: "xunlei:u", expected: pending)
            Issue.record("结果不确定时不能重复使用刷新令牌")
        } catch {
            #expect(error.localizedDescription.contains("结果不确定"))
        }
        #expect(calls == 1)
    }

    @Test
    func xunleiRefreshWithoutRotatedTokenDoesNotReuseOldToken() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: nil, refreshToken: "refresh-old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, refresh: { _ in
            XunleiRefreshResult(accessToken: "new", refreshToken: nil)
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        }
        let saved = try #require(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential)
        #expect(saved.accessToken == "new")
        #expect(saved.refreshToken == nil)
        #expect(saved.refreshPending != true)
        #expect(saved.webSessionStale == true)
    }

    @Test
    func xunleiRefreshStorageFailurePreventsNetworkRequest() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: nil, refreshToken: "refresh-old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        storage.writeFails = true
        var calls = 0
        let renewal = XunleiRenewal(accounts: accounts, refresh: { _ in
            calls += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        }
        #expect(calls == 0)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func xunleiRefreshPreservesRotatedTokenWhenVerificationFails() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: nil, refreshToken: "refresh-old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, refresh: { _ in
            XunleiRefreshResult(accessToken: "new", refreshToken: "refresh-new")
        }, verify: { _ in throw CloudError.invalidResponse })
        await #expect(throws: (any Error).self) {
            try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        }
        #expect(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential?.refreshToken == "refresh-new")
    }

    @Test(arguments: [false, true])
    func xunleiVerificationPersistsWebCredentialsOrKeepsNewerAppCredentials(stale: Bool) async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh",
                                        webSessionStale: stale)
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var opened = 0
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            opened += 1
            #expect(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential?.refreshPending == true)
            try await Task.sleep(nanoseconds: 20_000_000)
            return XunleiCredential(userID: "u", accessToken: "web-access", deviceID: "device",
                                    captchaToken: "fresh", refreshToken: "web-refresh")
        }, verify: { account in
            let saved = CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential
            #expect(saved == account.xunleiCredential)
            #expect(saved?.accessToken == (stale ? "old" : "web-access"))
            #expect(saved?.refreshToken == (stale ? "refresh" : "web-refresh"))
        })
        async let first = renewal.renew(accountID: "xunlei:u", expected: original)
        async let second = renewal.renew(accountID: "xunlei:u", expected: original)
        let results = try await [first, second]
        #expect(opened == 1)
        #expect(results.allSatisfy { $0.xunleiCredential?.captchaToken == "fresh" })
        #expect(accounts.account(for: .xunlei)?.xunleiCredential?.refreshPending != true)
    }

    @Test
    func xunleiUncertainWebVerificationDoesNotReuseRefreshToken() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            throw URLError(.timedOut)
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        let restored = CloudAccounts(storage: storage)
        let pending = try #require(restored.account(for: .xunlei)?.xunleiCredential)
        #expect(pending.refreshPending == true)
        var refreshCalls = 0
        let afterRestart = XunleiRenewal(accounts: restored, refresh: { _ in
            refreshCalls += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await afterRestart.renewAccess(accountID: "xunlei:u", expected: pending)
        }
        #expect(refreshCalls == 0)
    }

    @Test
    func xunleiWebRotationSurvivesVerificationFailure() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            XunleiCredential(userID: "u", accessToken: "new", deviceID: "device",
                             captchaToken: "fresh", refreshToken: "rotated")
        }, verify: { _ in throw CloudError.invalidResponse })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        let saved = try #require(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential)
        #expect(saved.accessToken == "new")
        #expect(saved.refreshToken == "rotated")
        #expect(saved.refreshPending != true)
    }

    @Test(arguments: ["identity", "device", "missing-refresh"])
    func xunleiWebVerificationRejectsUncertainCredentials(_ kind: String) async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            XunleiCredential(userID: kind == "identity" ? "other" : "u", accessToken: "new",
                             deviceID: kind == "device" ? "other" : "device", captchaToken: "fresh",
                             refreshToken: kind == "missing-refresh" ? nil : "rotated")
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        let saved = try #require(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential)
        #expect(saved.accessToken == "old")
        #expect(saved.refreshPending == true)
    }

    @Test
    func xunleiWebVerificationDoesNotOpenWhenPendingStateCannotBeSaved() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        storage.writeFails = true
        var opened = false
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            opened = true
            throw CloudError.invalidResponse
        }, verify: { _ in })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        #expect(!opened)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func xunleiAccessRefreshAllowsSubsequentVerificationRenewal() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                             captchaToken: "fresh", refreshToken: "refresh")
        }, refresh: { _ in
            XunleiRefreshResult(accessToken: "new", refreshToken: "rotated")
        }, verify: { account in
            if account.xunleiCredential?.captchaToken != "fresh" {
                throw XunleiVerificationError(code: "captcha_invalid", message: "验证无效")
            }
        })
        let updated = try await renewal.renewAccess(accountID: "xunlei:u", expected: original)
        #expect(updated.xunleiCredential?.accessToken == "new")
        #expect(updated.xunleiCredential?.refreshToken == "rotated")
        let refreshed = try await renewal.renew(accountID: "xunlei:u", expected: try #require(updated.xunleiCredential))
        #expect(refreshed.xunleiCredential?.accessToken == "new")
        #expect(refreshed.xunleiCredential?.refreshToken == "rotated")
        #expect(refreshed.xunleiCredential?.captchaToken == "fresh")
    }

    @Test
    func xunleiDirectRefreshDoesNotOverwriteConcurrentRelogin() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "old", deviceID: "device",
                                        captchaToken: nil, webSessionID: UUID(), refreshToken: "old-refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var started = false
        let renewal = XunleiRenewal(accounts: accounts, refresh: { _ in
            started = true
            try await Task.sleep(nanoseconds: 50_000_000)
            return XunleiRefreshResult(accessToken: "stale", refreshToken: "stale-refresh")
        }, verify: { _ in })
        let task = Task { try await renewal.renewAccess(accountID: "xunlei:u", expected: original) }
        while !started { await Task.yield() }
        let newer = XunleiCredential(userID: "u", accessToken: "newer", deviceID: "new-device",
                                     captchaToken: nil, webSessionID: UUID(), refreshToken: "newer-refresh")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: newer))
        #expect(try await task.value.xunleiCredential == newer)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == newer)
    }

    @Test(arguments: ["identity", "device", "access", "unchanged"])
    func xunleiRenewalRejectsUnsafeCredentialChanges(_ kind: String) async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var verified = false
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            XunleiCredential(userID: kind == "identity" ? "other" : "u",
                             accessToken: kind == "access" ? "changed" : "access",
                             deviceID: kind == "device" ? "changed" : "device",
                             captchaToken: kind == "unchanged" ? "old" : "fresh")
        }, verify: { _ in verified = true })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        #expect(!verified)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func xunleiRenewalDoesNotOverwriteNewerLogin() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var started = false
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            started = true
            try await Task.sleep(nanoseconds: 50_000_000)
            return XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                    captchaToken: "stale")
        }, verify: { _ in })
        let task = Task { try await renewal.renew(accountID: "xunlei:u", expected: original) }
        while !started { await Task.yield() }
        let newer = XunleiCredential(userID: "u", accessToken: "new-access", deviceID: "device",
                                     captchaToken: "newer", webSessionID: original.webSessionID)
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: newer))
        let result = try await task.value
        #expect(result.xunleiCredential == newer)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == newer)
    }

    @Test
    func xunleiRenewalDoesNotSaveFailedVerification() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device",
                                        captchaToken: "old", webSessionID: UUID())
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            XunleiCredential(userID: "u", accessToken: "access", deviceID: "device", captchaToken: "fresh")
        }, verify: { _ in throw CloudError.requestFailed("验证失败") })
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "xunlei:u", expected: original)
        }
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func legacyXunleiAccountNeedsNewWebLoginForRenewal() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = XunleiCredential(userID: "u", accessToken: "access", deviceID: "device", captchaToken: "old")
        try accounts.add(CloudAccount(id: "xunlei:u", name: "Xunlei", cookies: [],
                                      provider: .xunlei, xunleiCredential: original))
        var obtained = false
        let renewal = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            obtained = true
            throw CloudError.invalidResponse
        }, verify: { _ in })
        do {
            _ = try await renewal.renew(accountID: "xunlei:u", expected: original)
            Issue.record("旧账号没有保存网页会话，应提示重新登录")
        } catch {
            #expect(error.localizedDescription.contains("重新登录原账号"))
        }
        #expect(!obtained)
        #expect(accounts.account(for: .xunlei)?.xunleiCredential == original)
    }

    @Test
    func aliyunRenewalIsSharedAndPreservesSelectedAccount() async throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let sessionID = UUID()
        let login = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "old",
                                      defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        var credential = try AliyunCredential.verified(login, previous: nil)
        credential.webSessionID = sessionID
        try accounts.add(CloudAccount(id: "aliyun:u", name: "Ali", cookies: [],
                                      provider: .aliyun, aliyunCredential: credential))
        try accounts.add(CloudAccount(id: "other", name: "Other", cookies: []))
        var calls = 0
        let renewal = AliyunRenewal(accounts: accounts) { id, token, _ in
            calls += 1
            #expect(id == sessionID && token == "old")
            try await Task.sleep(nanoseconds: 20_000_000)
            return AliyunLoginResult(userID: "u", name: "Ali", accessToken: "new",
                                    defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        }
        async let first = renewal.renew(accountID: "aliyun:u", previousToken: "old")
        async let second = renewal.renew(accountID: "aliyun:u", previousToken: "old")
        let results = try await [first, second]
        #expect(calls == 1)
        #expect(results.allSatisfy { $0.aliyunCredential?.accessToken == "new" })
        #expect(accounts.selectedID == "other")
        let restored = CloudAccounts(storage: storage)
        #expect(restored.account(for: .aliyun)?.aliyunCredential?.webSessionID == sessionID)
        #expect(restored.account(for: .aliyun)?.aliyunCredential?.accessToken == "new")
        #expect(restored.account(for: .aliyun)?.aliyunCredential?.devicePrivateKey == credential.devicePrivateKey)
    }

    @Test
    func aliyunRenewalRejectsWrongIdentityAndPreservesExistingCredential() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let sessionID = UUID()
        let original = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "old",
                                         defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        var credential = try AliyunCredential.verified(original, previous: nil)
        credential.webSessionID = sessionID
        try accounts.add(CloudAccount(id: "aliyun:u", name: "Ali", cookies: [],
                                      provider: .aliyun, aliyunCredential: credential))
        let renewal = AliyunRenewal(accounts: accounts) { _, _, _ in
            AliyunLoginResult(userID: "other", name: "Other", accessToken: "wrong",
                              defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        }
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "aliyun:u", previousToken: "old")
        }
        #expect(accounts.account(for: .aliyun)?.aliyunCredential?.accessToken == "old")
    }

    @Test
    func aliyunRenewalFailureIsThrottledButManualCanRetry() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let login = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "old",
                                      defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        var credential = try AliyunCredential.verified(login, previous: nil)
        credential.webSessionID = UUID()
        try accounts.add(CloudAccount(id: "aliyun:u", name: "Ali", cookies: [],
                                      provider: .aliyun, aliyunCredential: credential))
        var calls = 0
        let renewal = AliyunRenewal(accounts: accounts) { _, _, _ in
            calls += 1
            throw CloudError.requestFailed("模拟续期失败")
        }
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "aliyun:u", previousToken: "old")
        }
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "aliyun:u", previousToken: "old")
        }
        #expect(calls == 1)
        await #expect(throws: (any Error).self) {
            try await renewal.renew(accountID: "aliyun:u", previousToken: "old", manual: true)
        }
        #expect(calls == 2)
    }

    @Test
    func aliyunRenewalDoesNotOverwriteNewerLogin() async throws {
        let accounts = CloudAccounts(storage: AccountMemoryStorage())
        let original = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "old",
                                         defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        var credential = try AliyunCredential.verified(original, previous: nil)
        credential.webSessionID = UUID()
        try accounts.add(CloudAccount(id: "aliyun:u", name: "Ali", cookies: [],
                                      provider: .aliyun, aliyunCredential: credential))
        var started = false
        let renewal = AliyunRenewal(accounts: accounts) { _, _, _ in
            started = true
            try await Task.sleep(nanoseconds: 50_000_000)
            return AliyunLoginResult(userID: "u", name: "Ali", accessToken: "stale-renewal",
                                     defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        }
        let task = Task { try await renewal.renew(accountID: "aliyun:u", previousToken: "old") }
        while !started { await Task.yield() }
        let newer = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "newer-login",
                                      defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        let updated = try AliyunCredential.verified(newer, previous: credential)
        try accounts.add(CloudAccount(id: "aliyun:u", name: "Ali", cookies: [],
                                      provider: .aliyun, aliyunCredential: updated))
        let result = try await task.value
        #expect(result.aliyunCredential?.accessToken == "newer-login")
        #expect(accounts.account(for: .aliyun)?.aliyunCredential?.accessToken == "newer-login")
    }

    @Test
    func aliyunCredentialPersistsAndReloginRetainsDevice() throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        try accounts.add(CloudAccount(id: "quark", name: "Quark", cookies: []))
        let login = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "first-token",
                                      defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        let original = try AliyunCredential.verified(login, previous: nil)
        try accounts.add(CloudAccount(id: "aliyun:u", name: login.name, cookies: [],
                                      provider: .aliyun, aliyunCredential: original))
        let restored = CloudAccounts(storage: storage)
        let previous = try #require(restored.account(for: .aliyun)?.aliyunCredential)
        let renewedLogin = AliyunLoginResult(userID: "u", name: "Ali", accessToken: "renewed-token",
                                             defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        let updated = try AliyunCredential.verified(renewedLogin, previous: previous)
        #expect(updated.deviceID == original.deviceID)
        #expect(updated.devicePrivateKey == original.devicePrivateKey)
        #expect(updated.accessToken == "renewed-token")
        #expect(restored.account(for: .quark)?.id == "quark")
        let wrongAccount = AliyunLoginResult(userID: "other", name: "Other", accessToken: "token",
                                              defaultDriveID: "drive", resourceDriveID: nil, domainID: nil)
        #expect(throws: (any Error).self) {
            try AliyunCredential.verified(wrongAccount, previous: previous)
        }
    }

    @Test
    func legacyAccountsRemainAvailableAfterAddingUC() throws {
        let storage = AccountMemoryStorage()
        storage.data = Data(#"{"accounts":[{"id":"old","name":"Old","cookies":[]}],"selectedID":"old"}"#.utf8)
        let accounts = CloudAccounts(storage: storage)
        #expect(accounts.selectedID == "old")
        #expect(accounts.accounts.first?.cloud == .quark)
        try accounts.add(CloudAccount(id: "uc:1", name: "UC", cookies: [], provider: .uc))
        let restored = CloudAccounts(storage: storage)
        #expect(restored.accounts.first(where: { $0.id == "old" })?.cloud == .quark)
        #expect(restored.accounts.first(where: { $0.id == "uc:1" })?.cloud == .uc)
    }

    @Test
    func accountsPersistAndCanBeSwitchedOrRemoved() throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        try accounts.add(CloudAccount(id: "one", name: "One", cookies: []))
        try accounts.add(CloudAccount(id: "two", name: "Two", cookies: []))
        let previousRevision = accounts.revision
        try accounts.add(CloudAccount(id: "one", name: "Updated", cookies: []))
        #expect(accounts.revision != previousRevision)
        #expect(accounts.accounts.count == 2)
        #expect(accounts.selectedID == "one")

        try accounts.select("two")
        let restored = CloudAccounts(storage: storage)
        #expect(restored.selectedID == "two")
        #expect(restored.accounts.first(where: { $0.id == "one" })?.name == "Updated")
        try restored.remove("two")
        #expect(restored.selectedID == "one")
        #expect(CloudAccounts(storage: storage).accounts.count == 1)
    }

    @Test
    func shareUsesLastSelectedAccountForEachProvider() throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        try accounts.add(CloudAccount(id: "q1", name: "Quark One", cookies: []))
        try accounts.add(CloudAccount(id: "q2", name: "Quark Two", cookies: []))
        try accounts.add(CloudAccount(id: "uc:1", name: "UC One", cookies: [], provider: .uc))
        try accounts.select("q1")
        try accounts.select("uc:1")

        let quark = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        let uc = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        #expect(accounts.account(for: quark.cloud)?.id == "q1")
        #expect(accounts.account(for: uc.cloud)?.id == "uc:1")
        #expect(accounts.selectedID == "uc:1")

        let restored = CloudAccounts(storage: storage)
        #expect(restored.account(for: .quark)?.id == "q1")
        #expect(restored.account(for: .uc)?.id == "uc:1")
        try restored.remove("q1")
        #expect(restored.account(for: .quark)?.id == "q2")
        try restored.remove("q2")
        #expect(restored.account(for: .quark) == nil)
        #expect(CloudAccounts(storage: storage).account(for: .uc)?.id == "uc:1")
    }

    @Test
    func existingAccountStateSelectsAnAccountForEachProvider() throws {
        let storage = AccountMemoryStorage()
        storage.data = Data(#"""
        {"accounts":[{"id":"q1","name":"One","cookies":[]},{"id":"q2","name":"Two","cookies":[]},
                     {"id":"uc:1","name":"UC","cookies":[],"provider":"uc"}],"selectedID":"q2"}
        """#.utf8)
        let accounts = CloudAccounts(storage: storage)
        #expect(accounts.account(for: .quark)?.id == "q2")
        #expect(accounts.account(for: .uc)?.id == "uc:1")
    }

    @Test
    func storageErrorsDoNotOverwriteAccounts() throws {
        let storage = AccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        try accounts.add(CloudAccount(id: "one", name: "One", cookies: []))
        storage.writeFails = true
        #expect(throws: CloudError.self) {
            try accounts.remove("one")
        }
        #expect(accounts.accounts.map(\.id) == ["one"])
        #expect(accounts.account(for: .quark)?.id == "one")
        storage.writeFails = false
        storage.readFails = true
        let broken = CloudAccounts(storage: storage)
        #expect(broken.error != nil)
        storage.readFails = false
        #expect(throws: CloudError.self) {
            try broken.add(CloudAccount(id: "two", name: "Two", cookies: []))
        }
        #expect(CloudAccounts(storage: storage).accounts.map(\.id) == ["one"])
    }
}
