import Foundation

public enum BrowserLink {
    public static let scheme = "kiki-downloader"
    public static let maximumLength = 32_768

    public static func make(from input: String) throws -> URL {
        guard input.utf8.count <= maximumLength else { throw BrowserLinkError.invalid }
        let url = try DownloadUtilities.parseURL(input)
        var components = URLComponents()
        components.scheme = scheme
        components.host = "download"
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let result = components.url else { throw BrowserLinkError.invalid }
        return result
    }

    public static func parse(_ url: URL) throws -> URL {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme,
              components.host?.lowercased() == "download",
              components.user == nil, components.password == nil, components.port == nil,
              components.path.isEmpty, components.fragment == nil,
              let query = components.queryItems, query.count == 1, query[0].name == "url",
              let input = query[0].value, input.utf8.count <= maximumLength else {
            throw BrowserLinkError.invalid
        }
        return try DownloadUtilities.parseURL(input)
    }
}

public enum BrowserLinkError: LocalizedError {
    case invalid

    public var errorDescription: String? {
        "浏览器发送的链接无效或过长。"
    }
}
