import Foundation

enum CloudProvider: String, Codable, CaseIterable {
    case quark, uc, aliyun, xunlei, baidu, mobile, pikpak, tianyi, pan115

    var definition: any CloudProviderDefinition {
        switch self {
        case .quark: return QuarkProvider()
        case .uc: return UCProvider()
        case .aliyun: return AliyunProvider()
        case .xunlei: return XunleiProvider()
        case .baidu: return BaiduProvider()
        case .mobile: return MobileProvider()
        case .pikpak: return PikPakProvider()
        case .tianyi: return TianyiProvider()
        case .pan115: return Pan115Provider()
        }
    }

    var title: String { definition.title }
    var domain: String { definition.domain }
    var webHost: String { definition.webHost }
    var apiHost: String { definition.apiHost }
    var product: String { definition.product }
    var userAgent: String { definition.userAgent }
    var referer: String { self == .tianyi ? "https://cloud.189.cn/web/" : "https://\(webHost)/" }
    var origin: String { "https://\(webHost)" }
}

protocol CloudProviderDefinition {
    var kind: CloudProvider { get }
    var title: String { get }
    var domain: String { get }
    var webHost: String { get }
    var apiHost: String { get }
    var product: String { get }
    var userAgent: String { get }

    func shareID(from url: URL) -> String?
    func shareURL(id: String) -> String
    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService
    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity
    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount
}

enum CloudProviders {
    static func driveListing(account: CloudAccount) throws -> any CloudDriveListing {
        if account.cloud == .baidu { return try BaiduDriveClient(account: account) }
        return try service(account: account)
    }

    static func service(account: CloudAccount,
                        configuration: URLSessionConfiguration = NetworkProxy.configuration()) throws -> any CloudDriveService {
        try account.cloud.definition.makeService(account: account, configuration: configuration)
    }

    static func shareService(provider: CloudProvider, account: CloudAccount?,
                             configuration: URLSessionConfiguration = NetworkProxy.configuration()) throws -> any CloudShareService {
        if let account {
            guard account.cloud == provider else {
                throw CloudError.requestFailed("分享链接与网盘账号不匹配。")
            }
            if provider == .baidu {
                guard let id = account.baiduWebSessionID else { throw CloudError.requestFailed("请重新添加百度网盘账号。") }
                return BaiduShareClient(sessionID: id)
            }
            return try service(account: account, configuration: configuration)
        }
        switch provider {
        case .quark, .uc:
            guard let definition = provider.definition as? any CommonCloudProviderDefinition else {
                throw CloudError.invalidResponse
            }
            return try CommonCloudDriveService(guest: definition, configuration: configuration)
        case .aliyun:
            return AliyunShareClient(configuration: configuration)
        case .xunlei:
            return XunleiDriveService(guest: configuration)
        case .baidu:
            return BaiduShareClient(sessionID: nil)
        case .mobile:
            return try MobileDriveService(guest: configuration)
        case .pikpak:
            return PikPakDriveService(guest: configuration)
        case .tianyi:
            return try TianyiDriveService(guest: configuration)
        case .pan115:
            return try Pan115DriveService(guest: configuration)
        }
    }

    static func parseShare(_ url: URL) -> (CloudProvider, String)? {
        for provider in CloudProvider.allCases {
            if let id = provider.definition.shareID(from: url) { return (provider, id) }
        }
        return nil
    }
}

struct BaiduProvider: CloudProviderDefinition {
    static let home = "https://pan.baidu.com/disk/main"
    let kind = CloudProvider.baidu
    let title = "百度网盘"
    let domain = "baidu.com"
    let webHost = "pan.baidu.com"
    let apiHost = "pan.baidu.com"
    let product = "baidu"
    let userAgent = ""
    static let webOnly = CloudError.requestFailed("百度网盘暂不支持下载或转存，请使用百度官方客户端。")

    func shareID(from url: URL) -> String? {
        guard let host = url.host?.lowercased(), [webHost, "yun.baidu.com"].contains(host) else { return nil }
        let id: String
        if url.path == "/share/init" {
            let values = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "surl" }
            guard values?.count == 1, let value = values?.first?.value else { return nil }
            id = "1" + value
        } else {
            guard url.path.hasPrefix("/s/") else { return nil }
            id = String(url.path.dropFirst(3))
        }
        guard (2...128).contains(id.utf8.count), id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return id
    }

    func shareURL(id: String) -> String { "https://\(webHost)/s/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        throw Self.webOnly
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await BaiduDriveClient(account: account).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        throw Self.webOnly
    }
}

protocol CommonCloudProviderDefinition: CloudProviderDefinition {
    var shareListPath: String { get }
    var shareListUsesPost: Bool { get }
    var downloadQuery: [String: String] { get }
    var csrfCookieName: String? { get }
}

extension CommonCloudProviderDefinition {
    func shareID(from url: URL) -> String? {
        guard url.host?.lowercased() == webHost else { return nil }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "s", !parts[2].isEmpty,
              parts[2].unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else { return nil }
        return parts[2]
    }

    func shareURL(id: String) -> String { "https://\(webHost)/s/\(id)" }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        guard account.cloud == kind else { throw CloudError.requestFailed("网盘账号与服务类型不匹配。") }
        return try await CommonCloudCapacityClient.capacity(for: account, configuration: configuration)
    }
}
