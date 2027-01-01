import Foundation

enum AliyunTransferSubmission {
    case copied(fileID: String)
    case pending(taskID: String)
}

private struct AliyunDeviceSessionResponse: Decodable {
    let result: Bool
}

private struct AliyunBatchResponse: Decodable {
    struct Reply: Decodable {
        struct Body: Decodable {
            let fileID: String?
            let taskID: String?
            enum CodingKeys: String, CodingKey { case fileID = "file_id", taskID = "async_task_id" }
        }
        let id: String
        let status: Int
        let body: Body?
    }
    let responses: [Reply]
}

private struct AliyunTaskResponse: Decodable {
    let state: String
    let fileID: String?
    enum CodingKeys: String, CodingKey { case state, fileID = "file_id" }
}

private struct AliyunCreatedFolder: Decodable {
    let fileID: String
    enum CodingKeys: String, CodingKey { case fileID = "file_id" }
}

private struct AliyunDownloadResponse: Decodable {
    let url: String?
    let cdnURL: String?
    let internalURL: String?
    enum CodingKeys: String, CodingKey { case url, cdnURL = "cdn_url", internalURL = "internal_url" }
}

private struct AliyunDrivePage: Decodable {
    struct Entry: Decodable {
        let fileID: String
        let name: String
        let type: String
        let size: Int64?
        let contentHash: String?
        let contentHashName: String?
        enum CodingKeys: String, CodingKey {
            case fileID = "file_id", name, type, size
            case contentHash = "content_hash", contentHashName = "content_hash_name"
        }
    }
    let items: [Entry]
    let nextMarker: String?
    enum CodingKeys: String, CodingKey { case items, nextMarker = "next_marker" }
}

private struct AliyunSpaceResponse: Decodable {
    struct Space: Decodable {
        let used: Int64
        let total: Int64
        enum CodingKeys: String, CodingKey { case used = "used_size", total = "total_size" }
    }
    let space: Space
    enum CodingKeys: String, CodingKey { case space = "personal_space_info" }
}

private struct AliyunDeletionResponse: Decodable {
    let code: String?
    let success: Bool?
}

actor AliyunTransferClient {
    private var account: AliyunLoginResult
    private let deviceID: String
    private let signedDevice: AliyunDeviceSignature
    private let session: URLSession
    private let renewCredential: (String, String) async throws -> CloudAccount
    private var deviceExpiresAt = Date.distantPast
    private var deviceSessionTask: Task<Void, Error>?

    init(account: AliyunLoginResult, deviceID: String, privateKey: Data,
         configuration: URLSessionConfiguration = .ephemeral,
         renewCredential: @escaping (String, String) async throws -> CloudAccount = {
             try await AliyunRenewal.renewCurrent(accountID: $0, previousToken: $1)
         }) throws {
        guard !deviceID.isEmpty else { throw CloudError.invalidResponse }
        self.account = account
        self.deviceID = deviceID
        self.renewCredential = renewCredential
        signedDevice = try AliyunDeviceSignature.sign(privateKey: privateKey, deviceID: deviceID, userID: account.userID)
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private var driveID: String { account.resourceDriveID ?? account.defaultDriveID }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil,
              !driveID.isEmpty else { throw CloudError.invalidResponse }
        try await ensureDeviceSession()
        try Task.checkCancellation()
        let response: AliyunCreatedFolder = try await request(
            path: "/adrive/v2/file/createWithFolders",
            body: ["drive_id": driveID, "parent_file_id": "root", "name": name,
                   "type": "folder", "check_name_mode": "refuse"]
        )
        guard !response.fileID.isEmpty, response.fileID != "root", response.fileID != "0" else {
            throw CloudError.invalidResponse
        }
        return response.fileID
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard !directory.isEmpty, !driveID.isEmpty else { throw CloudError.invalidResponse }
        try await ensureDeviceSession()
        var files: [CloudFileEntry] = []
        var marker = ""
        var seenMarkers = Set<String>()
        for _ in 0..<200 {
            try Task.checkCancellation()
            let response: AliyunDrivePage = try await request(
                path: "/adrive/v3/file/list",
                body: ["drive_id": driveID, "parent_file_id": directory == "0" ? "root" : directory,
                       "limit": 200, "marker": marker]
            )
            for entry in response.items {
                guard !entry.fileID.isEmpty, !entry.name.isEmpty,
                      entry.type == "file" || entry.type == "folder",
                      entry.size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                var file = CloudFileEntry(id: entry.fileID, name: entry.name, size: entry.size,
                                          isDirectory: entry.type == "folder", token: nil)
                if entry.contentHashName == nil || entry.contentHashName?.uppercased() == "SHA1",
                   let hash = ContentHash.parse(entry.contentHash, algorithm: .sha1) {
                    file.contentHashes = [hash]
                }
                files.append(file)
            }
            guard let next = response.nextMarker, !next.isEmpty else { return files }
            guard seenMarkers.insert(next).inserted else {
                throw CloudError.requestFailed("阿里网盘目录分页异常，请稍后重试。")
            }
            marker = next
        }
        throw CloudError.requestFailed("网盘目录超过可读取的页数，请缩小浏览范围。")
    }

    func capacity() async throws -> CloudCapacity {
        try await ensureDeviceSession()
        let response: AliyunSpaceResponse = try await request(path: "/v2/databox/get_personal_info", body: [:])
        guard response.space.used >= 0, response.space.total > 0 else { throw CloudError.invalidResponse }
        return CloudCapacity(used: response.space.used, total: response.space.total)
    }

    func storedLink(fileID: String) async throws -> URL {
        guard !fileID.isEmpty, fileID != "root", fileID != "0", !driveID.isEmpty else {
            throw CloudError.invalidResponse
        }
        try await ensureDeviceSession()
        let body: [String: Any] = ["drive_id": driveID, "file_id": fileID, "expire_sec": 900]
        let response: AliyunDownloadResponse = try await request(path: "/v2/file/get_download_url", body: body)
        if let url = try downloadURL(from: response) { return url }
        if let region = account.domainID, !region.isEmpty {
            let bytes = Array(region.utf8)
            guard bytes.count <= 63, bytes.first != 45, bytes.last != 45,
                  bytes.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == 45 }) else {
                throw CloudError.requestFailed("阿里网盘区域标识无效，未请求备用下载地址。")
            }
            let alternate: AliyunDownloadResponse = try await request(
                path: "/v2/file/get_download_url", body: body, pdsRegion: region
            )
            if let url = try downloadURL(from: alternate) { return url }
        }
        throw CloudError.requestFailed("阿里网盘未返回下载地址，请稍后重试。")
    }

    private func downloadURL(from response: AliyunDownloadResponse) throws -> URL? {
        let candidates = [response.url, response.cdnURL, response.internalURL].compactMap { $0 }
        for candidate in candidates where !candidate.isEmpty {
            guard let url = URL(string: candidate), url.scheme?.lowercased() == "https",
                  url.host != nil, url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
                throw CloudError.requestFailed("阿里网盘返回了无效的下载地址。")
            }
            return url
        }
        return nil
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String) async throws {
        guard !fileID.isEmpty, fileID != "root", fileID != "0",
              !sourceID.isEmpty, sourceID != "root", sourceID != "0",
              !directoryID.isEmpty, directoryID != "root", directoryID != "0",
              fileID != sourceID, fileID != directoryID, !driveID.isEmpty else {
            throw CloudError.requestFailed("转存文件标识异常，未执行清理。")
        }
        try await ensureDeviceSession()
        try Task.checkCancellation()
        let (data, http) = try await requestData(
            path: "/v2/recyclebin/trash", body: ["drive_id": driveID, "file_id": fileID]
        )
        if http.statusCode == 204, data.isEmpty { return }
        let response: AliyunDeletionResponse
        do {
            response = try JSONDecoder().decode(AliyunDeletionResponse.self, from: data)
        } catch {
            throw CloudError.requestFailed("阿里清理请求的结果无法确认。")
        }
        guard response.code?.isEmpty ?? true, response.success != false else {
            throw CloudError.requestFailed("阿里网盘未确认清理副本，请检查回收站后重试。")
        }
    }

    func submit(shareID: String, shareToken: String, fileID: String,
                driveID: String, directoryID: String) async throws -> AliyunTransferSubmission {
        guard !shareID.isEmpty, !shareToken.isEmpty, !fileID.isEmpty,
              !driveID.isEmpty, driveID == self.driveID,
              !directoryID.isEmpty, directoryID != "root", directoryID != "0", directoryID != fileID else {
            throw CloudError.invalidResponse
        }
        try await ensureDeviceSession()
        try Task.checkCancellation()
        let result: AliyunBatchResponse = try await request(
            path: "/adrive/v4/batch",
            body: ["resource": "file", "requests": [
                ["id": "0", "method": "POST", "url": "/file/copy",
                 "headers": ["Content-Type": "application/json"],
                 "body": ["share_id": shareID, "file_id": fileID, "to_drive_id": driveID,
                          "to_parent_file_id": directoryID, "auto_rename": true]]
            ]],
            shareToken: shareToken
        )
        guard result.responses.count == 1, let reply = result.responses.first, reply.id == "0" else {
            throw CloudError.requestFailed("阿里转存结果不确定，请检查网盘中的临时目录。")
        }
        guard (200..<300).contains(reply.status) else {
            throw CloudError.requestFailed("阿里转存请求失败（HTTP \(reply.status)），请检查临时目录。")
        }
        if let file = reply.body?.fileID, !file.isEmpty {
            guard isSafeCopyID(file, sourceID: fileID, directoryID: directoryID) else {
                throw CloudError.requestFailed("阿里返回的转存文件标识异常，请检查网盘中的临时目录。")
            }
            return .copied(fileID: file)
        }
        if let task = reply.body?.taskID, !task.isEmpty { return .pending(taskID: task) }
        throw CloudError.requestFailed("阿里转存结果不确定，请检查网盘中的临时目录。")
    }

    func result(taskID: String, sourceID: String, directoryID: String) async throws -> AliyunTransferSubmission {
        guard !taskID.isEmpty, !sourceID.isEmpty, !directoryID.isEmpty,
              directoryID != "root", directoryID != "0", directoryID != sourceID else {
            throw CloudError.invalidResponse
        }
        try await ensureDeviceSession()
        let response: AliyunTaskResponse = try await request(
            path: "/v2/async_task/get", body: ["async_task_id": taskID]
        )
        switch response.state.lowercased() {
        case "success", "succeed":
            guard let file = response.fileID, !file.isEmpty else {
                throw CloudError.requestFailed("阿里转存已完成但未返回副本标识，请检查网盘中的临时目录。")
            }
            guard isSafeCopyID(file, sourceID: sourceID, directoryID: directoryID) else {
                throw CloudError.requestFailed("阿里返回的转存文件标识异常，请检查网盘中的临时目录。")
            }
            return .copied(fileID: file)
        case "failed", "fail", "cancelled":
            throw CloudError.requestFailed("阿里转存任务未成功，请检查网盘中的临时目录。")
        case "running", "pending":
            return .pending(taskID: taskID)
        default:
            throw CloudError.requestFailed("阿里转存状态无法确认，请检查网盘中的临时目录。")
        }
    }

    private func isSafeCopyID(_ fileID: String, sourceID: String, directoryID: String) -> Bool {
        !fileID.isEmpty && fileID != "0" && fileID != "root" &&
            fileID != sourceID && fileID != directoryID
    }

    private func ensureDeviceSession() async throws {
        guard Date() >= deviceExpiresAt else { return }
        if let task = deviceSessionTask {
            try await task.value
            return
        }
        let task = Task {
            let response: AliyunDeviceSessionResponse = try await request(
                path: "/users/v1/users/device/create_session",
                body: ["deviceName": "Kiki Downloader", "modelName": "macOS", "pubKey": signedDevice.publicKey]
            )
            guard response.result else { throw CloudError.requestFailed("阿里云盘设备会话创建失败。") }
        }
        deviceSessionTask = task
        do {
            try await task.value
            deviceExpiresAt = Date().addingTimeInterval(24 * 60)
            deviceSessionTask = nil
        } catch {
            deviceSessionTask = nil
            throw error
        }
    }

    private func request<Response: Decodable>(path: String, body: [String: Any],
                                               shareToken: String? = nil, pdsRegion: String? = nil) async throws -> Response {
        let (data, _) = try await requestData(path: path, body: body, shareToken: shareToken, pdsRegion: pdsRegion)
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw CloudError.invalidResponse
        }
    }

    private func requestData(path: String, body: [String: Any],
                             shareToken: String? = nil, pdsRegion: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let host = pdsRegion.map { "\($0).api.aliyunpds.com" } ?? "api.aliyundrive.com"
        guard let url = URL(string: "https://" + host + path) else { throw CloudError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(CloudProvider.aliyun.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(account.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("https://www.aliyundrive.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.aliyundrive.com", forHTTPHeaderField: "Origin")
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        request.setValue(signedDevice.signature, forHTTPHeaderField: "X-Signature")
        request.setValue("client=web,app=adrive,version=v6.8.12", forHTTPHeaderField: "X-Canary")
        request.setValue(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
                         forHTTPHeaderField: "X-Request-Id")
        request.setValue(shareToken, forHTTPHeaderField: "x-share-token")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let token = account.accessToken
        var (data, response) = try await session.diagnosticData(for: request)
        guard var http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        let safeReads = ["/users/v1/users/device/create_session", "/v2/file/get_download_url",
                         "/adrive/v3/file/list", "/v2/databox/get_personal_info", "/v2/async_task/get"]
        if http.statusCode == 401, safeReads.contains(path) {
            let renewed: CloudAccount
            do {
                renewed = try await renewCredential("aliyun:" + account.userID, token)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw CloudError.requestFailed("阿里请求被拒绝（HTTP 401），自动续期失败：\(error.localizedDescription)")
            }
            try Task.checkCancellation()
            guard renewed.cloud == .aliyun, renewed.id == "aliyun:" + account.userID,
                  let credential = renewed.aliyunCredential, credential.userID == account.userID,
                  credential.deviceID == deviceID,
                  (credential.resourceDriveID ?? credential.defaultDriveID) == driveID else {
                throw CloudError.requestFailed("阿里续期账号或设备不匹配，未重试请求。")
            }
            let renewedSignature = try AliyunDeviceSignature.sign(privateKey: credential.devicePrivateKey,
                                                                    deviceID: deviceID, userID: credential.userID)
            guard renewedSignature.publicKey == signedDevice.publicKey else {
                throw CloudError.requestFailed("阿里续期设备不匹配，未重试请求。")
            }
            account = AliyunLoginResult(userID: credential.userID, name: renewed.name,
                                        accessToken: credential.accessToken, defaultDriveID: credential.defaultDriveID,
                                        resourceDriveID: credential.resourceDriveID, domainID: credential.domainID)
            request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
            (data, response) = try await session.diagnosticData(for: request)
            guard let retried = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
            http = retried
        }
        if http.statusCode == 429 { throw RateLimitError.from(http) }
        if http.statusCode == 401 {
            throw CloudError.requestFailed("阿里网盘请求被拒绝（HTTP 401），登录凭证可能已失效，请重新登录创建任务的原账号。")
        }
        if http.statusCode == 403 {
            throw CloudError.requestFailed("阿里网盘请求被拒绝（HTTP 403），请检查原账号登录状态和文件访问权限。")
        }
        if path == "/v2/recyclebin/trash", http.statusCode == 404,
           let error = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           error["code"] as? String == "NotFound.FileId" {
            throw CloudError.requestFailed("阿里云盘找不到该副本（HTTP 404），可能已被移入回收站。核实副本已移除后，可点「确认已清理」。")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudError.requestFailed("阿里网盘请求失败（HTTP \(http.statusCode)）。")
        }
        return (data, http)
    }
}
