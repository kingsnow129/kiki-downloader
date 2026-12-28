import Foundation

final class CloudCookieJar {
    private let storage: HTTPCookieStorage
    let provider: CloudProvider
    private var downloadCookie: CloudScopedDownloadCookie?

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
        var applicable = cookies(for: url)
        if let downloadCookie, url.scheme?.lowercased() == "https",
           url.host?.lowercased() == downloadCookie.host, url.user == nil, url.password == nil,
           url.port == nil || url.port == 443,
           (url.path.isEmpty ? "/" : url.path) == downloadCookie.path {
            applicable.removeAll { $0.name == downloadCookie.name }
            let existing = HTTPCookie.requestHeaderFields(with: applicable)["Cookie"]
            return [existing, "\(downloadCookie.name)=\(downloadCookie.value)"].compactMap { $0 }.joined(separator: "; ")
        }
        return HTTPCookie.requestHeaderFields(with: applicable)["Cookie"]
    }

    func setDownloadCookie(_ cookie: CloudScopedDownloadCookie, for url: URL) throws {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == cookie.host,
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              cookie.path.hasPrefix("/"),
              (url.path.isEmpty ? "/" : url.path) == cookie.path,
              !cookie.name.isEmpty, cookie.name.utf8.allSatisfy({
                  (33...126).contains($0) && ![40, 41, 44, 47, 58, 59, 60, 61, 62, 63, 64, 91, 92, 93, 123, 125].contains($0)
              }),
              cookie.value.utf8.allSatisfy({ (33...126).contains($0) && $0 != 59 && $0 != 44 }) else {
            throw CloudError.requestFailed("下载会话 Cookie 的作用范围无效。")
        }
        downloadCookie = cookie
    }

    func store(_ cookie: HTTPCookie) {
        storage.setCookie(cookie)
    }

    func remove(named name: String, for url: URL) {
        for cookie in cookies(for: url) where cookie.name == name {
            storage.deleteCookie(cookie)
        }
    }

    var savedCookies: [CloudCookie] {
        (storage.cookies ?? []).map(CloudCookie.init)
    }
}
