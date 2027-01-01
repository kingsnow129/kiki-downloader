import Foundation

struct PikPakProvider: CloudProviderDefinition {
    let kind = CloudProvider.pikpak
    let title = "PikPak"
    let domain = "mypikpak.com"
    let webHost = "mypikpak.com"
    let apiHost = "api-drive.mypikpak.com"
    let product = "web"
    let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/127.0.0.0 Safari/537.36"

    func shareID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == webHost,
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "s", validPikPakID(parts[2]) else { return nil }
        return parts[2]
    }

    func shareURL(id: String) -> String { "https://mypikpak.com/s/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try PikPakDriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await PikPakDriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        throw CloudError.requestFailed("请在 PikPak 登录网页中验证账号。")
    }
}

private func validPikPakID(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy {
        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
    }
}

private struct PikPakTransfer: Codable {
    let task: String?
    let source: String
    let directory: String
    let copied: String?
    let completed: Bool?
    let directoryName: String?
    let sourceName: String?
    let sourceSize: Int64?
}

private actor PikPakShareTokens {
    private var tokens: [String: String] = [:]
    func set(_ token: String, for id: String) { tokens[id] = token }
    func get(_ id: String) -> String? { tokens[id] }
}

private actor PikPakCredentials {
    private var value: PikPakCredential?
    init(_ value: PikPakCredential?) { self.value = value }
    func current() -> PikPakCredential? { value }
    func update(_ credential: PikPakCredential, replacing expected: PikPakCredential) -> PikPakCredential? {
        if value == expected { value = credential }
        return value
    }
}

private struct PikPakAuthenticationError: LocalizedError {
    var errorDescription: String? { "PikPak 登录信息已失效，请重新登录原账号。" }
}

final class PikPakDriveService: CloudDriveService {
    static let webClientID = "YUMx5nI8ZU8Ap8pm"
    private let credentials: PikPakCredentials
    private let accountID: String?
    private let deviceID: String
    private let session: URLSession
    private let shareTokens = PikPakShareTokens()

    init(account: CloudAccount, configuration: URLSessionConfiguration = .ephemeral) throws {
        guard account.cloud == .pikpak, let credential = account.pikPakCredential,
              validPikPakID(credential.userID), !credential.accessToken.isEmpty,
              !credential.deviceID.isEmpty else {
            throw CloudError.requestFailed("PikPak 凭证不可用，请重新登录原账号。")
        }
        credentials = PikPakCredentials(credential)
        accountID = account.id
        deviceID = credential.deviceID
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    init(guest configuration: URLSessionConfiguration = .ephemeral) {
        credentials = PikPakCredentials(nil)
        accountID = nil
        deviceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func request(host: String = "api-drive.mypikpak.com", path: String, query: [String: String] = [:],
                         body: [String: Any]? = nil, guest: Bool = false,
                         allowRenewal: Bool = true) async throws -> [String: Any] {
        let credential = await credentials.current()
        do {
            return try await performRequest(host: host, path: path, query: query, body: body,
                                            guest: guest, credential: credential)
        } catch is PikPakAuthenticationError {
            guard allowRenewal, body == nil, let credential, let accountID else {
                throw CloudError.requestFailed("PikPak 登录信息已失效，请重新登录原账号。")
            }
            let account: CloudAccount
            do {
                account = try await PikPakRenewal.renewCurrent(accountID: accountID, expected: credential)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw CloudError.requestFailed("PikPak 自动续期失败：\(error.localizedDescription)")
            }
            guard account.id == accountID, account.cloud == .pikpak,
                  let renewed = account.pikPakCredential, renewed.userID == credential.userID,
                  renewed.deviceID == credential.deviceID, renewed.refreshPending != true,
                  let current = await credentials.update(renewed, replacing: credential) else {
                throw CloudError.requestFailed("PikPak 账号或设备已变更，请重新登录原账号。")
            }
            return try await performRequest(host: host, path: path, query: query, body: body,
                                            guest: guest, credential: current)
        }
    }

    private func performRequest(host: String, path: String, query: [String: String],
                                body: [String: Any]?, guest: Bool,
                                credential: PikPakCredential?) async throws -> [String: Any] {
        guard host == "api-drive.mypikpak.com" || host == "user.mypikpak.com",
              guest || credential != nil else {
            throw CloudError.requestFailed("请先登录 PikPak 账号。")
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw CloudError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue(PikPakProvider().userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://mypikpak.com", forHTTPHeaderField: "Origin")
        request.setValue("https://mypikpak.com/", forHTTPHeaderField: "Referer")
        request.setValue(Self.webClientID, forHTTPHeaderField: "X-Client-Id")
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue("8.1.4", forHTTPHeaderField: "X-Sdk-Version")
        request.setValue("301", forHTTPHeaderField: "X-Protocol-Version")
        if let credential {
            request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(credential.captchaToken, forHTTPHeaderField: "X-Captcha-Token")
        }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        if http.statusCode == 429 { throw RateLimitError.from(http) }
        let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = result?["error"] as? String ?? ""
        if error.contains("captcha") {
            throw CloudError.requestFailed("PikPak 要求安全验证，请在网页完成验证后重新登录原账号。")
        }
        if http.statusCode == 401 || error == "unauthenticated" || error == "invalid_grant" {
            throw PikPakAuthenticationError()
        }
        guard (200..<300).contains(http.statusCode) else { throw CloudServiceError.http(http.statusCode, nil) }
        guard let result, error.isEmpty else { throw CloudError.invalidResponse }
        return result
    }

    func verify() async throws {
        guard let credential = await credentials.current() else { throw CloudError.invalidResponse }
        let result = try await request(host: "user.mypikpak.com", path: "/v1/user/me", allowRenewal: false)
        guard (result["sub"] as? String ?? result["user_id"] as? String) == credential.userID else {
            throw CloudError.requestFailed("无法确认 PikPak 登录账号，请重新登录。")
        }
    }

    func capacity() async throws -> CloudCapacity {
        let result = try await request(path: "/drive/v1/about")
        guard let quota = result["quota"] as? [String: Any],
              let used = number(quota["usage"]), let total = number(quota["limit"]),
              used >= 0, total > 0 else { throw CloudError.invalidResponse }
        return CloudCapacity(used: used, total: total)
    }

    private func number(_ value: Any?) -> Int64? {
        if let value = value as? String { return Int64(value) }
        return (value as? NSNumber)?.int64Value
    }

    private func checkShare(_ result: [String: Any]) throws {
        if let status = result["share_status"] as? String, status != "OK" {
            throw CloudError.requestFailed("PikPak 分享不可用或提取码错误，请检查分享链接。")
        }
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .pikpak else { throw CloudError.invalidResponse }
        let result = try await request(path: "/drive/v1/share", query: [
            "share_id": share.id, "pass_code": share.passcode, "limit": "1", "thumbnail_size": "SIZE_SMALL"
        ], guest: true)
        try checkShare(result)
        guard result["files"] is [[String: Any]], let token = result["pass_code_token"] as? String,
              !token.isEmpty else { throw CloudError.requestFailed("PikPak 未返回分享访问凭据。") }
        await shareTokens.set(token, for: share.id)
        return token
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.cloud == .pikpak, !token.isEmpty else { throw CloudError.invalidResponse }
        let ancestors = directory == "0" ? [] : directory.split(separator: "/").map(String.init)
        guard (directory == "0" || (!ancestors.isEmpty && ancestors.joined(separator: "/") == directory)),
              ancestors.count <= 64,
              ancestors.allSatisfy(validPikPakID) else { throw CloudError.invalidResponse }
        let root = ancestors.isEmpty
        var query = ["share_id": share.id, "limit": "100", "thumbnail_size": "SIZE_SMALL"]
        if root {
            query["pass_code"] = share.passcode
        } else {
            query["parent_id"] = ancestors.last
            query["pass_code_token"] = await shareTokens.get(share.id) ?? token
        }
        return try await pages(path: root ? "/drive/v1/share" : "/drive/v1/share/detail",
                               query: query, shareParent: root ? "" : directory, guest: root)
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard directory == "0" || validPikPakID(directory) else { throw CloudError.invalidResponse }
        return try await pages(path: "/drive/v1/files", query: [
            "parent_id": directory == "0" ? "" : directory, "limit": "100",
            "thumbnail_size": "SIZE_SMALL", "with_audit": "false", "filters": "{\"trashed\":{\"eq\":false}}"
        ], shareParent: nil, guest: false)
    }

    private func pages(path: String, query: [String: String], shareParent: String?,
                       guest: Bool) async throws -> [CloudFileEntry] {
        var items: [CloudFileEntry] = []
        var seenIDs = Set<String>()
        var seenPages = Set<String>()
        var cursor = ""
        for _ in 0..<100 {
            var parameters = query
            if !cursor.isEmpty { parameters["page_token"] = cursor }
            let result = try await request(path: path, query: parameters, guest: guest)
            if shareParent != nil { try checkShare(result) }
            if path == "/drive/v1/share", let id = query["share_id"],
               let token = result["pass_code_token"] as? String, !token.isEmpty {
                await shareTokens.set(token, for: id)
            }
            guard let files = result["files"] as? [[String: Any]] else { throw CloudError.invalidResponse }
            for file in files {
                guard let id = file["id"] as? String, validPikPakID(id), seenIDs.insert(id).inserted,
                      let name = file["name"] as? String, !name.isEmpty,
                      let kind = file["kind"] as? String, ["drive#folder", "drive#file"].contains(kind) else {
                    throw CloudError.invalidResponse
                }
                let size = number(file["size"])
                guard size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                let fullID = shareParent.map { $0.isEmpty ? id : $0 + "/" + id } ?? id
                items.append(CloudFileEntry(id: fullID, name: name, size: size,
                                            isDirectory: kind == "drive#folder", token: nil))
            }
            guard let next = result["next_page_token"] as? String, !next.isEmpty else { return items }
            guard seenPages.insert(next).inserted else { throw CloudError.invalidResponse }
            cursor = next
        }
        throw CloudError.requestFailed("PikPak 目录超过可读取的页数。")
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let access = try await token(for: share)
        let files = try await list(share: share, token: access, directory: directory)
        guard let file = files.first(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("PikPak 分享文件不存在或无法访问。")
        }
        return CloudShareSource(shareID: share.id, fileID: fileID,
                                shareToken: await shareTokens.get(share.id) ?? access,
                                fileToken: share.passcode, directoryID: directory,
                                fileName: file.name, fileSize: file.size)
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        throw CloudError.requestFailed("PikPak 分享文件通过转存下载。")
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        let result = try await request(path: "/drive/v1/files", body: [
            "kind": "drive#folder", "name": name, "parent_id": ""
        ])
        let file = result["file"] as? [String: Any] ?? result
        guard let id = file["id"] as? String, validPikPakID(id), id != "0" else { throw CloudError.invalidResponse }
        return id
    }

    private func copiedID(_ result: [String: Any], source: String, directory: String) throws -> String? {
        guard let value = result["params"], !(value is NSNull) else { return nil }
        guard let params = value as? [String: Any] else { throw CloudError.invalidResponse }
        if let detail = params["error_detail"], !(detail is NSNull),
           !(detail is String && (detail as? String)?.isEmpty == true) {
            throw CloudError.requestFailed("PikPak 返回转存错误，请检查原账号的临时目录。")
        }
        guard let value = params["trace_file_ids"], !(value is NSNull) else { return nil }
        guard let trace = value as? String else { throw CloudError.invalidResponse }
        if trace.isEmpty { return nil }
        guard let bytes = trace.data(using: .utf8),
              let mapping = try JSONSerialization.jsonObject(with: bytes) as? [String: String] else {
            throw CloudError.invalidResponse
        }
        if mapping.isEmpty { return nil }
        guard mapping.count == 1, let copy = mapping[source], validPikPakID(copy),
              copy != source, copy != directory, copy != "0" else { throw CloudError.invalidResponse }
        return copy
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        try await beginTransfer(source: source, directoryID: directoryID, checkedDirectoryName: nil)
    }

    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String {
        guard directoryName.hasPrefix("Kiki-"), UUID(uuidString: String(directoryName.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        try await verifyTemporaryDirectory(directoryID, name: directoryName)
        guard try await listDrive(directory: directoryID).isEmpty else {
            throw CloudError.requestFailed("PikPak 临时目录非空，未发起转存，请检查原账号。")
        }
        return try await beginTransfer(source: source, directoryID: directoryID, checkedDirectoryName: directoryName)
    }

    private func verifyTemporaryDirectory(_ id: String, name: String) async throws {
        for attempt in 0..<8 {
            try Task.checkCancellation()
            let root = try await listDrive(directory: "0")
            if let directory = root.first(where: { $0.id == id }) {
                guard directory.name == name, directory.isDirectory else {
                    throw CloudError.requestFailed("无法确认 PikPak 临时目录属于当前任务，请检查原账号。")
                }
                return
            }
            if attempt < 7 { try await Task.sleep(nanoseconds: 750_000_000) }
        }
        throw CloudError.requestFailed("无法确认 PikPak 临时目录属于当前任务，请检查原账号。")
    }

    private func beginTransfer(source: CloudShareSource, directoryID: String,
                               checkedDirectoryName: String?) async throws -> String {
        let segments = source.fileID.split(separator: "/").map(String.init)
        guard validPikPakID(source.shareID), validPikPakID(directoryID), directoryID != "0",
              !source.shareToken.isEmpty, !segments.isEmpty, segments.count <= 65,
              segments.joined(separator: "/") == source.fileID, Set(segments).count == segments.count,
              segments.allSatisfy(validPikPakID), let file = segments.last,
              directoryID != file else { throw CloudError.invalidResponse }
        let result = try await request(path: "/drive/v1/share/restore", body: [
            "share_id": source.shareID, "pass_code_token": source.shareToken, "file_ids": [file],
            "ancestor_ids": Array(segments.dropLast()), "parent_id": directoryID, "specify_parent_id": true,
            "params": ["trace_file_ids": file]
        ])
        try checkShare(result)
        let task = result["restore_task_id"] as? String
        let copy = try copiedID(result, source: file, directory: directoryID)
        let completed = result["restore_status"] as? String == "RESTORE_COMPLETE"
        guard task.map(validPikPakID) ?? true, task != nil || completed else {
            throw CloudError.requestFailed("PikPak 未确认转存任务，请检查原账号的临时目录。")
        }
        let state = PikPakTransfer(task: task, source: file, directory: directoryID, copied: copy,
                                   completed: completed, directoryName: checkedDirectoryName,
                                   sourceName: source.fileName, sourceSize: source.fileSize)
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    func transferResult(taskID: String) async throws -> String {
        guard let data = taskID.data(using: .utf8) else { throw CloudError.invalidResponse }
        let state = try JSONDecoder().decode(PikPakTransfer.self, from: data)
        guard validPikPakID(state.source), validPikPakID(state.directory), state.directory != "0" else {
            throw CloudError.invalidResponse
        }
        var copy = state.copied
        if let task = state.task {
            guard validPikPakID(task) else { throw CloudError.invalidResponse }
            var completed = false
            for _ in 0..<30 {
                try Task.checkCancellation()
                let result = try await request(path: "/drive/v1/tasks/" + task)
                switch result["phase"] as? String {
                case "PHASE_TYPE_COMPLETE":
                    if let mapped = try copiedID(result, source: state.source, directory: state.directory) {
                        guard copy == nil || copy == mapped else { throw CloudError.invalidResponse }
                        copy = mapped
                    }
                    completed = true
                case "PHASE_TYPE_ERROR", "PHASE_TYPE_CANCELED":
                    throw CloudError.requestFailed("PikPak 转存失败，请检查原账号的临时目录。")
                default: break
                }
                if completed { break }
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard completed else { throw CloudError.requestFailed("PikPak 转存尚未完成，请稍后重试。") }
        } else if state.completed != true, state.task == nil, copy == nil {
            throw CloudError.requestFailed("PikPak 转存完成状态未确认，请检查原账号的临时目录。")
        }
        let matchedByName = copy == nil
        if copy == nil {
            copy = try await matchingCopy(state)
        }
        guard let copy, validPikPakID(copy), copy != state.source, copy != state.directory, copy != "0" else {
            throw CloudError.requestFailed("PikPak 未明确返回副本标识，请检查原账号的临时目录。")
        }
        let file = try await fileDetails(copy)
        guard file["id"] as? String == copy, file["parent_id"] as? String == state.directory,
              file["kind"] as? String == "drive#file", file["trashed"] as? Bool == false else {
            throw CloudError.requestFailed("无法确认 PikPak 副本所属目录，请检查原账号。")
        }
        if matchedByName {
            guard file["name"] as? String == state.sourceName, let size = state.sourceSize,
                  number(file["size"]) == size else {
                throw CloudError.requestFailed("PikPak 副本信息与源文件不一致，请检查原账号。")
            }
        }
        return copy
    }

    private func matchingCopy(_ state: PikPakTransfer) async throws -> String {
        guard let name = state.sourceName, !name.isEmpty, let size = state.sourceSize, size >= 0,
              let directoryName = state.directoryName, directoryName.hasPrefix("Kiki-"),
              UUID(uuidString: String(directoryName.dropFirst(5))) != nil else {
            throw CloudError.requestFailed("PikPak 未返回副本映射，缺少匹配信息，请检查原账号的临时目录。")
        }
        try await verifyTemporaryDirectory(state.directory, name: directoryName)
        for attempt in 0..<8 {
            try Task.checkCancellation()
            let files = try await listDrive(directory: state.directory)
            if files.count > 1 {
                throw CloudError.requestFailed("PikPak 临时目录包含多个项目，无法确认副本，请检查原账号。")
            }
            if let file = files.first {
                guard !file.isDirectory, file.name == name, file.size == size,
                      file.id != state.source, file.id != state.directory, file.id != "0" else {
                    throw CloudError.requestFailed("PikPak 临时目录中的文件不匹配，请检查原账号。")
                }
                return file.id
            }
            if attempt < 7 { try await Task.sleep(nanoseconds: 750_000_000) }
        }
        throw CloudError.requestFailed("PikPak 转存副本尚未出现，请保留临时目录并稍后重试。")
    }

    private func fileDetails(_ fileID: String) async throws -> [String: Any] {
        guard validPikPakID(fileID), fileID != "0" else { throw CloudError.invalidResponse }
        let result = try await request(path: "/drive/v1/files/" + fileID, query: ["thumbnail_size": "SIZE_SMALL"])
        guard result["id"] as? String == fileID else { throw CloudError.invalidResponse }
        return result
    }

    func storedLink(fileID: String) async throws -> URL {
        let result = try await fileDetails(fileID)
        let links = result["links"] as? [String: Any]
        let binary = links?["application/octet-stream"] as? [String: Any]
        guard let raw = binary?["url"] as? String ?? result["web_content_link"] as? String,
              let url = URL(string: raw), url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw CloudError.requestFailed("PikPak 未返回有效下载地址。")
        }
        return url
    }

    func alternateStoredLink(fileID: String) async throws -> URL { try await storedLink(fileID: fileID) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("PikPak 凭证不可用，请重新登录原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        let source = sourceID.split(separator: "/").last.map(String.init) ?? ""
        guard let directoryID, validPikPakID(directoryID), directoryID != "0",
              validPikPakID(source), validPikPakID(fileID), fileID != "0",
              fileID != source, fileID != directoryID, directoryID != source else {
            throw CloudError.requestFailed("PikPak 副本标识异常，未执行清理。")
        }
        let file = try await fileDetails(fileID)
        guard file["id"] as? String == fileID, file["parent_id"] as? String == directoryID,
              file["kind"] as? String == "drive#file", file["trashed"] as? Bool == false else {
            throw CloudError.requestFailed("无法确认 PikPak 副本所属目录，未执行清理。")
        }
        _ = try await request(path: "/drive/v1/files:batchTrash", body: ["ids": [fileID]])
        guard try await !listDrive(directory: directoryID).contains(where: { $0.id == fileID }) else {
            throw CloudError.requestFailed("PikPak 副本清理状态未确认，请检查原账号。")
        }
    }
}
