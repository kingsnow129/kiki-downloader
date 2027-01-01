import Foundation
import CoreFoundation

struct XunleiProvider: CloudProviderDefinition {
    let kind = CloudProvider.xunlei
    let title = "迅雷云盘"
    let domain = "xunlei.com"
    let webHost = "pan.xunlei.com"
    let apiHost = "api-pan.xunlei.com"
    let product = "web"
    let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    func shareID(from url: URL) -> String? {
        guard url.scheme?.lowercased() == "https", url.host?.lowercased() == webHost,
              url.user == nil, url.password == nil, url.port == nil else { return nil }
        let parts = url.pathComponents
        guard parts.count == 3, parts[1] == "s", !parts[2].isEmpty,
              parts[2].utf8.count <= 128,
              parts[2].utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                      || $0 == 45 || $0 == 95
              }) else { return nil }
        return parts[2]
    }

    func shareURL(id: String) -> String { "https://pan.xunlei.com/s/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try XunleiDriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await XunleiDriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        throw CloudError.requestFailed("请在迅雷云盘登录网页中验证账号。")
    }
}

private struct XunleiShareToken: Codable {
    let passcodeToken: String
}

private struct XunleiTransferResult: Codable {
    let copiedID: String
    let sourceID: String
    let directoryID: String
}

struct XunleiVerificationError: LocalizedError {
    let code: String
    let message: String
    var canRenew: Bool { ["captcha_invalid", "captcha_expired"].contains(code) }
    var errorDescription: String? { message }
}

struct XunleiAuthenticationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private actor XunleiShareTokens {
    private var values: [String: String] = [:]

    func set(_ token: String, for shareID: String) {
        guard !token.isEmpty else { return }
        values[shareID] = token
    }

    func get(for shareID: String) -> String? { values[shareID] }

    func reset(_ token: String, for shareID: String) {
        values[shareID] = token.isEmpty ? nil : token
    }
}

private actor XunleiCredentials {
    private var value: XunleiCredential?

    init(_ value: XunleiCredential?) { self.value = value }

    func current() -> XunleiCredential? { value }

    func update(_ credential: XunleiCredential, replacing expected: XunleiCredential) -> XunleiCredential? {
        if value == expected { value = credential }
        return value
    }
}

final class XunleiDriveService: CloudDriveService {
    static let clientID = "Xqp0kJBXWhwaTpB6"
    private let credentials: XunleiCredentials
    private let accountID: String?
    private let deviceID: String
    private let session: URLSession
    private let shareTokens = XunleiShareTokens()

    init(account: CloudAccount, configuration: URLSessionConfiguration = .ephemeral) throws {
        guard account.cloud == .xunlei, let credential = account.xunleiCredential,
              !credential.userID.isEmpty, account.id == "xunlei:" + credential.userID,
              !credential.accessToken.isEmpty, !credential.deviceID.isEmpty else {
            throw CloudError.requestFailed("迅雷云盘账号凭证不可用，请重新登录创建任务的原账号。")
        }
        credentials = XunleiCredentials(credential)
        accountID = account.id
        deviceID = credential.deviceID
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    init(guest configuration: URLSessionConfiguration = .ephemeral) {
        credentials = XunleiCredentials(nil)
        accountID = nil
        deviceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: AliyunRedirectDelegate(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func verify() async throws {
        let result = try await request(path: "/drive/v1/about", allowRenewal: false)
        guard result["quota"] is [String: Any] || result["kind"] as? String == "drive#about" else {
            throw CloudError.invalidResponse
        }
    }

    func capacity() async throws -> CloudCapacity {
        let result = try await request(path: "/drive/v1/about")
        guard let quota = result["quota"] as? [String: Any],
              let used = number(quota["usage"]), let total = number(quota["limit"]),
              used >= 0, total > 0 else { throw CloudError.invalidResponse }
        return CloudCapacity(used: used, total: total)
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .xunlei else { throw CloudError.invalidResponse }
        let result = try await request(path: "/drive/v1/share", query: [
            "share_id": share.id, "pass_code": share.passcode, "limit": "1", "page_token": ""
        ])
        try checkShareStatus(result)
        guard result["files"] is [Any] || result["list"] is [Any] else { throw CloudError.invalidResponse }
        let token = result["pass_code_token"] as? String ?? ""
        await shareTokens.reset(token, for: share.id)
        let value = XunleiShareToken(passcodeToken: token)
        return String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.cloud == .xunlei, !directory.isEmpty, let data = token.data(using: .utf8) else {
            throw CloudError.invalidResponse
        }
        let shareToken = try JSONDecoder().decode(XunleiShareToken.self, from: data)
        let root = directory == "0"
        var query = ["share_id": share.id, "limit": "100"]
        if root {
            query["pass_code"] = share.passcode
        } else {
            query["parent_id"] = directory
            let current = await shareTokens.get(for: share.id) ?? shareToken.passcodeToken
            guard !current.isEmpty else {
                throw CloudError.requestFailed("迅雷未返回子目录访问凭据，请重新解析分享后重试。")
            }
            query["pass_code_token"] = current
        }
        return try await listPages(path: root ? "/drive/v1/share" : "/drive/v1/share/detail",
                                   query: query, isShareRoot: root)
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard !directory.isEmpty else { throw CloudError.invalidResponse }
        return try await listPages(path: "/drive/v1/files", query: [
            "parent_id": directory == "0" ? "" : directory, "limit": "100",
            "filters": "{\"trashed\":{\"eq\":false}}", "with_audit": "true"
        ], isShareRoot: false)
    }

    private func listPages(path: String, query: [String: String], isShareRoot: Bool) async throws -> [CloudFileEntry] {
        var entries: [CloudFileEntry] = []
        var page = ""
        var offset = 0
        var usingCursor = false
        var seen = Set<String>()
        var ids = Set<String>()
        for _ in 0..<200 {
            try Task.checkCancellation()
            var parameters = query
            parameters["page_token"] = page
            if path == "/drive/v1/files", !usingCursor { parameters["offset"] = String(offset) }
            let result = try await request(path: path, query: parameters)
            if path == "/drive/v1/share" || path == "/drive/v1/share/detail" {
                try checkShareStatus(result)
            }
            if isShareRoot, let shareID = query["share_id"], let token = result["pass_code_token"] as? String {
                await shareTokens.set(token, for: shareID)
            }
            guard let files = (result["files"] ?? result["list"]) as? [[String: Any]] else {
                throw CloudError.invalidResponse
            }
            for file in files {
                guard let id = (file["id"] ?? file["file_id"]) as? String, !id.isEmpty,
                      ids.insert(id).inserted, let name = file["name"] as? String, !name.isEmpty,
                      let kind = file["kind"] as? String,
                      ["drive#folder", "folder", "drive#file", "file"].contains(kind) else {
                    throw CloudError.invalidResponse
                }
                let size = number(file["size"])
                guard size.map({ $0 >= 0 }) ?? true else { throw CloudError.invalidResponse }
                var entry = CloudFileEntry(id: id, name: name, size: size,
                                           isDirectory: kind == "drive#folder" || kind == "folder", token: nil)
                if let hash = ContentHash.parse(file["hash"] as? String, algorithm: .md5) {
                    entry.contentHashes = [hash]
                }
                entries.append(entry)
            }
            guard let next = result["next_page_token"] as? String, !next.isEmpty else {
                if path == "/drive/v1/files", !usingCursor, files.count == 100 {
                    offset += files.count
                    continue
                }
                return entries
            }
            guard seen.insert(next).inserted else {
                throw CloudError.requestFailed("迅雷目录分页异常，请稍后重试。")
            }
            usingCursor = true
            page = next
        }
        throw CloudError.requestFailed("迅雷目录超过可读取的页数，请缩小浏览范围。")
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let value = try await token(for: share)
        let entries = try await list(share: share, token: value, directory: directory)
        guard entries.contains(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("分享文件已不存在或无法访问，请重新解析分享。")
        }
        let latest = await shareTokens.get(for: share.id)
        let sourceToken = try latest.map { token in
            String(decoding: try JSONEncoder().encode(XunleiShareToken(passcodeToken: token)), as: UTF8.self)
        } ?? value
        return CloudShareSource(shareID: share.id, fileID: fileID, shareToken: sourceToken,
                                fileToken: share.passcode, directoryID: directory)
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        throw CloudError.requestFailed("迅雷分享文件使用转存下载。")
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        let result = try await request(path: "/drive/v1/files", body: [
            "name": name, "parent_id": "", "kind": "drive#folder"
        ])
        let folder = result["file"] as? [String: Any] ?? result
        guard let id = folder["id"] as? String, !id.isEmpty, id != "0" else { throw CloudError.invalidResponse }
        return id
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        guard !source.shareID.isEmpty, !source.fileID.isEmpty, !directoryID.isEmpty, directoryID != "0",
              let data = source.shareToken.data(using: .utf8) else { throw CloudError.invalidResponse }
        let shareToken = try JSONDecoder().decode(XunleiShareToken.self, from: data)
        let result = try await request(path: "/drive/v1/share/restore", body: [
            "share_id": source.shareID, "pass_code": source.fileToken,
            "pass_code_token": shareToken.passcodeToken, "parent_id": directoryID,
            "ancestor_ids": [String](), "file_ids": [source.fileID], "specify_parent_id": true
        ])
        guard let params = result["params"] as? [String: Any],
              let trace = params["trace_file_ids"] as? String,
              let traceData = trace.data(using: .utf8),
              let mapping = try JSONSerialization.jsonObject(with: traceData) as? [String: String],
              let copiedID = mapping[source.fileID], !copiedID.isEmpty,
              copiedID != source.fileID, copiedID != directoryID, copiedID != "0" else {
            throw CloudError.requestFailed("迅雷未明确返回转存副本标识，请检查临时目录。")
        }
        let state = XunleiTransferResult(copiedID: copiedID, sourceID: source.fileID, directoryID: directoryID)
        return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
    }

    func transferResult(taskID: String) async throws -> String {
        guard let data = taskID.data(using: .utf8) else { throw CloudError.invalidResponse }
        let result = try JSONDecoder().decode(XunleiTransferResult.self, from: data)
        guard !result.copiedID.isEmpty, result.copiedID != "0",
              result.copiedID != result.sourceID, result.copiedID != result.directoryID,
              !result.sourceID.isEmpty, !result.directoryID.isEmpty else { throw CloudError.invalidResponse }
        return result.copiedID
    }

    func storedLink(fileID: String) async throws -> URL {
        let result = try await fileDetails(fileID)
        let links = result["links"] as? [String: Any]
        let octet = links?["application/octet-stream"] as? [String: Any]
        let address = (result["web_content_link"] as? String) ?? (octet?["url"] as? String)
            ?? (result["download_url"] as? String)
        guard let address, let url = URL(string: address), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw CloudError.requestFailed("迅雷未返回有效的文件下载地址。")
        }
        return url
    }

    func alternateStoredLink(fileID: String) async throws -> URL { try await storedLink(fileID: fileID) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("迅雷云盘凭证不可用，请重新登录创建任务的原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID, !directoryID.isEmpty, directoryID != "0", directoryID != "root",
              directoryID != sourceID,
              !sourceID.isEmpty, !fileID.isEmpty, fileID != "0",
              fileID != sourceID, fileID != directoryID else {
            throw CloudError.requestFailed("转存文件标识异常，未执行清理。")
        }
        guard let file = try await activeItem(fileID) else { return }
        guard file["parent_id"] as? String == directoryID,
              ["drive#file", "file"].contains(file["kind"] as? String ?? "") else {
            throw CloudError.requestFailed("无法确认迅雷转存副本所属目录，未执行清理。")
        }
        try await trashAndVerify(fileID)
    }

    func cleanupTransfer(fileID: String, sourceID: String, directoryID: String?, taskID: UUID) async throws -> TemporaryFolderCleanup {
        try await deleteCopy(fileID: fileID, sourceID: sourceID, directoryID: directoryID)
        guard let directoryID else { throw CloudError.invalidResponse }
        guard let folder = try await activeItem(directoryID) else { return .absent }
        guard folder["name"] as? String == "Kiki-\(taskID.uuidString)",
              ["drive#folder", "folder"].contains(folder["kind"] as? String ?? ""),
              let parent = folder["parent_id"] as? String, parent.isEmpty || parent == "0" else {
            throw CloudError.requestFailed("无法确认迅雷临时目录归属，已保留目录，请检查原账号。")
        }
        guard try await listDrive(directory: directoryID).isEmpty else { return .nonEmpty }
        try await trashAndVerify(directoryID)
        return .absent
    }

    struct MissingItem: LocalizedError {
        var errorDescription: String? { "迅雷文件或目录不存在（HTTP 404，file_not_found）。" }
    }

    private func activeItem(_ id: String) async throws -> [String: Any]? {
        do {
            let item = try await fileDetails(id)
            guard item["id"] as? String == id, let trashed = item["trashed"] as? Bool else {
                throw CloudError.invalidResponse
            }
            return trashed ? nil : item
        } catch is MissingItem {
            return nil
        }
    }

    private func trashAndVerify(_ id: String) async throws {
        _ = try await request(path: "/drive/v1/files:batchDelete", body: ["ids": [id], "space": ""])
        guard try await activeItem(id) == nil else {
            throw CloudError.requestFailed("迅雷未确认文件或目录已移入回收站，请检查后重试。")
        }
    }

    private func fileDetails(_ id: String) async throws -> [String: Any] {
        guard !id.isEmpty, id != "0",
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw CloudError.invalidResponse
        }
        return try await request(path: "/drive/v1/files/" + id)
    }

    private func number(_ value: Any?) -> Int64? {
        if let value = value as? String { return Int64(value) }
        return (value as? NSNumber)?.int64Value
    }

    private func checkShareStatus(_ result: [String: Any]) throws {
        switch result["share_status"] as? String {
        case "PASS_CODE_EMPTY", "PASS_CODE_NEED":
            throw CloudError.requestFailed("该迅雷分享需要提取码。")
        case "PASS_CODE_ERROR":
            throw CloudError.requestFailed("迅雷分享提取码错误。")
        default: break
        }
    }

    private func request(path: String, query: [String: String] = [:], body: [String: Any]? = nil,
                         allowRenewal: Bool = true) async throws -> [String: Any] {
        let safeRead = ["/drive/v1/about", "/drive/v1/share", "/drive/v1/share/detail",
                        "/drive/v1/files"].contains(path) || path.hasPrefix("/drive/v1/files/")
        var attemptedAccess = false
        var attemptedVerification = false
        while true {
            let credential = await credentials.current()
            do {
                return try await performRequest(path: path, query: query, body: body, credential: credential)
            } catch {
                guard allowRenewal, body == nil, safeRead, let credential, let accountID else { throw error }
                let access: Bool
                if error is XunleiAuthenticationError, !attemptedAccess {
                    access = true
                    attemptedAccess = true
                } else if let verification = error as? XunleiVerificationError,
                          verification.canRenew, !attemptedVerification {
                    access = false
                    attemptedVerification = true
                } else {
                    throw error
                }
                let originalFailure = error.localizedDescription
                let account: CloudAccount
                do {
                    account = try await (access
                        ? XunleiRenewal.renewAccessCurrent(accountID: accountID, expected: credential)
                        : XunleiRenewal.renewCurrent(accountID: accountID, expected: credential))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    let type = access ? "登录信息" : "验证信息"
                    throw CloudError.requestFailed("自动更新\(type)失败：\(error.localizedDescription) 原请求：\(originalFailure)")
                }
                guard account.id == accountID, account.cloud == .xunlei,
                      let renewed = account.xunleiCredential, renewed.userID == credential.userID,
                      renewed.deviceID == deviceID else {
                    throw CloudError.requestFailed("迅雷账号或设备已变更，请重新解析分享或重试任务。")
                }
                guard await credentials.update(renewed, replacing: credential) != nil else {
                    throw CloudError.requestFailed("迅雷账号凭证不可用，请重新登录原账号。")
                }
            }
        }
    }

    private func performRequest(path: String, query: [String: String], body: [String: Any]?,
                                credential: XunleiCredential?) async throws -> [String: Any] {
        guard credential != nil || (body == nil && ["/drive/v1/share", "/drive/v1/share/detail"].contains(path)) else {
            throw CloudError.requestFailed("此操作需要登录迅雷云盘账号。")
        }
        var components = URLComponents(string: "https://api-pan.xunlei.com" + path)!
        var parameters = query
        parameters["client_id"] = Self.clientID
        parameters["device_id"] = deviceID
        components.queryItems = parameters.sorted { $0.key < $1.key }.map {
            URLQueryItem(name: $0.key, value: $0.value)
        }
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw CloudError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue(CloudProvider.xunlei.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(CloudProvider.xunlei.referer, forHTTPHeaderField: "Referer")
        request.setValue(CloudProvider.xunlei.origin, forHTTPHeaderField: "Origin")
        if let credential {
            request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(credential.captchaToken, forHTTPHeaderField: "X-Captcha-Token")
        }
        request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        let result = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let errorValue = result?["error"]
        let error = ((errorValue as? String)
            ?? ((errorValue as? NSNumber).flatMap { $0.intValue == 0 ? nil : $0.stringValue })
            ?? "").lowercased()
        let detail = (result?["error_description"] as? String ?? "").lowercased()
        if error.contains("captcha") || detail.contains("captcha") {
            let knownCodes = ["captcha_required", "captcha_invalid", "captcha_expired"]
            let code = knownCodes.contains(error) ? "，代码 \(error)" : ""
            let stage: String
            switch path {
            case "/drive/v1/about": stage = "账号信息"
            case "/drive/v1/share", "/drive/v1/share/detail": stage = "分享目录"
            case "/drive/v1/share/restore": stage = "转存"
            case "/drive/v1/files" where body != nil: stage = "创建临时目录"
            case "/drive/v1/files": stage = "网盘目录"
            case "/drive/v1/files:batchDelete": stage = "副本清理"
            default: stage = path.hasPrefix("/drive/v1/files/") ? "文件信息" : "请求"
            }
            let action = credential == nil ? "请在登录网页完成可能出现的验证。" :
                "请在登录网页完成可能出现的验证后重新登录原账号。"
            let safety = body == nil ? "" : "写入请求未自动重试，请先检查原账号的临时目录。"
            throw XunleiVerificationError(
                code: error,
                message: "迅雷\(stage)接口返回安全验证相关错误（HTTP \(http.statusCode)\(code)），不代表账号未登录。"
                    + action + safety
            )
        }
        if http.statusCode == 401, credential != nil {
            throw XunleiAuthenticationError(message: "迅雷请求被拒绝（HTTP 401），请检查登录状态或重新登录原账号。")
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            let action = credential == nil ? "请登录迅雷云盘后重试。" : "请检查权限或重新登录原账号。"
            throw CloudError.requestFailed("迅雷请求被拒绝（HTTP \(http.statusCode)），\(action)")
        }
        if http.statusCode == 429 { throw RateLimitError.from(http) }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 404, body == nil, path.hasPrefix("/drive/v1/files/"),
               error == "file_not_found", (result?["error_code"] as? NSNumber)?.doubleValue == 5 {
                throw MissingItem()
            }
            if path == "/drive/v1/share/restore", http.statusCode == 400,
               let code = result?["error_code"] as? NSNumber, code.doubleValue == 9,
               error == "share_upgrade_to_vip_super_size"
                || (result?["details"] as? [[String: Any]])?.contains(where: {
                    $0["type"] as? String == "DRIVE_SPACE_NOT_ENOUGH"
                }) == true {
                throw CloudServiceError.rejected(9, "迅雷云盘空间不足")
            }
            let knownCodes: Set<String> = ["invalid_argument", "not_found", "access_denied",
                                           "pass_code_token_invalid", "pass_code_token_expired",
                                           "failed_precondition", "permission_denied", "unauthenticated",
                                           "resource_exhausted", "unavailable"]
            let code = [result?["error"], result?["error_code"], result?["code"]]
                .compactMap { $0 as? String }.first { knownCodes.contains($0.lowercased()) }
            var codes = code.map { [$0.lowercased()] } ?? []
            if path == "/drive/v1/share/restore", let value = result?["error_code"] as? NSNumber,
               CFGetTypeID(value) != CFBooleanGetTypeID(), value.intValue > 0, value.intValue <= 9_999_999,
               value.doubleValue == Double(value.intValue) {
                codes.append(String(value.intValue))
            }
            let codeText = codes.isEmpty ? "" : "，代码 \(codes.joined(separator: " / "))"
            var fieldText = ""
            var reasonText = ""
            if ["/drive/v1/share/detail", "/drive/v1/share/restore"].contains(path) {
                let description = [result?["error_description"], result?["message"], result?["detail"]]
                    .compactMap { $0 as? String }.joined(separator: " ").lowercased()
                let words = Set(description.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
                let fields = ["share_id", "parent_id", "pass_code_token", "limit", "page_token",
                              "client_id", "device_id", "file_ids", "pass_code", "ancestor_ids",
                              "specify_parent_id"].filter { words.contains($0) }
                if !fields.isEmpty { fieldText = "；服务端提示涉及参数 \(fields.joined(separator: "、"))" }
                if path == "/drive/v1/share/restore", codes.contains("9") {
                    let reasons = [
                        ("client_id not match", "客户端信息不匹配"),
                        ("device not match", "设备信息不匹配"),
                        ("no client info found", "客户端信息缺失"),
                        ("captcha_invalid", "验证信息无效"),
                        ("captcha_required", "需要安全验证")
                    ]
                    if let reason = reasons.first(where: { description.contains($0.0) }) {
                        reasonText = "；服务端提示\(reason.1)"
                    }
                }
            }
            throw CloudError.requestFailed("迅雷请求失败（HTTP \(http.statusCode)\(codeText)）\(fieldText)\(reasonText)。")
        }
        guard let result, error.isEmpty else { throw CloudError.invalidResponse }
        return result
    }
}
