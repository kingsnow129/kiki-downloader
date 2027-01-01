import Combine
import Foundation
import Security

struct CloudCookie: Codable {
    let name: String
    let value: String
    let domain: String
    let path: String
    let expires: Date?
    let secure: Bool
    let httpOnly: Bool

    init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain
        path = cookie.path
        expires = cookie.expiresDate
        secure = cookie.isSecure
        httpOnly = cookie.isHTTPOnly
    }
}

struct AliyunCredential: Codable {
    let userID: String
    let accessToken: String
    let defaultDriveID: String
    let resourceDriveID: String?
    let domainID: String?
    let deviceID: String
    let devicePrivateKey: Data
    var webSessionID: UUID? = nil

    static func verified(_ login: AliyunLoginResult, previous: AliyunCredential?) throws -> AliyunCredential {
        let deviceID: String
        let privateKey: Data
        if let previous {
            guard previous.userID == login.userID, !previous.deviceID.isEmpty else {
                throw CloudError.requestFailed("已保存的阿里云盘设备凭证与账号不匹配。")
            }
            _ = try AliyunDeviceSignature.sign(privateKey: previous.devicePrivateKey,
                                               deviceID: previous.deviceID, userID: previous.userID)
            deviceID = previous.deviceID
            privateKey = previous.devicePrivateKey
        } else {
            deviceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            privateKey = try AliyunDeviceSignature.generatePrivateKey()
        }
        return AliyunCredential(userID: login.userID, accessToken: login.accessToken,
                                defaultDriveID: login.defaultDriveID, resourceDriveID: login.resourceDriveID,
                                domainID: login.domainID, deviceID: deviceID, devicePrivateKey: privateKey,
                                webSessionID: previous?.webSessionID)
    }
}

struct XunleiCredential: Codable, Equatable {
    let userID: String
    let accessToken: String
    let deviceID: String
    let captchaToken: String?
    var webSessionID: UUID? = nil
    var refreshToken: String? = nil
    var refreshPending: Bool? = nil
    var webSessionStale: Bool? = nil
}

struct PikPakCredential: Codable, Equatable {
    let userID: String
    let accessToken: String
    let deviceID: String
    let captchaToken: String?
    var refreshToken: String? = nil
    var refreshPending: Bool? = nil
}

struct CloudAccount: Codable, Identifiable {
    let id: String
    let name: String
    var cookies: [CloudCookie]
    var provider: CloudProvider? = nil
    var aliyunCredential: AliyunCredential? = nil
    var xunleiCredential: XunleiCredential? = nil
    var baiduWebSessionID: UUID? = nil
    var mobileUserID: String? = nil
    var pikPakCredential: PikPakCredential? = nil
    var tianyiUserID: String? = nil
    var tianyiSessionID: UUID? = nil
    var pan115UserID: String? = nil
    var cloud: CloudProvider { provider ?? .quark }
}

enum CloudLoginMethod {
    case qr, web(CloudProvider)
    case baiduPage(URL, UUID?)
    case pan115Cookie
}

private struct CloudAccountState: Codable {
    var accounts: [CloudAccount] = []
    var selectedID: String?
    var selectedByProvider: [String: String]?
}

protocol CloudAccountStorage {
    func read() throws -> Data?
    func write(_ data: Data) throws
}

struct CloudKeychainStorage: CloudAccountStorage {
    private let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "local.kiki.downloader.quark",
        kSecAttrAccount as String: "accounts"
    ]

    func read() throws -> Data? {
        var attributes = query
        attributes[kSecReturnData as String] = true
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CloudError.keychain(status) }
        guard let data = result as? Data else { throw CloudError.invalidKeychainData }
        return data
    }

    func write(_ data: Data) throws {
        let updates = [kSecValueData as String: data]
        let status = SecItemUpdate(query as CFDictionary, updates as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let addStatus = SecItemAdd(attributes as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw CloudError.keychain(addStatus) }
        } else if status != errSecSuccess {
            throw CloudError.keychain(status)
        }
    }
}

enum CloudError: LocalizedError {
    case invalidResponse
    case requestFailed(String)
    case expired
    case invalidKeychainData
    case keychain(OSStatus)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "网盘返回的数据不完整，请稍后重试。"
        case .requestFailed(let message): return message
        case .expired: return "登录二维码已过期，请重新生成。"
        case .invalidKeychainData: return "无法读取网盘账号的钥匙串数据。"
        case .keychain(let status):
            return "网盘账号钥匙串操作失败：\(SecCopyErrorMessageString(status, nil) as String? ?? "\(status)")"
        }
    }
}

@MainActor
final class CloudAccounts: ObservableObject {
    @Published private(set) var accounts: [CloudAccount] = []
    @Published private(set) var selectedID: String?
    @Published var error: String?
    @Published var showingLogin = false
    @Published var loginMethod: CloudLoginMethod = .qr
    @Published private(set) var revision = UUID()
    private var selectedByProvider: [String: String] = [:]
    private let storage: CloudAccountStorage
    private var storageAvailable = true

    init(storage: CloudAccountStorage = CloudKeychainStorage()) {
        self.storage = storage
        do {
            if let data = try storage.read() {
                let state = try JSONDecoder().decode(CloudAccountState.self, from: data)
                guard state.selectedID == nil || state.accounts.contains(where: { $0.id == state.selectedID }) else {
                    throw CloudError.invalidKeychainData
                }
                let selections = state.selectedByProvider ?? [:]
                guard selections.allSatisfy({ provider, id in
                    state.accounts.contains { $0.id == id && $0.cloud.rawValue == provider }
                }) else {
                    throw CloudError.invalidKeychainData
                }
                accounts = state.accounts
                selectedID = state.selectedID
                selectedByProvider = selections
                for account in state.accounts where selectedByProvider[account.cloud.rawValue] == nil {
                    selectedByProvider[account.cloud.rawValue] = account.id
                }
                if let account = state.accounts.first(where: { $0.id == state.selectedID }) {
                    selectedByProvider[account.cloud.rawValue] = account.id
                }
            }
        } catch {
            storageAvailable = false
            self.error = "无法加载网盘账号：\(error.localizedDescription)"
        }
    }

    func account(for provider: CloudProvider) -> CloudAccount? {
        guard let id = selectedByProvider[provider.rawValue] else { return nil }
        return accounts.first { $0.id == id && $0.cloud == provider }
    }

    func add(_ account: CloudAccount) throws {
        guard !accounts.contains(where: { $0.id == account.id && $0.cloud != account.cloud }) else {
            throw CloudError.requestFailed("网盘账号标识冲突，未覆盖现有账号。")
        }
        let oldSession = accounts.first(where: { $0.id == account.id })?.aliyunCredential?.webSessionID
        if let oldSession, oldSession != account.aliyunCredential?.webSessionID {
            CloudWebSessions.scheduleRemoval(oldSession, provider: .aliyun)
        }
        let oldXunleiSession = accounts.first(where: { $0.id == account.id })?.xunleiCredential?.webSessionID
        if let oldXunleiSession, oldXunleiSession != account.xunleiCredential?.webSessionID {
            CloudWebSessions.scheduleRemoval(oldXunleiSession, provider: .xunlei)
        }
        var updated = accounts.filter { $0.id != account.id }
        updated.append(account)
        var selections = selectedByProvider
        selections[account.cloud.rawValue] = account.id
        try save(updated, selectedID: account.id, selectedByProvider: selections)
        if let oldSession, oldSession != account.aliyunCredential?.webSessionID {
            CloudWebSessions.cleanupLater(oldSession, accounts: self, provider: .aliyun)
        }
        if let oldXunleiSession, oldXunleiSession != account.xunleiCredential?.webSessionID {
            CloudWebSessions.cleanupLater(oldXunleiSession, accounts: self, provider: .xunlei)
        }
    }

    func updateXunleiCredential(_ credential: XunleiCredential, accountID: String,
                                expected: XunleiCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential,
              previous.userID == credential.userID, accountID == "xunlei:" + credential.userID else {
            throw CloudError.requestFailed("迅雷续期账号已变更，未保存新验证信息。")
        }

        if previous != expected { return accounts[index] }
        guard credential.webSessionID == previous.webSessionID,
              credential.deviceID == previous.deviceID, credential.accessToken == previous.accessToken else {
            throw CloudError.requestFailed("迅雷网页账号或设备已变更，请重新登录原账号。")
        }
        var updated = accounts
        updated[index].xunleiCredential = credential
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func updateTianyiCookies(_ cookies: [CloudCookie], accountID: String,
                             userID: String, sessionID: UUID) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .tianyi }),
              accounts[index].tianyiUserID == userID, accounts[index].tianyiSessionID == sessionID else {
            throw CloudError.requestFailed("天翼云盘账号已变更，未保存会话信息。")
        }
        var updated = accounts
        updated[index].cookies = cookies
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func updateXunleiAccessCredential(_ credential: XunleiCredential, accountID: String,
                                      expected: XunleiCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential,
              previous.userID == credential.userID, accountID == "xunlei:" + credential.userID else {
            throw CloudError.requestFailed("迅雷续期账号已变更，未保存新登录信息。")
        }
        if previous != expected { return accounts[index] }
        guard credential.webSessionID == previous.webSessionID, credential.deviceID == previous.deviceID,
              !credential.accessToken.isEmpty, credential.accessToken != previous.accessToken else {
            throw CloudError.requestFailed("迅雷网页账号或设备已变更，或未提供新登录信息。")
        }
        var updated = accounts
        updated[index].xunleiCredential = credential
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func beginXunleiRefresh(accountID: String, expected: XunleiCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential, previous == expected,
              accountID == "xunlei:" + previous.userID, previous.refreshToken?.isEmpty == false,
              previous.refreshPending != true else {
            throw CloudError.requestFailed("迅雷账号或刷新状态已变更，未发送续期请求。")
        }

        var pending = previous
        pending.refreshPending = true
        pending.webSessionStale = true
        var updated = accounts
        updated[index].xunleiCredential = pending
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func beginPikPakRefresh(accountID: String, expected: PikPakCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .pikpak }),
              let previous = accounts[index].pikPakCredential, previous == expected,
              previous.refreshToken?.isEmpty == false, previous.refreshPending != true else {
            throw CloudError.requestFailed("PikPak 账号或续期状态已变更，未发送续期请求。")
        }
        var pending = previous
        pending.refreshPending = true
        var updated = accounts
        updated[index].pikPakCredential = pending
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func finishPikPakRefresh(accountID: String, expected: PikPakCredential,
                             accessToken: String, refreshToken: String?) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .pikpak }),
              let previous = accounts[index].pikPakCredential, previous.userID == expected.userID else {
            throw CloudError.requestFailed("PikPak 原账号不可用，未保存续期结果。")
        }
        if previous != expected { return accounts[index] }
        guard previous.refreshPending == true, !accessToken.isEmpty else {
            throw CloudError.requestFailed("PikPak 续期结果不完整，未保存新登录信息。")
        }
        let fresh = PikPakCredential(userID: previous.userID, accessToken: accessToken,
                                     deviceID: previous.deviceID, captchaToken: previous.captchaToken,
                                     refreshToken: refreshToken)
        var updated = accounts
        updated[index].pikPakCredential = fresh
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func beginXunleiWebVerification(accountID: String, expected: XunleiCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential, previous == expected,
              accountID == "xunlei:" + previous.userID, previous.refreshToken?.isEmpty == false,
              previous.refreshPending != true else {
            throw CloudError.requestFailed("迅雷账号或刷新状态已变更，未打开网页会话。")
        }
        var pending = previous
        pending.refreshPending = true
        var updated = accounts
        updated[index].xunleiCredential = pending
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func finishXunleiWebVerification(accountID: String, expected: XunleiCredential,
                                     observed: XunleiCredential) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential,
              previous.userID == expected.userID, accountID == "xunlei:" + expected.userID else {
            throw CloudError.requestFailed("迅雷原账号不可用，未保存网页验证信息。")
        }
        if previous != expected { return accounts[index] }
        guard previous.refreshPending == true, observed.userID == previous.userID,
              observed.deviceID == previous.deviceID, observed.webSessionID == previous.webSessionID,
              let captcha = observed.captchaToken, !captcha.isEmpty, captcha != previous.captchaToken else {
            throw CloudError.requestFailed("迅雷网页账号或验证信息已变更，请重新登录原账号。")
        }
        let useWebCredentials = previous.webSessionStale != true
        guard !useWebCredentials || observed.refreshToken?.isEmpty == false else {
            throw CloudError.requestFailed("网页未提供完整的迅雷续期凭证，请重新登录原账号。")
        }
        let fresh = XunleiCredential(userID: previous.userID,
                                     accessToken: useWebCredentials ? observed.accessToken : previous.accessToken,
                                     deviceID: previous.deviceID, captchaToken: captcha,
                                     webSessionID: previous.webSessionID,
                                     refreshToken: useWebCredentials ? observed.refreshToken : previous.refreshToken,
                                     refreshPending: nil, webSessionStale: previous.webSessionStale)
        var updated = accounts
        updated[index].xunleiCredential = fresh
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func finishXunleiRefresh(accountID: String, expected: XunleiCredential,
                             accessToken: String, refreshToken: String?) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .xunlei }),
              let previous = accounts[index].xunleiCredential,
              previous.userID == expected.userID, accountID == "xunlei:" + expected.userID else {
            throw CloudError.requestFailed("迅雷原账号不可用，未保存续期结果。")
        }
        if previous != expected { return accounts[index] }
        guard previous.refreshPending == true, !accessToken.isEmpty else {
            throw CloudError.requestFailed("迅雷续期结果不完整，未保存新登录信息。")
        }
        let fresh = XunleiCredential(userID: previous.userID, accessToken: accessToken, deviceID: previous.deviceID,
                                     captchaToken: previous.captchaToken, webSessionID: previous.webSessionID,
                                     refreshToken: refreshToken, refreshPending: nil, webSessionStale: true)
        var updated = accounts
        updated[index].xunleiCredential = fresh
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func updateAliyunCredential(_ login: AliyunLoginResult, accountID: String,
                                expectedToken: String, sessionID: UUID) throws -> CloudAccount {
        guard let index = accounts.firstIndex(where: { $0.id == accountID && $0.cloud == .aliyun }),
              let previous = accounts[index].aliyunCredential,
              previous.userID == login.userID, previous.webSessionID == sessionID,
              (previous.resourceDriveID ?? previous.defaultDriveID) == (login.resourceDriveID ?? login.defaultDriveID) else {
            throw CloudError.requestFailed("阿里续期账号已变更，未保存新凭证。")
        }
        if previous.accessToken != expectedToken { return accounts[index] }
        let credential = try AliyunCredential.verified(login, previous: previous)
        var updated = accounts
        updated[index] = CloudAccount(id: accountID, name: login.name, cookies: [],
                                      provider: .aliyun, aliyunCredential: credential)
        try save(updated, selectedID: selectedID, selectedByProvider: selectedByProvider, changeRevision: false)
        return updated[index]
    }

    func select(_ id: String) throws {
        guard let account = accounts.first(where: { $0.id == id }) else { throw CloudError.invalidResponse }
        var selections = selectedByProvider
        selections[account.cloud.rawValue] = id
        try save(accounts, selectedID: id, selectedByProvider: selections)
    }

    func remove(_ id: String) throws {
        let baiduSession = accounts.first(where: { $0.id == id && $0.cloud == .baidu })?.baiduWebSessionID
        if let baiduSession { CloudWebSessions.scheduleRemoval(baiduSession, provider: .baidu) }
        let oldSession = accounts.first(where: { $0.id == id })?.aliyunCredential?.webSessionID
        if let oldSession { CloudWebSessions.scheduleRemoval(oldSession, provider: .aliyun) }
        let oldXunleiSession = accounts.first(where: { $0.id == id })?.xunleiCredential?.webSessionID
        if let oldXunleiSession { CloudWebSessions.scheduleRemoval(oldXunleiSession, provider: .xunlei) }
        let updated = accounts.filter { $0.id != id }
        var selections = selectedByProvider
        if let removed = accounts.first(where: { $0.id == id }),
           selections[removed.cloud.rawValue] == id {
            selections[removed.cloud.rawValue] = updated.first { $0.cloud == removed.cloud }?.id
        }
        let nextID = selectedID == id ? updated.first?.id : selectedID
        if let next = updated.first(where: { $0.id == nextID }) {
            selections[next.cloud.rawValue] = next.id
        }
        try save(updated, selectedID: nextID, selectedByProvider: selections)
        if let baiduSession { CloudWebSessions.cleanupLater(baiduSession, accounts: self, provider: .baidu) }
        if let oldSession { CloudWebSessions.cleanupLater(oldSession, accounts: self, provider: .aliyun) }
        if let oldXunleiSession { CloudWebSessions.cleanupLater(oldXunleiSession, accounts: self, provider: .xunlei) }
    }

    private func save(_ accounts: [CloudAccount], selectedID: String?,
                      selectedByProvider: [String: String], changeRevision: Bool = true) throws {
        guard storageAvailable else {
            throw CloudError.requestFailed("账号存储不可用，请先解决钥匙串错误并重新启动应用。")
        }
        let data = try JSONEncoder().encode(CloudAccountState(
            accounts: accounts, selectedID: selectedID, selectedByProvider: selectedByProvider
        ))
        try storage.write(data)
        self.accounts = accounts
        self.selectedID = selectedID
        self.selectedByProvider = selectedByProvider
        if changeRevision { revision = UUID() }
        error = nil
    }
}
