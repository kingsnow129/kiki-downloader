import Foundation

final class CloudCookieJar {
    private let storage: HTTPCookieStorage
    let provider: CloudProvider

    convenience init(account: CloudAccount, storage: HTTPCookieStorage?) throws {
        try self.init(provider: account.cloud, saved: account.cookies, storage: storage)
    }

    init(provider: CloudProvider, saved: [CloudCookie] = [], storage: HTTPCookieStorage?) throws {
        self.provider = provider
        guard let storage else {
            throw CloudError.requestFailed("无法创建\(provider.title)登录会话。")
        }
        for saved in saved {
            let domain = saved.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard domain == provider.domain || domain.hasSuffix("." + provider.domain) else {
                throw CloudError.requestFailed("已保存的\(provider.title)凭证无效，请重新登录。")
            }
            if let expires = saved.expires, expires <= Date() { continue }
            var properties: [HTTPCookiePropertyKey: Any] = [
                .name: saved.name, .value: saved.value, .domain: saved.domain, .path: saved.path
            ]
            if let expires = saved.expires { properties[.expires] = expires }
            if saved.secure { properties[.secure] = "TRUE" }
            guard let cookie = HTTPCookie(properties: properties) else {
                throw CloudError.requestFailed("已保存的\(provider.title)凭证无效，请重新登录。")
            }
            storage.setCookie(cookie)
        }
        self.storage = storage
    }

    func cookies(for url: URL) -> [HTTPCookie] {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              host == provider.domain || host.hasSuffix("." + provider.domain),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            return []
        }
        return storage.cookies(for: url) ?? []
    }

    func header(for url: URL) -> String? {
        HTTPCookie.requestHeaderFields(with: cookies(for: url))["Cookie"]
    }

    func store(_ cookie: HTTPCookie) {
        storage.setCookie(cookie)
    }

    var savedCookies: [CloudCookie] {
        (storage.cookies ?? []).map(CloudCookie.init)
    }
}
