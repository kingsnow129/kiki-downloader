import Foundation

private final class CommonCloudNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class CommonCloudSession {
    private let session: URLSession
    private let cookies: CloudCookieJar
    private let provider: CloudProvider
    private let profile: any CommonCloudProviderDefinition
    private let isGuest: Bool

    init(account: CloudAccount, configuration: URLSessionConfiguration = .ephemeral) throws {
        provider = account.cloud
        guard let profile = account.cloud.definition as? any CommonCloudProviderDefinition else {
            throw CloudError.requestFailed("该网盘不支持此会话类型。")
        }
        self.profile = profile
        isGuest = false
        cookies = try CloudCookieJar(account: account, storage: configuration.httpCookieStorage)
        configuration.httpShouldSetCookies = false
        session = URLSession(configuration: configuration, delegate: CommonCloudNoRedirectDelegate(), delegateQueue: nil)
    }

    init(guest profile: any CommonCloudProviderDefinition, configuration: URLSessionConfiguration) throws {
        provider = profile.kind
        self.profile = profile
        isGuest = true
        let isolatedStorage = URLSessionConfiguration.ephemeral.httpCookieStorage
        cookies = try CloudCookieJar(provider: profile.kind, storage: isolatedStorage)
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: CommonCloudNoRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func data(for original: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = original.url, url.scheme == "https", url.host == provider.apiHost,
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw CloudError.requestFailed("\(provider.title)请求地址无效。")
        }
        let applicableCookies = cookies.cookies(for: url)
        if isGuest {
            let allowed = ["/1/clouddrive/share/sharepage/token", "/1/clouddrive/" + profile.shareListPath]
            guard allowed.contains(url.path) else {
                throw CloudError.requestFailed("访客会话仅可读取分享，请先登录\(provider.title)账号。")
            }
        } else if !applicableCookies.contains(where: { ($0.name == "__pus" || $0.name == "__puus") && !$0.value.isEmpty }) {
            throw CloudError.requestFailed("\(provider.title)登录凭证不可用于访问网盘，请重新登录。")
        }
        var request = original
        request.setValue(HTTPCookie.requestHeaderFields(with: applicableCookies)["Cookie"], forHTTPHeaderField: "Cookie")
        request.setValue(provider.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if provider == .uc && url.path == "/1/clouddrive/transfer_share/detail" {
            request.setValue("https://fast.uc.cn/", forHTTPHeaderField: "Referer")
            request.setValue("https://fast.uc.cn", forHTTPHeaderField: "Origin")
        } else {
            request.setValue(provider.referer, forHTTPHeaderField: "Referer")
            request.setValue(provider.origin, forHTTPHeaderField: "Origin")
        }
        if let name = profile.csrfCookieName,
           let token = applicableCookies.first(where: { $0.name == name })?.value {
            request.setValue(token, forHTTPHeaderField: "x-csrf-token")
        }
        let (data, response) = try await session.diagnosticData(for: request)
        if isGuest, let http = response as? HTTPURLResponse {
            var headers: [String: String] = [:]
            for (key, value) in http.allHeaderFields {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if domain == provider.domain || domain.hasSuffix("." + provider.domain) {
                    cookies.store(cookie)
                }
            }
        }
        return (data, response)
    }

    func refreshCookies(for downloadURL: URL) async throws -> [CloudCookie] {
        guard !isGuest else {
            throw CloudError.requestFailed("访客会话无法刷新账号凭证，请先登录\(provider.title)账号。")
        }
        let configURL = URL(string: "https://\(provider.apiHost)/1/clouddrive/config?pr=\(provider.product)&fr=pc")!
        let applicable = cookies.cookies(for: configURL).filter { $0.name != "__puus" }
        guard applicable.contains(where: { $0.name == "__pus" && !$0.value.isEmpty }) else {
            throw CloudError.requestFailed("无法刷新\(provider.title)会话：缺少适用于接口的长期登录凭证。")
        }
        var request = URLRequest(url: configURL)
        request.httpShouldHandleCookies = false
        request.setValue(HTTPCookie.requestHeaderFields(with: applicable)["Cookie"], forHTTPHeaderField: "Cookie")
        request.setValue(provider.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(provider.referer, forHTTPHeaderField: "Referer")
        request.setValue(provider.origin, forHTTPHeaderField: "Origin")
        let (_, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("刷新\(provider.title)会话失败（HTTP \(http.statusCode)）。")
        }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key] = value }
        }
        let refreshed = HTTPCookie.cookies(withResponseHeaderFields: headers, for: configURL)
            .filter { $0.name == "__pus" || $0.name == "__puus" }
        for cookie in refreshed {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard domain == provider.apiHost || domain == provider.domain else {
                throw CloudError.requestFailed("\(provider.title)返回的会话 Cookie 作用域无效。")
            }
            cookies.store(cookie)
        }
        let freshSessionCookies = refreshed.filter {
            $0.name == "__puus" && !$0.value.isEmpty && ($0.expiresDate == nil || $0.expiresDate! > Date())
        }
        guard !freshSessionCookies.isEmpty else {
            throw CloudError.requestFailed("\(provider.title)未返回新的会话 Cookie，请稍后重试。")
        }
        guard cookies.cookies(for: downloadURL).contains(where: { applicable in
            freshSessionCookies.contains { $0.name == applicable.name && $0.value == applicable.value }
        }) else {
            throw CloudError.requestFailed("新的会话 Cookie 不适用于下载地址，未扩大发送范围。")
        }
        return cookies.savedCookies
    }
}
