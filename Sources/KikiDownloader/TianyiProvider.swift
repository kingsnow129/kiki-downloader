import Foundation

private func tianyiID(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }
}

struct TianyiProvider: CloudProviderDefinition {
    let kind = CloudProvider.tianyi
    let title = "天翼云盘"
    let domain = "189.cn"
    let webHost = "cloud.189.cn"
    let apiHost = "cloud.189.cn"
    let product = "tianyi"
    let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

    func shareID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased(), host == domain || host.hasSuffix("." + domain) else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let values = query.filter { $0.name == "code" }
        let parts = url.path.split(separator: "/").map(String.init)
        let id: String?
        if values.count == 1 {
            id = values[0].value
        } else if values.isEmpty, parts.count == 2, parts[0] == "t" {
            id = parts[1]
        } else {
            id = nil
        }
        guard let id, tianyiID(id) else { return nil }
        return id
    }

    func shareURL(id: String) -> String { "https://cloud.189.cn/web/share?code=\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try TianyiDriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await TianyiDriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        try await Self.verify(cookies: cookies, configuration: session.configuration)
    }

    static func verify(cookies: [HTTPCookie], configuration: URLSessionConfiguration = .ephemeral) async throws -> CloudAccount {
        let saved = cookies.filter {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (domain == "189.cn" || domain == "cloud.189.cn")
                && ($0.expiresDate == nil || $0.expiresDate! > Date())
        }.map(CloudCookie.init)
        let id = "tianyi:\(UUID().uuidString)"
        let temporary = CloudAccount(id: id, name: "天翼云盘用户", cookies: saved, provider: .tianyi,
                                     tianyiUserID: "pending", tianyiSessionID: UUID())
        let service = try TianyiDriveService(account: temporary, configuration: configuration, localSession: true)
        let identity = try await service.identity()
        return CloudAccount(id: id, name: "天翼云盘用户", cookies: try await service.localCookies(),
                            provider: .tianyi, tianyiUserID: identity, tianyiSessionID: UUID())
    }
}

@MainActor
final class TianyiSessionStore {
    static var shared: TianyiSessionStore?
    private weak var accounts: CloudAccounts?

    init(accounts: CloudAccounts) { self.accounts = accounts }

    func current(_ original: CloudAccount) throws -> CloudAccount {
        guard let account = accounts?.accounts.first(where: { $0.id == original.id && $0.cloud == .tianyi }),
              account.tianyiUserID == original.tianyiUserID, account.tianyiSessionID == original.tianyiSessionID else {
            throw CloudError.requestFailed("天翼云盘原账号已变更，请重新登录并重试。")
        }
        return account
    }

    func save(_ cookies: [CloudCookie], original: CloudAccount) throws {
        guard let accounts, let user = original.tianyiUserID, let session = original.tianyiSessionID else {
            throw CloudError.requestFailed("天翼云盘会话存储不可用，请重新登录。")
        }
        _ = try accounts.updateTianyiCookies(cookies, accountID: original.id, userID: user, sessionID: session)
    }
}

private actor TianyiRequestGate {
    static let shared = TianyiRequestGate()
    private var busy = Set<String>()
    private var waiting: [String: [CheckedContinuation<Void, Never>]] = [:]

    func run<T>(key: String, operation: () async throws -> T) async throws -> T {
        if busy.contains(key) {
            await withCheckedContinuation { waiting[key, default: []].append($0) }
        } else {
            busy.insert(key)
        }
        defer {
            if var queue = waiting[key], !queue.isEmpty {
                let next = queue.removeFirst()
                waiting[key] = queue.isEmpty ? nil : queue
                next.resume()
            } else {
                busy.remove(key)
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }
}

private struct TianyiShareToken: Codable {
    let code: String
    let shareID: String
    let rootID: String
    let rootIsFolder: Bool
    let mode: String
    let passcode: String
}

private struct TianyiTransfer: Codable {
    let task: String
    let directory: String
    let directoryName: String
    let source: String
    let name: String
    let size: Int64
}

final class TianyiDriveService: CloudDriveService {
    private static let syncRoot = "@tianyi:sync"
    private let account: CloudAccount?
    private let localSession: Bool
    private let session: URLSession
    private let key: String
    private var local: [CloudCookie]

    init(account: CloudAccount, configuration: URLSessionConfiguration = .ephemeral, localSession: Bool = false) throws {
        guard account.cloud == .tianyi, account.tianyiUserID?.isEmpty == false,
              account.tianyiSessionID != nil else { throw CloudError.invalidResponse }
        self.account = account
        self.localSession = localSession
        local = account.cookies
        key = localSession ? UUID().uuidString : account.id
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    init(guest configuration: URLSessionConfiguration = .ephemeral) throws {
        account = nil
        localSession = true
        local = []
        key = UUID().uuidString
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func localCookies() async throws -> [CloudCookie] {
        try await TianyiRequestGate.shared.run(key: key) { self.local }
    }

    private func request(_ path: String, query: [String: String] = [:], form: [String: String]? = nil,
                         shareCookie: (String, String)? = nil) async throws -> Any {
        try await TianyiRequestGate.shared.run(key: key) {
            try await self.requestLocked(path, query: query, form: form, shareCookie: shareCookie)
        }
    }

    private func requestLocked(_ path: String, query: [String: String], form: [String: String]?,
                               shareCookie: (String, String)?) async throws -> Any {
        if account == nil, !path.hasPrefix("open/share/") { throw CloudError.requestFailed("请先登录天翼云盘账号。") }
        let saved: [CloudCookie]
        if let account, !localSession {
            saved = try await MainActor.run {
                guard let store = TianyiSessionStore.shared else {
                    throw CloudError.requestFailed("天翼云盘会话存储不可用，请重新登录。")
                }
                return try store.current(account).cookies
            }
        } else {
            saved = local
        }
        let jar = try CloudCookieJar(provider: .tianyi, saved: saved,
                                     storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        var components = URLComponents(string: "https://cloud.189.cn/api/\(path).action")!
        components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw CloudError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue(TianyiProvider().userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "Sign-Type")
        request.setValue("https://cloud.189.cn/web/", forHTTPHeaderField: "Referer")
        request.setValue("https://cloud.189.cn", forHTTPHeaderField: "Origin")
        var cookieHeader = jar.header(for: url) ?? ""
        if let (id, value) = shareCookie, !value.isEmpty {
            guard tianyiID(id), tianyiID(value) else { throw CloudError.invalidResponse }
            if !cookieHeader.isEmpty { cookieHeader += "; " }
            cookieHeader += "share_\(id)=\(value)"
        }
        if !cookieHeader.isEmpty { request.setValue(cookieHeader, forHTTPHeaderField: "Cookie") }
        if account != nil {
            guard jar.cookies(for: url).contains(where: {
                ["COOKIE_LOGIN_USER", "LOGIN_USER"].contains($0.name) && !$0.value.isEmpty
            }) else { throw CloudError.requestFailed("天翼云盘登录凭证不可用，请重新登录。") }
        }
        if let form {
            var encoded = URLComponents()
            encoded.queryItems = form.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpMethod = "POST"
            request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
            let body = (encoded.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key] = value }
        }
        var changed = false
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            guard ["COOKIE_LOGIN_USER", "LOGIN_USER", "JSESSIONID"].contains(cookie.name),
                  domain == "189.cn" || domain == "cloud.189.cn",
                  cookie.path == "/" || url.path == cookie.path
                    || url.path.hasPrefix(cookie.path.hasSuffix("/") ? cookie.path : cookie.path + "/") else { continue }
            jar.remove(named: cookie.name, for: url)
            jar.store(cookie)
            changed = true
        }
        if changed {
            let updated = jar.savedCookies
            if let account, !localSession {
                try await MainActor.run {
                    guard let store = TianyiSessionStore.shared else {
                        throw CloudError.requestFailed("天翼云盘会话存储不可用，请重新登录。")
                    }
                    try store.save(updated, original: account)
                }
            } else {
                local = updated
            }
        }
        if http.statusCode == 401 || (300..<400).contains(http.statusCode) {
            throw CloudError.requestFailed("天翼云盘会话已失效，请重新登录原账号。")
        }
        if http.statusCode == 429 { throw RateLimitError.from(http) }
        guard (200..<300).contains(http.statusCode) else { throw CloudServiceError.http(http.statusCode, nil) }
        let result = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
        if let object = result as? [String: Any] {
            let code = string(object["res_code"]) ?? string(object["errorCode"]) ?? string(object["code"]) ?? ""
            guard ["", "0", "Success", "success"].contains(code), object["success"] as? Bool != false else {
                throw CloudError.requestFailed("天翼云盘请求失败（代码 \(code)），请检查账号或分享。")
            }
        }
        return result
    }

    private func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private func integer(_ value: Any?) -> Int64? {
        guard let value = string(value) else { return nil }
        return Int64(value)
    }

    private func boolean(_ value: Any?) -> Bool? {
        if let value = value as? Bool { return value }
        if let value = integer(value), value == 0 || value == 1 { return value == 1 }
        return nil
    }

    func identity() async throws -> String {
        guard let object = try await request("open/user/getUserInfoForPortal") as? [String: Any],
              let id = string(object["userId"]), tianyiID(id) else {
            throw CloudError.requestFailed("无法确认天翼云盘账号身份，请重新登录。")
        }
        return id
    }

    func capacity() async throws -> CloudCapacity {
        guard let result = try await request("portal/getUserSizeInfo", query: ["needClassification": "true"]) as? [String: Any]
        else { throw CloudError.invalidResponse }
        let info = result["cloudCapacityInfo"] as? [String: Any] ?? result
        guard let total = integer(info["totalSize"]), total > 0,
              let used = integer(info["usedSize"]), used >= 0 else { throw CloudError.invalidResponse }
        return CloudCapacity(used: used, total: total)
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .tianyi, tianyiID(share.id), share.passcode.isEmpty || tianyiID(share.passcode),
              let info = try await request("open/share/getShareInfoByCodeV2", query: ["shareCode": share.id]) as? [String: Any]
        else { throw CloudError.invalidResponse }
        var shareID = string(info["shareId"]) ?? ""
        let needsCode = boolean(info["needAccessCode"]) == true || integer(info["shareType"]) == 3
        if needsCode || shareID.isEmpty {
            let result = try await request("open/share/checkAccessCode",
                                           query: ["shareCode": share.id, "accessCode": share.passcode])
            shareID = string(result) ?? string((result as? [String: Any])?["shareId"]) ?? ""
        }
        guard tianyiID(shareID), let rootID = string(info["fileId"]), tianyiID(rootID),
              let rootIsFolder = boolean(info["isFolder"]) else { throw CloudError.invalidResponse }
        let token = TianyiShareToken(code: share.id, shareID: shareID, rootID: rootID,
                                     rootIsFolder: rootIsFolder, mode: string(info["shareMode"]) ?? "1",
                                     passcode: share.passcode)
        return String(decoding: try JSONEncoder().encode(token), as: UTF8.self)
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard let data = token.data(using: .utf8) else { throw CloudError.invalidResponse }
        let state = try JSONDecoder().decode(TianyiShareToken.self, from: data)
        guard state.code == share.id, state.passcode == share.passcode, tianyiID(state.shareID),
              tianyiID(state.rootID), directory == "0" || tianyiID(directory) else { throw CloudError.invalidResponse }
        let root = directory == "0"
        let folder = root ? state.rootID : directory
        let isFolder = root ? state.rootIsFolder : true
        var query = ["fileId": folder, "isFolder": isFolder ? "true" : "false",
                     "shareId": state.shareID, "shareMode": state.mode, "accessCode": state.passcode]
        if isFolder { query["shareDirFileId"] = folder }
        return try await pages("open/share/listShareDir", query: query,
                               shareCookie: (state.shareID, state.passcode))
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard directory == Self.syncRoot || tianyiID(directory) else { throw CloudError.invalidResponse }
        let folderID = directory == "0" ? "-11" : directory == Self.syncRoot ? "0" : directory
        return try await pages("open/file/listFiles",
                               query: ["folderId": folderID, "mediaType": "0"],
                               aliasSyncRoot: folderID == "-11")
    }

    private func pages(_ path: String, query: [String: String],
                       shareCookie: (String, String)? = nil,
                       aliasSyncRoot: Bool = false) async throws -> [CloudFileEntry] {
        var entries: [CloudFileEntry] = []
        var seen = Set<String>()
        for page in 1...200 {
            var parameters = query
            parameters["pageNum"] = String(page)
            parameters["pageSize"] = "60"
            parameters["iconOption"] = "5"
            parameters["orderBy"] = "lastOpTime"
            parameters["descending"] = "true"
            guard let result = try await request(path, query: parameters, shareCookie: shareCookie) as? [String: Any]
            else { throw CloudError.invalidResponse }
            let list = result["fileListAO"] as? [String: Any] ?? result
            let foldersValue = list["folderList"]
            let filesValue = list["fileList"]
            guard (foldersValue == nil || foldersValue is NSNull || foldersValue is [[String: Any]]),
                  (filesValue == nil || filesValue is NSNull || filesValue is [[String: Any]]),
                  foldersValue is [[String: Any]] || filesValue is [[String: Any]] || integer(list["count"]) == 0 else {
                throw CloudError.invalidResponse
            }
            let folders = list["folderList"] as? [[String: Any]] ?? []
            let files = list["fileList"] as? [[String: Any]] ?? []
            for (file, directory) in folders.map({ ($0, true) }) + files.map({ ($0, false) }) {
                guard let id = string(file["id"]) ?? string(file["fileId"]), tianyiID(id), seen.insert(id).inserted,
                      let name = string(file["name"]) ?? string(file["fileName"]), !name.isEmpty else {
                    throw CloudError.invalidResponse
                }
                let size = integer(file["size"])
                guard size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                let entryID = aliasSyncRoot && directory && id == "0" ? Self.syncRoot : id
                var entry = CloudFileEntry(id: entryID, name: name, size: size, isDirectory: directory, token: nil)
                if let hash = ContentHash.parse(string(file["md5"]), algorithm: .md5) {
                    entry.contentHashes = [hash]
                }
                entries.append(entry)
            }
            if let count = integer(list["count"]), count >= 0 {
                if entries.count >= count { return entries }
                guard !(folders.isEmpty && files.isEmpty) else { throw CloudError.invalidResponse }
            } else if folders.count + files.count < 60 {
                return entries
            }
        }
        throw CloudError.requestFailed("天翼云盘目录超过可读取的页数。")
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let access = try await token(for: share)
        let entries = try await list(share: share, token: access, directory: directory)
        guard let file = entries.first(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("天翼分享文件不存在或无法访问。")
        }
        guard file.size != nil else {
            throw CloudError.requestFailed("天翼分享文件缺少大小，无法安全匹配转存副本。")
        }
        return CloudShareSource(shareID: share.id, fileID: fileID, shareToken: access,
                                fileToken: share.passcode, directoryID: directory,
                                fileName: file.name, fileSize: file.size)
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        throw CloudError.requestFailed("天翼分享文件通过转存下载。")
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil,
              let result = try await request("open/file/createFolder",
                                             form: ["parentFolderId": "-11", "folderName": name]) as? [String: Any],
              let id = string(result["id"]) ?? string((result["data"] as? [String: Any])?["id"]),
              tianyiID(id), id != "0", id != "-11" else { throw CloudError.invalidResponse }
        return id
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        throw CloudError.requestFailed("缺少天翼临时目录信息，未发起转存。")
    }

    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String {
        guard directoryName.hasPrefix("Kiki-"), UUID(uuidString: String(directoryName.dropFirst(5))) != nil,
              tianyiID(directoryID), directoryID != "0", directoryID != source.fileID,
              tianyiID(source.fileID), let name = source.fileName, !name.isEmpty,
              let size = source.fileSize, size >= 0, let data = source.shareToken.data(using: .utf8) else {
            throw CloudError.requestFailed("天翼转存缺少匹配信息，未发起转存。")
        }
        let share = try JSONDecoder().decode(TianyiShareToken.self, from: data)
        guard share.code == source.shareID, share.passcode == source.fileToken,
              tianyiID(share.shareID) else { throw CloudError.invalidResponse }
        try await verifyDirectory(directoryID, name: directoryName)
        guard try await listDrive(directory: directoryID).isEmpty else {
            throw CloudError.requestFailed("天翼临时目录非空，未发起转存。")
        }
        let info = [["fileId": source.fileID, "fileName": name, "isFolder": 0]] as [[String: Any]]
        let encoded = try JSONSerialization.data(withJSONObject: info)
        guard let json = String(data: encoded, encoding: .utf8),
              let result = try await request("open/batch/createBatchTask",
                                             form: ["type": "SHARE_SAVE", "taskInfos": json,
                                                    "targetFolderId": directoryID, "shareId": share.shareID,
                                                    "copyType": "1"], shareCookie: (share.shareID, share.passcode))
                as? [String: Any],
              let task = string(result["taskId"]), tianyiID(task) else {
            throw CloudError.requestFailed("天翼未确认转存任务，请检查原账号的临时目录。")
        }
        let state = TianyiTransfer(task: task, directory: directoryID, directoryName: directoryName,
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
            if attempt < 7 { try await Task.sleep(nanoseconds: 800_000_000) }
        }
        throw CloudError.requestFailed("无法确认天翼临时目录属于当前任务，请检查原账号。")
    }

    private func waitBatch(_ task: String, type: String) async throws {
        guard tianyiID(task) else { throw CloudError.invalidResponse }
        for _ in 0..<60 {
            try Task.checkCancellation()
            guard let result = try await request("open/batch/checkBatchTask",
                                                 form: ["taskId": task, "type": type]) as? [String: Any],
                  let status = integer(result["taskStatus"]) else { throw CloudError.invalidResponse }
            if status == 4 {
                let failed = result["failedCount"]
                let succeeded = result["successedCount"]
                guard (failed == nil || failed is NSNull || integer(failed) == 0),
                      (succeeded == nil || succeeded is NSNull || integer(succeeded).map({ $0 >= 1 }) == true) else {
                    throw CloudError.requestFailed("天翼任务结果不完整，请检查原账号的临时目录。")
                }
                return
            }
            if [-1, 2, 5].contains(status) {
                throw CloudError.requestFailed("天翼任务失败，请检查原账号的临时目录。")
            }
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        throw CloudError.requestFailed("天翼任务尚未完成，请稍后重试。")
    }

    func transferResult(taskID: String) async throws -> String {
        guard let bytes = taskID.data(using: .utf8) else { throw CloudError.invalidResponse }
        let state = try JSONDecoder().decode(TianyiTransfer.self, from: bytes)
        guard tianyiID(state.task), tianyiID(state.source), tianyiID(state.directory),
              state.directory != state.source, state.directory != "0", state.directoryName.hasPrefix("Kiki-"),
              UUID(uuidString: String(state.directoryName.dropFirst(5))) != nil, !state.name.isEmpty, state.size >= 0
        else { throw CloudError.invalidResponse }
        try await waitBatch(state.task, type: "SHARE_SAVE")
        try await verifyDirectory(state.directory, name: state.directoryName)
        for attempt in 0..<8 {
            let entries = try await listDrive(directory: state.directory)
            guard entries.count <= 1 else {
                throw CloudError.requestFailed("天翼临时目录包含多个项目，无法确认副本。")
            }
            if let copy = entries.first {
                guard !copy.isDirectory, copy.id != state.source, copy.id != state.directory,
                      copy.id != "0", copy.name == state.name, copy.size == state.size else {
                    throw CloudError.requestFailed("天翼临时目录中的文件不匹配，请检查原账号。")
                }
                return copy.id
            }
            if attempt < 7 { try await Task.sleep(nanoseconds: 800_000_000) }
        }
        throw CloudError.requestFailed("天翼转存副本尚未出现，请保留临时目录并稍后重试。")
    }

    func storedLink(fileID: String) async throws -> URL {
        guard tianyiID(fileID), let result = try await request("open/file/getFileDownloadUrl",
                                                               query: ["fileId": fileID, "dt": "1"]) as? [String: Any],
              let raw = result["fileDownloadUrl"] as? String else {
            throw CloudError.requestFailed("天翼云盘未返回有效下载地址。")
        }
        let value = raw.replacingOccurrences(of: "&amp;", with: "&")
        guard var parts = URLComponents(string: value), parts.host != nil,
              parts.user == nil, parts.password == nil, parts.port == nil || parts.port == 443 else {
            throw CloudError.requestFailed("天翼云盘未返回有效下载地址。")
        }
        if parts.scheme?.lowercased() == "http", parts.host?.lowercased() == "download.cloud.189.cn" {
            parts.scheme = "https"
        }
        guard parts.scheme?.lowercased() == "https", let url = parts.url else {
            throw CloudError.requestFailed("天翼云盘未返回有效下载地址。")
        }
        return url
    }

    func alternateStoredLink(fileID: String) async throws -> URL { try await storedLink(fileID: fileID) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("天翼云盘登录信息不可用，请重新登录原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少天翼转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID, tianyiID(directoryID), tianyiID(fileID), tianyiID(sourceID),
              fileID != sourceID, fileID != directoryID, fileID != "0", directoryID != "0" else {
            throw CloudError.requestFailed("天翼副本标识异常，未执行清理。")
        }
        let entries = try await listDrive(directory: directoryID)
        guard entries.count == 1, entries[0].id == fileID, !entries[0].isDirectory else {
            throw CloudError.requestFailed("无法确认天翼副本所属目录，未执行清理。")
        }
        let info = [["fileId": fileID, "fileName": "", "isFolder": 0]] as [[String: Any]]
        let encoded = try JSONSerialization.data(withJSONObject: info)
        guard let json = String(data: encoded, encoding: .utf8),
              let result = try await request("open/batch/createBatchTask",
                                             form: ["type": "DELETE", "taskInfos": json]) as? [String: Any],
              let task = string(result["taskId"]), tianyiID(task) else {
            throw CloudError.requestFailed("天翼清理状态未确认，请检查原账号。")
        }
        try await waitBatch(task, type: "DELETE")
        guard try await !listDrive(directory: directoryID).contains(where: { $0.id == fileID }) else {
            throw CloudError.requestFailed("天翼副本清理状态未确认，请检查原账号。")
        }
    }
}
