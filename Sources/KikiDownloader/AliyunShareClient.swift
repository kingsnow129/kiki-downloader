import Foundation

enum AliyunShareURL {
    static func id(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(),
              ["alipan.com", "www.alipan.com", "aliyundrive.com", "www.aliyundrive.com"].contains(host) else {
            return nil
        }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "s",
              !parts[2].isEmpty, parts[2].utf8.count <= 128,
              parts[2].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else {
            return nil
        }
        return parts[2]
    }
}

final class AliyunRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct AliyunShareTokenResponse: Decodable {
    let shareToken: String
    enum CodingKeys: String, CodingKey { case shareToken = "share_token" }
}

private struct AliyunSharePage: Decodable {
    struct Entry: Decodable {
        let id: String
        let name: String
        let type: String
        let size: Int64?
        let contentHash: String?
        let contentHashName: String?
        enum CodingKeys: String, CodingKey {
            case id = "file_id", name, type, size
            case contentHash = "content_hash", contentHashName = "content_hash_name"
        }
    }
    let items: [Entry]
    let nextMarker: String?
    enum CodingKeys: String, CodingKey { case items, nextMarker = "next_marker" }
}

final class AliyunShareClient: CloudShareService {
    private let session: URLSession

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .aliyun else { throw CloudError.invalidResponse }
        return try await token(shareID: share.id, passcode: share.passcode)
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.cloud == .aliyun else { throw CloudError.invalidResponse }
        return try await list(shareID: share.id, token: token, directory: directory)
    }

    func token(shareID: String, passcode: String) async throws -> String {
        guard !shareID.isEmpty else { throw CloudError.invalidResponse }
        let response: AliyunShareTokenResponse = try await request(
            path: "/v2/share_link/get_share_token",
            body: ["share_id": shareID, "share_pwd": passcode]
        )
        guard !response.shareToken.isEmpty else { throw CloudError.invalidResponse }
        return response.shareToken
    }

    func list(shareID: String, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard !shareID.isEmpty, !token.isEmpty, !directory.isEmpty else { throw CloudError.invalidResponse }
        var files: [CloudFileEntry] = []
        var marker = ""
        var seenMarkers = Set<String>()
        for _ in 0..<200 {
            try Task.checkCancellation()
            let response: AliyunSharePage = try await request(
                path: "/adrive/v2/file/list_by_share",
                body: ["share_id": shareID, "parent_file_id": directory == "0" ? "root" : directory,
                       "limit": 100, "marker": marker],
                shareToken: token
            )
            for entry in response.items {
                guard !entry.id.isEmpty, !entry.name.isEmpty,
                      entry.type == "file" || entry.type == "folder",
                      entry.size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                var file = CloudFileEntry(id: entry.id, name: entry.name, size: entry.size,
                                          isDirectory: entry.type == "folder", token: nil)
                if entry.contentHashName == nil || entry.contentHashName?.uppercased() == "SHA1",
                   let hash = ContentHash.parse(entry.contentHash, algorithm: .sha1) {
                    file.contentHashes = [hash]
                }
                files.append(file)
            }
            guard let next = response.nextMarker, !next.isEmpty else { return files }
            guard seenMarkers.insert(next).inserted else {
                throw CloudError.requestFailed("阿里分享目录分页异常，请稍后重试。")
            }
            marker = next
        }
        throw CloudError.requestFailed("分享目录超过可读取的页数，请缩小浏览范围。")
    }

    private func request<Response: Decodable>(path: String, body: [String: Any],
                                               shareToken: String? = nil) async throws -> Response {
        guard let url = URL(string: "https://api.aliyundrive.com" + path) else { throw CloudError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(CloudProvider.aliyun.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://www.aliyundrive.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.aliyundrive.com", forHTTPHeaderField: "Origin")
        request.setValue(shareToken, forHTTPHeaderField: "x-share-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("阿里分享请求失败（HTTP \(http.statusCode)）。")
        }
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
    }
}
