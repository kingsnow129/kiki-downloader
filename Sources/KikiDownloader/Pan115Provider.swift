import Foundation
import Security

private func pan115ID(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
    }
}

struct Pan115Provider: CloudProviderDefinition {
    let kind = CloudProvider.pan115
    let title = "115 网盘"
    let domain = "115.com"
    let webHost = "115.com"
    let apiHost = "webapi.115.com"
    let product = "115"
    let userAgent = "Mozilla/5.0 115Browser/36.0.1"
    static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"

    private static func parts(_ url: URL) -> [String] {
        let fragment = url.fragment ?? ""
        let path = fragment.hasPrefix("/") ? String(fragment.split(separator: "?", maxSplits: 1).first ?? "") : url.path
        return path.split(separator: "/").map(String.init)
    }

    static func commandPasscode(from url: URL) -> String? {
        let path = parts(url)
        guard path.count == 1 else { return nil }
        let command = path[0].split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard command.count == 2, command[0].hasPrefix("sw"), command[0].count >= 10,
              pan115ID(command[0]), pan115ID(command[1]), (4...8).contains(command[1].count) else { return nil }
        return command[1]
    }

    func shareID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(),
              ["115.com", "115cdn.com", "115rc.com", "anxia.com"].contains(where: {
                  host == $0 || host.hasSuffix("." + $0)
              }) else { return nil }
        let path = Self.parts(url)
        if path.count == 2, path[0] == "s", pan115ID(path[1]) { return path[1] }
        if Self.commandPasscode(from: url) != nil { return String(path[0].split(separator: "-")[0]) }
        return nil
    }

    func shareURL(id: String) -> String { "https://115cdn.com/s/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try Pan115DriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await Pan115DriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        try await Self.verify(cookies: cookies, configuration: session.configuration)
    }

    static func verify(cookies: [HTTPCookie], configuration: URLSessionConfiguration = .ephemeral) async throws -> CloudAccount {
        let saved = cookies.filter {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (domain == "115.com" || domain.hasSuffix(".115.com"))
                && ($0.expiresDate == nil || $0.expiresDate! > Date())
        }.map(CloudCookie.init)
        let user = try Pan115DriveService.identity(from: saved)
        let account = CloudAccount(id: "pan115:\(UUID().uuidString)", name: "115 网盘用户",
                                   cookies: saved, provider: .pan115, pan115UserID: user)
        try await Pan115DriveService(account: account, configuration: configuration).verify()
        return account
    }
}

private struct Pan115ShareToken: Codable {
    let code: String
    let passcode: String
}

private struct Pan115Transfer: Codable {
    let directory: String
    let directoryName: String
    let source: String
    let name: String
    let size: Int64
}

private actor Pan115DownloadCookies {
    private var values: [String: CloudScopedDownloadCookie] = [:]
    func set(_ cookie: CloudScopedDownloadCookie?, for url: URL) { values[url.absoluteString] = cookie }
    func get(_ url: URL) -> CloudScopedDownloadCookie? { values[url.absoluteString] }
}

private struct Pan115Response {
    let json: [String: Any]
    let cookie: HTTPCookie?
}

final class Pan115DriveService: CloudDriveService {
    private let account: CloudAccount?
    private let cookies: CloudCookieJar
    private let session: URLSession
    private let publicKey: SecKey
    private let downloadCookies = Pan115DownloadCookies()
    private let hashStore = DownloadHashStore()

    static func identity(from cookies: [CloudCookie]) throws -> String {
        let uids = Set(cookies.filter {
            $0.name.uppercased() == "UID" && ($0.expires == nil || $0.expires! > Date())
        }.compactMap { $0.value.split(separator: "_").first.map(String.init) })
        guard uids.count == 1, let id = uids.first, pan115ID(id) else {
            throw CloudError.requestFailed("无法确认 115 网盘账号，请重新登录。")
        }
        return id
    }

    init(account: CloudAccount, configuration: URLSessionConfiguration = .ephemeral,
         publicKey: SecKey? = nil) throws {
        guard account.cloud == .pan115, let user = account.pan115UserID,
              try Self.identity(from: account.cookies) == user else {
            throw CloudError.requestFailed("115 网盘账号凭证无效，请重新登录。")
        }
        self.account = account
        cookies = try CloudCookieJar(account: account, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        self.publicKey = try publicKey ?? Pan115Wire.publicKey()
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    init(guest configuration: URLSessionConfiguration = .ephemeral) throws {
        account = nil
        cookies = try CloudCookieJar(provider: .pan115, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        publicKey = try Pan115Wire.publicKey()
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private func integer(_ value: Any?) -> Int64? {
        guard let value = string(value) else { return nil }
        return Int64(value)
    }

    private func apiURL(host: String, path: String, query: [String: String] = [:]) throws -> URL {
        guard ["webapi.115.com", "proapi.115.com", "115cdn.com"].contains(host),
              path.hasPrefix("/") else { throw CloudError.invalidResponse }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw CloudError.invalidResponse }
        return url
    }

    private func shareReferer(_ share: Pan115ShareToken) -> String {
        let path = "https://115cdn.com/s/\(share.code)"
        return share.passcode.isEmpty ? path : path + "?password=\(share.passcode)&"
    }

    private func request(host: String, path: String, query: [String: String] = [:],
                         form: [String: String]? = nil, share: Pan115ShareToken? = nil,
                         client: Bool = false) async throws -> Pan115Response {
        if account == nil, !(host == "115cdn.com" && path == "/webapi/share/snap") {
            throw CloudError.requestFailed("请先登录 115 网盘账号。")
        }
        let url = try apiURL(host: host, path: path, query: query)
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(client ? Pan115Provider().userAgent : Pan115Provider.webUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        request.setValue(share.map(shareReferer) ?? "https://115.com/", forHTTPHeaderField: "Referer")
        if host == "115cdn.com", account != nil {
            let web = try apiURL(host: "webapi.115.com", path: "/")
            let forwarded = cookies.cookies(for: web).filter { ["UID", "CID", "SEID"].contains($0.name.uppercased()) }
            request.setValue(HTTPCookie.requestHeaderFields(with: forwarded)["Cookie"], forHTTPHeaderField: "Cookie")
        } else {
            request.setValue(cookies.header(for: url), forHTTPHeaderField: "Cookie")
        }
        if let form {
            var encoded = URLComponents()
            encoded.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data((encoded.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        }
        var receivedCookie: HTTPCookie?
        for hop in 0...4 {
            let (data, response) = try await session.diagnosticData(for: request)
            guard let http = response as? HTTPURLResponse, let responseURL = request.url else {
                throw CloudError.invalidResponse
            }
            if client {
                var headers: [String: String] = [:]
                for (key, value) in http.allHeaderFields {
                    if let key = key as? String, let value = value as? String { headers[key] = value }
                }
                let accountNames = Set((account?.cookies ?? []).map { $0.name.lowercased() })
                let returned = HTTPCookie.cookies(withResponseHeaderFields: headers, for: responseURL)
                    .filter { !$0.value.isEmpty && !accountNames.contains($0.name.lowercased())
                        && !["uid", "cid", "seid"].contains($0.name.lowercased())
                        && ($0.expiresDate == nil || $0.expiresDate! > Date()) }
                if let pathCookie = returned.first(where: { $0.path != "/" }) ?? returned.first {
                    receivedCookie = pathCookie
                }
            }
            if (300..<400).contains(http.statusCode) {
                guard client, hop < 4, let location = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: responseURL)?.absoluteURL,
                      next.scheme?.lowercased() == "https", next.host?.lowercased() == "dl.115cdn.net",
                      next.user == nil, next.password == nil, next.port == nil || next.port == 443 else {
                    throw CloudError.requestFailed("115 返回了不受信任的跳转地址。")
                }
                request = URLRequest(url: next)
                request.httpShouldHandleCookies = false
                request.setValue(Pan115Provider().userAgent, forHTTPHeaderField: "User-Agent")
                request.setValue("https://115.com/", forHTTPHeaderField: "Referer")
                continue
            }
            if http.statusCode == 401 { throw CloudError.requestFailed("115 登录已失效，请重新登录原账号。") }
            if http.statusCode == 429 { throw RateLimitError.from(http) }
            guard (200..<300).contains(http.statusCode) else { throw CloudServiceError.http(http.statusCode, nil) }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let state = json["state"] as? Bool else { throw CloudError.invalidResponse }
            guard state else {
                let code = integer(json["errno"]) ?? integer(json["errNo"]) ?? integer(json["code"]) ?? 0
                if [99, 401, 990001].contains(code) {
                    throw CloudError.requestFailed("115 登录已失效，请重新登录原账号。")
                }
                throw CloudError.requestFailed("115 请求未成功（代码 \(code)），请检查账号或分享。")
            }
            return Pan115Response(json: json, cookie: receivedCookie)
        }
        throw CloudError.invalidResponse
    }

    func verify() async throws {
        _ = try await request(host: "webapi.115.com", path: "/user/info", query: ["ct": "json"])
    }

    func capacity() async throws -> CloudCapacity {
        let response = try await request(host: "webapi.115.com", path: "/files/index_info",
                                         query: ["count_space_nums": "1"])
        guard let data = response.json["data"] as? [String: Any],
              let space = data["space_info"] as? [String: Any],
              let total = integer((space["all_total"] as? [String: Any])?["size"]), total > 0,
              let used = integer((space["all_use"] as? [String: Any])?["size"]), used >= 0 else {
            throw CloudError.invalidResponse
        }
        return CloudCapacity(used: used, total: total)
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .pan115, pan115ID(share.id), share.passcode.isEmpty || pan115ID(share.passcode) else {
            throw CloudError.invalidResponse
        }
        let token = Pan115ShareToken(code: share.id, passcode: share.passcode)
        return String(decoding: try JSONEncoder().encode(token), as: UTF8.self)
    }

    private func decodedToken(_ token: String) throws -> Pan115ShareToken {
        guard let bytes = token.data(using: .utf8) else { throw CloudError.invalidResponse }
        let value = try JSONDecoder().decode(Pan115ShareToken.self, from: bytes)
        guard pan115ID(value.code), value.passcode.isEmpty || pan115ID(value.passcode) else { throw CloudError.invalidResponse }
        return value
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        let value = try decodedToken(token)
        guard value.code == share.id, value.passcode == share.passcode else { throw CloudError.invalidResponse }
        return try await pages(directory: directory, share: value)
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        try await pages(directory: directory, share: nil)
    }

    private func pages(directory: String, share: Pan115ShareToken?) async throws -> [CloudFileEntry] {
        guard directory == "0" || pan115ID(directory) else { throw CloudError.invalidResponse }
        var files: [CloudFileEntry] = []
        var seen = Set<String>()
        for page in 0..<200 {
            var query = ["cid": directory, "offset": String(page * 100), "limit": "100", "format": "json", "asc": "0"]
            let response: Pan115Response
            if let share {
                query["share_code"] = share.code
                query["receive_code"] = share.passcode
                response = try await request(host: "115cdn.com", path: "/webapi/share/snap", query: query, share: share)
            } else {
                query["aid"] = "1"
                query["show_dir"] = "1"
                query["count_folders"] = "1"
                response = try await request(host: "webapi.115.com", path: "/files", query: query)
            }
            let container: [String: Any]
            let rows: [[String: Any]]
            if share != nil {
                guard let data = response.json["data"] as? [String: Any], let list = data["list"] as? [[String: Any]]
                else { throw CloudError.invalidResponse }
                container = data
                rows = list
            } else {
                guard let list = response.json["data"] as? [[String: Any]] else { throw CloudError.invalidResponse }
                container = response.json
                rows = list
            }
            for row in rows {
                let fileID = string(row["fid"]) ?? ""
                let isDirectory = fileID.isEmpty || integer(row["fc"]) == 0
                guard let id = isDirectory ? string(row["cid"]) : fileID, pan115ID(id),
                      seen.insert(id).inserted, let name = string(row["n"]), !name.isEmpty else {
                    throw CloudError.invalidResponse
                }
                let size = integer(row["s"])
                guard size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                files.append(CloudFileEntry(id: id, name: name, size: size, isDirectory: isDirectory,
                                            token: isDirectory ? nil : string(row["pc"])))
            }
            if let count = integer(container["count"]), count >= 0 {
                if files.count >= count { return files }
                guard !rows.isEmpty else { throw CloudError.invalidResponse }
            } else if rows.count < 100 { return files }
        }
        throw CloudError.requestFailed("115 目录超过可读取的页数。")
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let token = try await token(for: share)
        let files = try await list(share: share, token: token, directory: directory)
        guard let file = files.first(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("115 分享文件不存在或无法访问。")
        }
        return CloudShareSource(shareID: share.id, fileID: fileID, shareToken: token, fileToken: share.passcode,
                                directoryID: directory, fileName: file.name, fileSize: file.size)
    }

    private func resolvedLink(path: String, payload: [String: String], share: Pan115ShareToken?,
                              fileID: String) async throws -> URL {
        let key = try Pan115Wire.randomKey()
        let body = try JSONSerialization.data(withJSONObject: payload)
        let encrypted = try Pan115Wire.encode(body, key: key, publicKey: publicKey)
        let response = try await request(host: "proapi.115.com", path: path,
                                         query: ["t": String(Int(Date().timeIntervalSince1970))],
                                         form: ["data": encrypted], share: share, client: true)
        guard let data = response.json["data"] as? String, !data.isEmpty,
              let decoded = try JSONSerialization.jsonObject(with: Pan115Wire.decode(data, key: key, publicKey: publicKey))
                as? [String: Any] else { throw CloudError.invalidResponse }
        let detail: [String: Any]
        if share == nil {
            guard let found = decoded[fileID] as? [String: Any] else {
                throw CloudError.requestFailed("115 下载信息与请求文件不匹配。")
            }
            detail = found
        } else {
            if let returned = string(decoded["file_id"]), returned != fileID { throw CloudError.invalidResponse }
            detail = decoded
        }
        let raw = (detail["url"] as? [String: Any])?["url"] as? String ?? detail["url"] as? String
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), url.user == nil, url.password == nil,
              url.port == nil || url.port == 443 else { throw CloudError.invalidResponse }
        var downloadCookie: CloudScopedDownloadCookie?
        if let cookie = response.cookie {
            let path = url.path.isEmpty ? "/" : url.path
            guard path == cookie.path || path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/")
            else { throw CloudError.requestFailed("115 下载 Cookie 的路径与下载地址不匹配。") }
            let scoped = CloudScopedDownloadCookie(name: cookie.name, value: cookie.value, host: host, path: path)
            let jar = try CloudCookieJar(provider: .pan115, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
            try jar.setDownloadCookie(scoped, for: url)
            downloadCookie = scoped
        }
        await downloadCookies.set(downloadCookie, for: url)
        let hashes = [ContentHash.parse(string(detail["sha1"]), algorithm: .sha1)].compactMap { $0 }
        await hashStore.set(hashes, for: url)
        return url
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        let share = try decodedToken(source.shareToken)
        guard share.code == source.shareID, share.passcode == source.fileToken, pan115ID(source.fileID) else {
            throw CloudError.invalidResponse
        }
        return try await resolvedLink(path: "/app/share/downurl",
                                      payload: ["share_code": share.code, "receive_code": share.passcode,
                                                "file_id": source.fileID],
                                      share: share, fileID: source.fileID)
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        let result = try await request(host: "webapi.115.com", path: "/files/add", form: ["pid": "0", "cname": name])
        guard let id = string(result.json["cid"]) ?? string((result.json["data"] as? [String: Any])?["cid"]),
              pan115ID(id), id != "0" else { throw CloudError.invalidResponse }
        return id
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        throw CloudError.requestFailed("缺少 115 临时目录信息，未发起转存。")
    }

    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String {
        guard directoryName.hasPrefix("Kiki-"), UUID(uuidString: String(directoryName.dropFirst(5))) != nil,
              pan115ID(directoryID), directoryID != "0", directoryID != source.fileID, pan115ID(source.fileID),
              let name = source.fileName, !name.isEmpty, let size = source.fileSize, size >= 0 else {
            throw CloudError.requestFailed("115 转存缺少匹配信息，未发起转存。")
        }
        let share = try decodedToken(source.shareToken)
        guard share.code == source.shareID, share.passcode == source.fileToken else { throw CloudError.invalidResponse }
        try await verifyDirectory(directoryID, name: directoryName)
        guard try await listDrive(directory: directoryID).isEmpty else {
            throw CloudError.requestFailed("115 临时目录非空，未发起转存。")
        }
        _ = try await request(host: "webapi.115.com", path: "/share/receive",
                              form: ["share_code": share.code, "receive_code": share.passcode,
                                     "file_id": source.fileID, "cid": directoryID])
        let state = Pan115Transfer(directory: directoryID, directoryName: directoryName,
                                   source: source.fileID, name: name, size: size)
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    private func verifyDirectory(_ id: String, name: String) async throws {
        for attempt in 0..<8 {
            let root = try await listDrive(directory: "0")
            if let folder = root.first(where: { $0.id == id }) {
                guard folder.isDirectory, folder.name == name else { throw CloudError.invalidResponse }
                return
            }
            if attempt < 7 { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        throw CloudError.requestFailed("无法确认 115 临时目录属于当前任务，请检查原账号。")
    }

    func transferResult(taskID: String) async throws -> String {
        guard let bytes = taskID.data(using: .utf8) else { throw CloudError.invalidResponse }
        let state = try JSONDecoder().decode(Pan115Transfer.self, from: bytes)
        guard pan115ID(state.directory), state.directory != "0", pan115ID(state.source),
              state.source != state.directory, state.directoryName.hasPrefix("Kiki-"),
              UUID(uuidString: String(state.directoryName.dropFirst(5))) != nil, !state.name.isEmpty, state.size >= 0
        else { throw CloudError.invalidResponse }
        try await verifyDirectory(state.directory, name: state.directoryName)
        for attempt in 0..<10 {
            let entries = try await listDrive(directory: state.directory)
            guard entries.count <= 1 else { throw CloudError.requestFailed("115 临时目录存在多个项目，无法确认副本。") }
            if let copy = entries.first {
                guard !copy.isDirectory, copy.id != state.source, copy.id != state.directory,
                      copy.id != "0", copy.name == state.name, copy.size == state.size else {
                    throw CloudError.requestFailed("115 临时目录中的文件不匹配，请检查原账号。")
                }
                return copy.id
            }
            if attempt < 9 { try await Task.sleep(nanoseconds: 500_000_000) }
        }
        throw CloudError.requestFailed("115 转存副本尚未出现，请保留临时目录并稍后重试。")
    }

    func storedLink(fileID: String) async throws -> URL {
        throw CloudError.requestFailed("缺少 115 文件目录信息，请重新选择文件。")
    }

    func storedLink(fileID: String, directoryID: String?) async throws -> URL {
        guard let directoryID, pan115ID(fileID),
              let file = try await listDrive(directory: directoryID).first(where: { $0.id == fileID && !$0.isDirectory }),
              let pickcode = file.token, pan115ID(pickcode) else {
            throw CloudError.requestFailed("115 文件下载标识不可用，请刷新目录后重试。")
        }
        return try await resolvedLink(path: "/app/chrome/downurl", payload: ["pickcode": pickcode],
                                      share: nil, fileID: fileID)
    }

    func alternateStoredLink(fileID: String) async throws -> URL { try await storedLink(fileID: fileID) }
    func alternateStoredLink(fileID: String, directoryID: String?) async throws -> URL {
        try await storedLink(fileID: fileID, directoryID: directoryID)
    }
    func downloadCookie(for url: URL) async throws -> CloudScopedDownloadCookie? { await downloadCookies.get(url) }
    func downloadHashes(for url: URL) async -> [ContentHash] { await hashStore.get(url) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("115 登录已失效，请重新登录原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少 115 转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID, pan115ID(directoryID), directoryID != "0", pan115ID(sourceID),
              pan115ID(fileID), fileID != "0", fileID != sourceID, fileID != directoryID else {
            throw CloudError.requestFailed("115 副本标识异常，未执行清理。")
        }
        let entries = try await listDrive(directory: directoryID)
        guard entries.count == 1, entries[0].id == fileID, !entries[0].isDirectory else {
            throw CloudError.requestFailed("无法确认 115 副本所属目录，未执行清理。")
        }
        _ = try await request(host: "webapi.115.com", path: "/rb/delete",
                              form: ["pid": "0", "ignore_warn": "1", "fid[0]": fileID])
        guard try await !listDrive(directory: directoryID).contains(where: { $0.id == fileID }) else {
            throw CloudError.requestFailed("115 副本清理状态未确认，请检查原账号。")
        }
    }

    func cleanupTransfer(fileID: String, sourceID: String, directoryID: String?,
                         taskID: UUID) async throws -> TemporaryFolderCleanup {
        guard let directoryID, pan115ID(directoryID), directoryID != "0" else {
            throw CloudError.requestFailed("缺少 115 临时目录信息，未执行清理。")
        }
        try await verifyDirectory(directoryID, name: "Kiki-\(taskID.uuidString)")
        try await deleteCopy(fileID: fileID, sourceID: sourceID, directoryID: directoryID)
        return .retained
    }
}
