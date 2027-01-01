import Foundation

private struct CommonCloudResponse<T: Decodable>: Decodable {
    struct Metadata: Decodable {
        let total: Int?
        enum CodingKeys: String, CodingKey { case total = "_total" }
    }
    let code: Int
    let message: String?
    let data: T?
    let metadata: Metadata?
}

private struct CommonCloudShareToken: Decodable { let stoken: String }
private struct CommonCloudShareListing: Decodable { let list: [CloudFileEntry] }
private struct CommonCloudUCShareListing: Decodable {
    let detailInfo: CommonCloudShareListing
    enum CodingKeys: String, CodingKey { case detailInfo = "detail_info" }
}
private struct CommonCloudUCTransferListing: Decodable {
    let list: [CloudFileEntry]
    private enum CodingKeys: String, CodingKey { case list, detailInfo = "detail_info" }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.list) {
            list = try container.decode([CloudFileEntry].self, forKey: .list)
        } else {
            list = try container.decode(CommonCloudShareListing.self, forKey: .detailInfo).list
        }
    }
}
private struct CommonCloudDeletion: Decodable {
    let taskID: String?
    private enum CodingKeys: String, CodingKey { case taskID = "task_id" }
    init(from decoder: Decoder) throws {
        guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
            taskID = nil
            return
        }
        taskID = try container.decodeIfPresent(String.self, forKey: .taskID)
    }
}
private struct CommonCloudDownload: Decodable {
    let fid: String?
    let url: URL?
    let md5: String?
    let sha1: String?
    let sha256: String?
    let fileMD5: String?
    let fileSHA1: String?
    let fileSHA256: String?
    enum CodingKeys: String, CodingKey {
        case fid, md5, sha1, sha256, url = "download_url"
        case fileMD5 = "file_md5", fileSHA1 = "file_sha1", fileSHA256 = "file_sha256"
    }

    var hashes: [ContentHash] {
        [
            ContentHash.parse(sha256, algorithm: .sha256),
            ContentHash.parse(fileSHA256, algorithm: .sha256),
            ContentHash.parse(sha1, algorithm: .sha1),
            ContentHash.parse(fileSHA1, algorithm: .sha1),
            ContentHash.parse(md5, algorithm: .md5),
            ContentHash.parse(fileMD5, algorithm: .md5)
        ].compactMap { $0 }
    }
}
private struct CommonCloudDownloadPayload: Decodable {
    let links: [CommonCloudDownload]
    private enum CodingKeys: String, CodingKey { case list, files }

    init(from decoder: Decoder) throws {
        if let values = try? decoder.singleValueContainer().decode([CommonCloudDownload].self) {
            links = values
        } else {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            if let list = try values.decodeIfPresent([CommonCloudDownload].self, forKey: .list) {
                links = list
            } else if let files = try values.decodeIfPresent([CommonCloudDownload].self, forKey: .files) {
                links = files
            } else {
                links = [try CommonCloudDownload(from: decoder)]
            }
        }
    }
}
private struct CommonCloudCreatedDirectory: Decodable { let fid: String }
private struct CommonCloudPathEntry: Decodable {
    let path: String
    let fid: String
    enum CodingKeys: String, CodingKey { case path = "file_path", fid }
}
private struct CommonCloudSaveTask: Decodable {
    let id: String
    enum CodingKeys: String, CodingKey { case id = "task_id" }
}
private struct CommonCloudSaveStatus: Decodable {
    struct Result: Decodable {
        let ids: [String]?
        enum CodingKeys: String, CodingKey { case ids = "save_as_top_fids" }
    }
    let status: Int
    let failedCode: Int?
    let message: String?
    let result: Result?
    enum CodingKeys: String, CodingKey {
        case status, message
        case failedCode = "failed_code", result = "save_as"
    }
}
private struct CommonCloudStatus: Decodable {
    let code: Int
    let message: String?
    let msg: String?
    let status: Int?
}

private struct CommonCloudHTTPErrorBody: Decodable {
    let code: Int?
    let message: String?
    let msg: String?
}

struct CommonCloudDriveService: CloudDriveService {
    private let session: CommonCloudSession
    private let hashStore = DownloadHashStore()
    private let account: CloudAccount?
    private let provider: any CommonCloudProviderDefinition

    init(account: CloudAccount, configuration: URLSessionConfiguration,
         provider: any CommonCloudProviderDefinition) throws {
        guard account.cloud == provider.kind else {
            throw CloudError.requestFailed("网盘账号与服务类型不匹配。")
        }
        self.account = account
        self.provider = provider
        session = try CommonCloudSession(account: account, configuration: configuration)
    }

    init(guest provider: any CommonCloudProviderDefinition, configuration: URLSessionConfiguration) throws {
        account = nil
        self.provider = provider
        session = try CommonCloudSession(guest: provider, configuration: configuration)
    }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        guard let account else {
            throw CloudError.requestFailed("访客会话无法刷新账号凭证，请先登录\(provider.title)账号。")
        }
        return CloudAccount(id: account.id, name: account.name, cookies: try await session.refreshCookies(for: downloadURL),
                            provider: account.provider)
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == provider.kind else {
            throw CloudError.requestFailed("分享链接与当前网盘账号不匹配。")
        }
        let result: CommonCloudResponse<CommonCloudShareToken> = try await request(
            path: "share/sharepage/token", body: ["pwd_id": share.id, "passcode": share.passcode]
        )
        guard let token = result.data?.stoken, !token.isEmpty else {
            throw CloudError.requestFailed("\(provider.title)获取分享凭证失败：响应中没有有效的分享凭证。")
        }
        return token
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.cloud == provider.kind else {
            throw CloudError.requestFailed("分享链接与当前网盘账号不匹配。")
        }
        if provider.kind == .uc {
            return try await listUCShare(share, directory: directory)
        }
        return try await listPages(path: provider.shareListPath, query: [
            "pwd_id": share.id, "stoken": token, "pdir_fid": directory,
            "force": "0", "_fetch_banner": "0", "_fetch_share": "0",
            "_sort": "file_type:asc,updated_at:desc", "ver": "2",
            "fetch_share_full_path": "0"
        ], limitMessage: "分享目录超过可读取的页数，请缩小浏览范围。",
                         post: provider.shareListUsesPost)
    }

    private func listUCShare(_ share: CloudShareReference, directory: String) async throws -> [CloudFileEntry] {
        var files: [CloudFileEntry] = []
        for page in 1...200 {
            try Task.checkCancellation()
            var body: [String: Any] = [
                "pwd_id": share.id, "passcode": share.passcode, "force": 0,
                "page": page, "size": 50, "fetch_banner": 1, "fetch_share": 1,
                "fetch_total": 1, "sort": "file_type:asc,file_name:asc",
                "banner_platform": "other", "web_platform": "windows", "fetch_error_background": 1
            ]
            if directory != "0" { body["pdir_fid"] = directory }
            let result: CommonCloudResponse<CommonCloudUCShareListing> = try await request(
                path: provider.shareListPath, query: ["ve": "2.5.20"], body: body
            )
            guard let pageFiles = result.data?.detailInfo.list else {
                throw CloudError.requestFailed("UC读取分享列表失败：响应中没有文件列表。")
            }
            files.append(contentsOf: pageFiles)
            if let total = result.metadata?.total {
                guard total >= 0 else { throw CloudError.invalidResponse }
                if total == 0 {
                    if pageFiles.count < 50 { return files }
                    continue
                }
                if files.count >= total { return files }
                guard !pageFiles.isEmpty else {
                    throw CloudError.requestFailed("UC返回的目录数量不一致：已读取 \(files.count) 项，服务端报告 \(total) 项。文件可能被过滤或目录已变化，请刷新后重试。")
                }
            } else if pageFiles.count < 50 {
                return files
            }
        }
        throw CloudError.requestFailed("分享目录超过可读取的页数，请缩小浏览范围。")
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard !directory.isEmpty else { throw CloudError.invalidResponse }
        return try await listPages(path: "file/sort", query: [
            "uc_param_str": "", "pdir_fid": directory, "_fetch_sub_dirs": "0",
            "_sort": "file_type:asc,updated_at:desc", "_fetch_full_path": "0",
            "fetch_all_file": "1", "fetch_risk_file_name": "1"
        ], limitMessage: "网盘目录超过可读取的页数，请缩小浏览范围。")
    }

    private func listPages(path: String, query: [String: String], limitMessage: String,
                           post: Bool = false) async throws -> [CloudFileEntry] {
        var files: [CloudFileEntry] = []
        var page = 1
        while page <= 200 {
            try Task.checkCancellation()
            let parameters = query.merging(["_page": String(page), "_size": "50", "_fetch_total": "1"]) { _, new in new }
            var body: [String: Any]? = post ? parameters : nil
            if post {
                for key in ["_page", "_size"] {
                    if let value = parameters[key], let number = Int(value) { body?[key] = number }
                }
            }
            let result: CommonCloudResponse<CommonCloudShareListing> = try await request(
                path: path, query: parameters, body: body
            )
            guard let pageFiles = result.data?.list else {
                throw CloudError.requestFailed("\(provider.title)读取目录失败：响应中没有文件列表。")
            }
            files.append(contentsOf: pageFiles)
            if let total = result.metadata?.total {
                guard total >= 0 else { throw CloudError.invalidResponse }
                if total > 0 {
                    if files.count >= total { return files }
                    guard !pageFiles.isEmpty else {
                        throw CloudError.requestFailed(
                            "\(provider.title)返回的目录数量不一致：已读取 \(files.count) 项，服务端报告 \(total) 项。文件可能被过滤或目录已变化，请刷新后重试。"
                        )
                    }
                } else if pageFiles.count < 50 {
                    return files
                }
            } else if pageFiles.count < 50 {
                return files
            }
            page += 1
        }
        throw CloudError.requestFailed(limitMessage)
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let shareToken = try await token(for: share)
        let entries = try await (provider.kind == .uc
            ? listUCTransferShare(share, token: shareToken, directory: directory)
            : list(share: share, token: shareToken, directory: directory))
        guard let entry = entries.first(where: { $0.id == fileID && !$0.isDirectory }),
              let fileToken = entry.token, !fileToken.isEmpty else {
            throw CloudError.requestFailed("分享文件已不存在或无法访问，请重新解析分享。")
        }
        return CloudShareSource(shareID: share.id, fileID: fileID,
                                shareToken: shareToken, fileToken: fileToken, directoryID: directory)
    }

    private func listUCTransferShare(_ share: CloudShareReference, token: String,
                                     directory: String) async throws -> [CloudFileEntry] {
        var files: [CloudFileEntry] = []
        for page in 1...200 {
            try Task.checkCancellation()
            let result: CommonCloudResponse<CommonCloudUCTransferListing> = try await request(
                path: "transfer_share/detail",
                query: ["entry": "ft", "pwd_id": share.id, "stoken": token, "pdir_fid": directory,
                        "fetch_file_list": "1", "passcode": "", "_page": String(page), "_size": "50",
                        "_fetch_total": "1", "_fetch_task": "1", "_fetch_share": "1", "_sort": ""]
            )
            guard let pageFiles = result.data?.list else {
                throw CloudError.requestFailed("UC读取下载文件列表失败：响应中没有文件列表。")
            }
            files.append(contentsOf: pageFiles)
            if let total = result.metadata?.total {
                guard total >= 0 else { throw CloudError.invalidResponse }
                if total > 0 {
                    if files.count >= total { return files }
                    guard !pageFiles.isEmpty else {
                        throw CloudError.requestFailed("UC返回的下载文件列表不完整，请刷新后重试。")
                    }
                    continue
                }
            }
            if pageFiles.count < 50 { return files }
        }
        throw CloudError.requestFailed("分享目录超过可读取的页数，请缩小浏览范围。")
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        let result: CommonCloudResponse<CommonCloudDownloadPayload> = try await request(
            path: "file/download", query: ["entry": "ft"],
            body: ["fids": [source.fileID], "fids_token": [source.fileToken],
                   "pwd_id": source.shareID, "stoken": source.shareToken]
        )
        return try await downloadURL(result.data?.links, fileID: source.fileID)
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        let result: CommonCloudResponse<CommonCloudCreatedDirectory> = try await request(
            path: "file", query: ["uc_param_str": ""],
            body: ["pdir_fid": "0", "file_name": "", "dir_path": "/" + name, "dir_init_lock": false]
        )
        guard let id = result.data?.fid, !id.isEmpty, id != "0" else { throw CloudError.invalidResponse }
        return id
    }

    func sharedTemporaryDirectory(name: String) async throws -> String {
        let path = "/" + name
        let result: CommonCloudResponse<[CommonCloudPathEntry]> = try await request(
            path: "file/info/path_list", body: ["file_path": [path], "namespace": "0"]
        )
        guard let entries = result.data, entries.allSatisfy({ $0.path == path }),
              entries.count <= 1 else { throw CloudError.invalidResponse }
        let id: String
        if let entry = entries.first {
            id = entry.fid
        } else {
            id = try await createTemporaryDirectory(name: name)
        }
        guard !id.isEmpty, id != "0", id != "root" else { throw CloudError.invalidResponse }
        let root = try await listDrive(directory: "0")
        guard root.contains(where: { $0.id == id && $0.name == name && $0.isDirectory }) else {
            throw CloudError.requestFailed("无法确认\(provider.title)共享中转目录的位置和名称，请检查网盘。")
        }
        return id
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        let result: CommonCloudResponse<CommonCloudSaveTask> = try await request(
            path: "share/sharepage/save",
            body: ["fid_list": [source.fileID], "fid_token_list": [source.fileToken],
                   "to_pdir_fid": directoryID, "pwd_id": source.shareID, "stoken": source.shareToken,
                   "pdir_fid": provider.kind == .uc ? source.directoryID : "0", "scene": "link"]
        )
        guard let id = result.data?.id, !id.isEmpty else { throw CloudError.invalidResponse }
        return id
    }

    func transferResult(taskID: String) async throws -> String {
        let status = try await waitForTask(taskID: taskID)
        guard let ids = status.result?.ids, ids.count == 1, !ids[0].isEmpty else {
            throw CloudError.invalidResponse
        }
        return ids[0]
    }

    private func waitForTask(taskID: String) async throws -> CommonCloudSaveStatus {
        for retry in 0..<120 {
            try Task.checkCancellation()
            let result: CommonCloudResponse<CommonCloudSaveStatus> = try await request(
                path: "task", query: ["task_id": taskID, "retry_index": String(retry)]
            )
            guard let status = result.data else { throw CloudError.invalidResponse }
            if status.status == 2 { return status }
            if status.status < 0 || (status.failedCode ?? 0) != 0 {
                throw CloudServiceError.transferFailed(status.failedCode ?? status.status, status.message)
            }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        throw CloudError.requestFailed("\(provider.title)操作尚未完成，请稍后重试。")
    }

    func storedLink(fileID: String) async throws -> URL {
        do {
            return try await storedLink(fileID: fileID, query: ["uc_param_str": ""])
        } catch let error as CloudServiceError {
            guard case let .http(status, code, hint) = error, status == 400, hint == nil,
                  code.map({ ![23017, 23018, 32003].contains($0) }) ?? true else { throw error }
            return try await storedLink(fileID: fileID, query: ["uc_param_str": "", "entry": "ft"])
        }
    }

    func alternateStoredLink(fileID: String) async throws -> URL {
        try await storedLink(fileID: fileID, query: ["uc_param_str": "", "entry": "ft"])
    }

    private func storedLink(fileID: String, query: [String: String]) async throws -> URL {
        let result: CommonCloudResponse<CommonCloudDownloadPayload> = try await request(
            path: "file/download", query: query, body: ["fids": [fileID]]
        )
        return try await downloadURL(result.data?.links, fileID: fileID)
    }

    func deleteCopy(fileID: String) async throws {
        let result: CommonCloudResponse<CommonCloudDeletion> = try await request(
            path: "file/delete", query: ["uc_param_str": ""],
            body: ["action_type": 2, "filelist": [fileID], "exclude_fids": [String]()]
        )
        if let taskID = result.data?.taskID, !taskID.isEmpty {
            _ = try await waitForTask(taskID: taskID)
        }
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID, !["", "0", "root", sourceID, fileID].contains(directoryID),
              !sourceID.isEmpty, !["", "0", "root", sourceID].contains(fileID) else {
            throw CloudError.requestFailed("转存文件标识异常，未执行清理。")
        }
        let matches = try await listDrive(directory: directoryID).filter { $0.id == fileID }
        guard matches.count == 1, matches[0].isDirectory == false else {
            throw CloudError.requestFailed("无法确认转存副本仍位于原中转目录，未执行清理，请检查原账号。")
        }
        try await deleteCopy(fileID: fileID)
    }

    func downloadHashes(for url: URL) async -> [ContentHash] { await hashStore.get(url) }

    private func downloadURL(_ links: [CommonCloudDownload]?, fileID: String) async throws -> URL {
        let match = links?.first(where: { $0.fid == fileID })
            ?? (links?.count == 1 && links?.first?.fid == nil ? links?.first : nil)
        guard let url = match?.url,
              url.scheme?.lowercased() == "https", url.host != nil,
              url.user == nil, url.password == nil else {
            throw CloudError.requestFailed("\(provider.title)未返回有效的下载链接。")
        }
        await hashStore.set(match?.hashes ?? [], for: url)
        return url
    }

    private func request<T: Decodable>(path: String, query: [String: String] = [:],
                                       body: [String: Any]? = nil) async throws -> CommonCloudResponse<T> {
        var components = URLComponents(string: "https://\(provider.apiHost)/1/clouddrive/" + path)!
        var defaults = ["pr": provider.product, "fr": "pc"]
        if path == "file/download" { defaults.merge(provider.downloadQuery) { _, value in value } }
        components.queryItems = (defaults.merging(query) { _, value in value })
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        var request = URLRequest(url: components.url!)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let errorBody = try? JSONDecoder().decode(CommonCloudHTTPErrorBody.self, from: data)
            let hint = CloudHTTPErrorHint(message: errorBody?.message)
                ?? CloudHTTPErrorHint(message: errorBody?.msg)
            if http.statusCode == 429 || hint == .frequency {
                let error = CloudServiceError.http(http.statusCode, errorBody?.code, hint: hint)
                throw RateLimitError(retryAfter: RateLimitError.retryAfter(from: http), message: error.localizedDescription)
            }
            let error = CloudServiceError.http(http.statusCode, errorBody?.code, hint: hint)
            if provider.kind == .uc {
                switch path {
                case "share/sharepage/token":
                    throw CloudError.requestFailed("UC获取分享凭证失败：\(error.localizedDescription)")
                case "transfer_share/detail":
                    throw CloudError.requestFailed("UC读取下载文件列表失败：\(error.localizedDescription)")
                default:
                    break
                }
            }
            throw error
        }
        let decoder = JSONDecoder()
        do {
            let status = try decoder.decode(CommonCloudStatus.self, from: data)
            if (status.code != 0 || (status.status != nil && status.status != 200)),
               CloudHTTPErrorHint(message: status.message ?? status.msg) == .frequency {
                throw RateLimitError(retryAfter: RateLimitError.retryAfter(from: http),
                                     message: "\(provider.title)响应提及请求频率，请稍后重试。")
            }
            if let resultStatus = status.status, resultStatus != 200 {
                throw CloudError.requestFailed("\(provider.title)请求状态异常（\(resultStatus)）：\(status.message ?? "请稍后重试")")
            }
            guard status.code == 0 else {
                throw CloudServiceError.rejected(status.code, status.message ?? status.msg)
            }
            return try decoder.decode(CommonCloudResponse<T>.self, from: data)
        } catch let error as RateLimitError {
            throw error
        } catch let error as CloudServiceError {
            throw error
        } catch let error as CloudError {
            throw error
        } catch let error as DecodingError {
            let operation: String
            switch path {
            case "share/sharepage/token": operation = "获取分享凭证"
            case "share/sharepage/detail", "share/sharepage/v2/detail": operation = "读取分享列表"
            case "transfer_share/detail": operation = "读取下载文件列表"
            case "file/sort": operation = "读取网盘目录"
            default: throw CloudError.invalidResponse
            }
            let field: String?
            let reason: String
            switch error {
            case let .keyNotFound(key, _):
                field = key.stringValue
                reason = "缺少字段"
            case let .typeMismatch(_, context):
                field = context.codingPath.last?.stringValue
                reason = "字段类型不符"
            case let .valueNotFound(_, context):
                field = context.codingPath.last?.stringValue
                reason = "字段值为空"
            case let .dataCorrupted(context):
                field = context.codingPath.last?.stringValue
                reason = "字段数据损坏"
            @unknown default:
                field = nil
                reason = "响应数据格式异常"
            }
            let safeFields: Set<String> = [
                "code", "status", "message", "msg", "data", "metadata", "_total",
                "stoken", "detail_info", "list", "fid", "file_name", "size", "dir", "share_fid_token"
            ]
            let detail = field.flatMap { safeFields.contains($0) ? "（字段：\($0)）" : nil } ?? ""
            throw CloudError.requestFailed("\(provider.title)\(operation)失败：\(reason)\(detail)。")
        } catch {
            throw CloudError.invalidResponse
        }
    }
}
