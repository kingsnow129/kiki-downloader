import CommonCrypto
import CryptoKit
import Foundation
import Security
import zlib

struct MobileProvider: CloudProviderDefinition {
    let kind = CloudProvider.mobile
    let title = "移动云盘"
    let domain = "139.com"
    let webHost = "yun.139.com"
    let apiHost = "personal-kd-njs.yun.139.com"
    let product = "mobile"
    let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    func shareID(from url: URL) -> String? {
        guard let host = url.host?.lowercased(), ["yun.139.com", "caiyun.139.com"].contains(host) else {
            return nil
        }
        let parts = url.path.split(separator: "/").map(String.init)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let queryIDs = query.filter { $0.name.lowercased() == "linkid" }.compactMap(\.value)
        let id: String?
        if queryIDs.count == 1 {
            id = queryIDs[0]
        } else if queryIDs.isEmpty, let index = parts.indices.first(where: {
            parts[$0] == "w" && $0 + 2 < parts.count && parts[$0 + 1] == "i"
        }) {
            id = parts[index + 2]
        } else if queryIDs.isEmpty, parts.count == 2, parts[0] == "w",
                  !["i", "login", "shareweb"].contains(parts[1]) {
            id = parts[1]
        } else if queryIDs.isEmpty, parts == ["m", "i"],
                  let first = url.query?.split(separator: "&", omittingEmptySubsequences: false).first,
                  !first.contains("=") {
            id = String(first)
        } else {
            id = nil
        }
        guard let id, !id.isEmpty, id.utf8.count <= 128,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                  || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { return nil }
        return id
    }

    func shareURL(id: String) -> String { "https://yun.139.com/w/i/\(id)" }

    func makeService(account: CloudAccount, configuration: URLSessionConfiguration) throws -> any CloudDriveService {
        try MobileDriveService(account: account, configuration: configuration)
    }

    func capacity(for account: CloudAccount, configuration: URLSessionConfiguration) async throws -> CloudCapacity {
        try await MobileDriveService(account: account, configuration: configuration).capacity()
    }

    func verifyWebLogin(cookies: [HTTPCookie], session: URLSession) async throws -> CloudAccount {
        try await Self.verify(cookies: cookies, configuration: session.configuration)
    }

    static func verify(cookies: [HTTPCookie], configuration: URLSessionConfiguration = .ephemeral) async throws -> CloudAccount {
        let valid = cookies.filter {
            let domain = $0.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return (domain == "139.com" || domain.hasSuffix(".139.com"))
                && ($0.expiresDate == nil || $0.expiresDate! > Date())
        }
        let saved = valid.map(CloudCookie.init)
        let identity = try MobileIdentity(cookies: saved)
        let account = CloudAccount(id: "mobile:\(UUID().uuidString)", name: "移动云盘用户",
                                   cookies: saved, provider: .mobile, mobileUserID: identity.account)
        _ = try await MobileDriveService(account: account, configuration: configuration).listDrive(directory: "0")
        return account
    }
}

private struct MobileIdentity {
    let account: String
    let authorization: String
    let cookies: [String: String]

    init(cookies: [CloudCookie]) throws {
        var values: [String: String] = [:]
        let names: Set<String> = ["authorization", "auth_token", "orches-i-account-encrypt", "skey", "ud_id"]
        for cookie in cookies where cookie.expires == nil || cookie.expires! > Date() {
            let key = cookie.name.lowercased()
            guard names.contains(key) else { continue }
            let value = cookie.value.removingPercentEncoding ?? cookie.value
            if let previous = values[key], previous != value {
                throw CloudError.requestFailed("移动云盘凭证存在冲突，请重新登录。")
            }

            values[key] = value
        }
        let authorization: String
        if let direct = values["authorization"], direct.lowercased().hasPrefix("basic ") {
            authorization = direct
        } else if let token = values["auth_token"], !token.isEmpty,
                  let encoded = values["orches-i-account-encrypt"],
                  let bytes = Data(base64Encoded: encoded),
                  let account = String(data: bytes, encoding: .utf8), !account.isEmpty {
            authorization = "Basic " + Data("pc:\(account):\(token)".utf8).base64EncodedString()
        } else {
            throw CloudError.requestFailed("未检测到移动云盘登录凭证，请完成登录后重试。")
        }
        let encoded = String(authorization.dropFirst(6))
        guard let data = Data(base64Encoded: encoded), let text = String(data: data, encoding: .utf8) else {
            throw CloudError.requestFailed("移动云盘登录凭证无效，请重新登录。")
        }
        let fields = text.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3, !fields[1].isEmpty, !fields[2].isEmpty,
              fields[1].utf8.allSatisfy({ (48...57).contains($0) || $0 == 43 }) else {
            throw CloudError.requestFailed("无法确认移动云盘账号，请重新登录。")
        }
        self.authorization = authorization
        account = String(fields[1])
        self.cookies = values
    }
}

private final class MobileNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum MobileWire {
    static func signature(_ body: String, now: Date = Date()) throws -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let time = formatter.string(from: now)
        var random = [UInt8](repeating: 0, count: 8)
        guard SecRandomCopyBytes(kSecRandomDefault, random.count, &random) == errSecSuccess else {
            throw CloudError.requestFailed("无法生成移动云盘请求随机数。")
        }
        let nonce = random.map { String(format: "%02x", $0) }.joined()
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")
        guard let encoded = body.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw CloudError.invalidResponse
        }
        func digest(_ value: String) -> String {
            Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let first = Data(String(encoded.sorted()).utf8).base64EncodedString()
        let signature = digest(digest(first) + digest(time + ":" + nonce)).uppercased()
        return "\(time),\(nonce),\(signature)"
    }

    static func encrypt(_ plaintext: Data) throws -> String {
        var iv = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        guard SecRandomCopyBytes(kSecRandomDefault, iv.count, &iv) == errSecSuccess else {
            throw CloudError.requestFailed("无法生成移动云盘请求随机数。")
        }
        return Data(iv + (try crypt(plaintext, iv: iv, operation: CCOperation(kCCEncrypt)))).base64EncodedString()
    }

    static func decrypt(_ payload: Data) throws -> Data {
        guard let text = String(data: payload, encoding: .utf8),
              let data = Data(base64Encoded: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              data.count > kCCBlockSizeAES128 else { throw CloudError.invalidResponse }
        let iv = Array(data.prefix(kCCBlockSizeAES128))
        let plain = Data(try crypt(data.dropFirst(kCCBlockSizeAES128), iv: iv, operation: CCOperation(kCCDecrypt)))
        return plain.starts(with: [0x1f, 0x8b]) ? try gunzip(plain) : plain
    }

    private static func crypt(_ input: Data, iv: [UInt8], operation: CCOperation) throws -> [UInt8] {
        let key = Array("PVGDwmcvfs1uV3d1".utf8)
        let outputSize = input.count + kCCBlockSizeAES128
        var output = [UInt8](repeating: 0, count: outputSize)
        var written = 0
        let status = key.withUnsafeBytes { keyBytes in
            iv.withUnsafeBytes { ivBytes in
                input.withUnsafeBytes { inputBytes in
                    output.withUnsafeMutableBytes { outputBytes in
                        CCCrypt(operation, CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                inputBytes.baseAddress, input.count, outputBytes.baseAddress,
                                outputSize, &written)
                    }


                }
            }
        }
        guard status == kCCSuccess else {
            throw CloudError.requestFailed("移动云盘加密响应无法处理。")
        }
        return Array(output.prefix(written))
    }

    private static func gunzip(_ data: Data) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw CloudError.invalidResponse
        }
        defer { inflateEnd(&stream) }
        return try data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            var result = Data()
            var status: Int32 = Z_OK
            while status == Z_OK {
                var buffer = [UInt8](repeating: 0, count: 8192)
                status = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = uInt(output.count)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                result.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                guard result.count <= 16 * 1024 * 1024 else { throw CloudError.invalidResponse }
            }
            guard status == Z_STREAM_END else { throw CloudError.invalidResponse }
            return result
        }
    }
}

final class MobileDriveService: CloudDriveService {
    private let identity: MobileIdentity?
    private let account: CloudAccount?
    private let session: URLSession
    private let personal = URL(string: "https://personal-kd-njs.yun.139.com/hcy")!
    private let shareBase = URL(string: "https://share-kd-njs.yun.139.com/yun-share/richlifeApp/devapp")!
    private let userBase = URL(string: "https://user-njs.yun.139.com")!

    init(account: CloudAccount, configuration: URLSessionConfiguration) throws {
        guard account.cloud == .mobile else { throw CloudError.invalidResponse }
        let identity = try MobileIdentity(cookies: account.cookies)
        guard account.mobileUserID == identity.account else {
            throw CloudError.requestFailed("移动云盘账号与保存的凭证不一致，请重新登录。")
        }
        self.identity = identity
        self.account = account
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: MobileNoRedirect(), delegateQueue: nil)
    }

    init(guest configuration: URLSessionConfiguration) throws {
        identity = nil
        account = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: MobileNoRedirect(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    private func signedIn() throws -> MobileIdentity {
        guard let identity else { throw CloudError.requestFailed("请先登录移动云盘账号。") }
        return identity
    }

    private func string(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private func dictionary(_ value: Any?) throws -> [String: Any] {
        guard let result = value as? [String: Any] else { throw CloudError.invalidResponse }
        return result
    }

    private func endpoint(_ base: URL, _ path: String, body: [String: Any],
                          encrypted: Bool, authenticated: Bool) async throws -> [String: Any] {
        let json = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        let content: Data
        if encrypted {
            content = Data(try MobileWire.encrypt(json).utf8)
        } else {
            content = json
        }
        guard let text = String(data: content, encoding: .utf8) else { throw CloudError.invalidResponse }
        var request = URLRequest(url: base.appendingPathComponent(path))
        request.httpMethod = "POST"
        request.httpBody = content
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(MobileProvider().userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://yun.139.com", forHTTPHeaderField: "Origin")
        request.setValue("https://yun.139.com/", forHTTPHeaderField: "Referer")
        if encrypted {
            request.setValue("Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 "
                             + "(KHTML, like Gecko) Chrome/150.0.0.0 Mobile Safari/537.36",
                             forHTTPHeaderField: "User-Agent")
            request.setValue("1", forHTTPHeaderField: "hcy-cool-flag")
            request.setValue("||3|12.27.0|||||chrome 150.0.0.0|360X444|zh-cn|||", forHTTPHeaderField: "x-deviceinfo")
            request.setValue("10245500", forHTTPHeaderField: "x-huawei-channelsrc")
            request.setValue("0002", forHTTPHeaderField: "x-mm-source")
        } else {
            let headers = [
                "x-yun-channel-source": "10000034", "x-yun-app-channel": "10000034",
                "x-huawei-channelSrc": "10000034", "mcloud-version": "7.17.9",
                "mcloud-client": "10701", "mcloud-channel": "1000101", "mcloud-route": "001",
                "x-yun-module-type": "100", "x-yun-api-version": "v1", "x-yun-svc-type": "1",
                "x-SvcType": "1", "caller": "web", "x-inner-ntwk": "2",
                "CMS-DEVICE": "default", "x-m4c-src": "10002", "x-m4c-caller": "PC",
                "INNER-HCY-ROUTER-HTTPS": "1",
                "X-Deviceinfo": "||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10|zh-CN|||",
                "x-yun-client-info": "||9|7.17.9|chrome|116.0.0.0|2cdaf7ada9e353c70eba99092e177991||windows 10|zh-CN|||dW5kZWZpbmVk||"
            ]
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        }
        if authenticated {
            let identity = try signedIn()
            request.setValue(identity.authorization, forHTTPHeaderField: "Authorization")
            request.setValue(try MobileWire.signature(text), forHTTPHeaderField: "mcloud-sign")
            if let value = identity.cookies["skey"], !value.isEmpty {
                request.setValue(value, forHTTPHeaderField: "mcloud-skey")
            }
            if encrypted {
                if let value = identity.cookies["auth_token"], !value.isEmpty {
                    request.setValue(value, forHTTPHeaderField: "x-m4c-token")
                }
                if let value = identity.cookies["orches-i-account-encrypt"], !value.isEmpty {
                    request.setValue(value, forHTTPHeaderField: "x-m4c-account")
                }
            }
            if base == userBase, let account, let url = request.url {
                let jar = try CloudCookieJar(account: account, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
                request.setValue(jar.header(for: url), forHTTPHeaderField: "Cookie")
            }
        }
        let (data, response) = try await session.diagnosticData(for: request)
        guard let http = response as? HTTPURLResponse else { throw CloudError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw CloudServiceError.http(http.statusCode, nil)
        }
        let decoded: Data
        if encrypted, (try? JSONSerialization.jsonObject(with: data)) == nil {
            decoded = try MobileWire.decrypt(data)
        } else {
            decoded = data
        }
        let object = try dictionary(JSONSerialization.jsonObject(with: decoded))
        let code = string(object["resultCode"]) ?? string(object["code"])
        guard ["0", "0000", "200"].contains(code ?? "") || object["success"] as? Bool == true else {
            throw CloudError.requestFailed("移动云盘请求失败（代码 \(code ?? "未知")）。")
        }
        if encrypted, let value = object["data"] {
            return try dictionary(value)
        }
        return object
    }

    private func personalRequest(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        try await endpoint(personal, path, body: body, encrypted: false, authenticated: true)
    }

    private func shareRequest(_ path: String, _ body: [String: Any], authenticated: Bool) async throws -> [String: Any] {
        try await endpoint(shareBase, path, body: body, encrypted: true, authenticated: authenticated)
    }

    private func resultData(_ response: [String: Any]) throws -> [String: Any] {
        try dictionary(response["data"])
    }

    func token(for share: CloudShareReference) async throws -> String {
        guard share.cloud == .mobile else { throw CloudError.invalidResponse }
        if !share.passcode.isEmpty { return share.passcode }
        let result = try await shareRequest("IOutLink/getOutLinkGeneral",
                                            ["getOutLinkGeneralReq": ["linkID": share.id,
                                                                       "isPasswd": 1, "account": ""]],
                                            authenticated: false)
        let response = try dictionary(result["getOutLinkGeneralResp"])
        guard let links = response["outLinkGeneral"] as? [[String: Any]] else {
            throw CloudError.invalidResponse
        }
        return links.first.flatMap { string($0["passwd"]) } ?? ""
    }

    func list(share: CloudShareReference, token: String, directory: String) async throws -> [CloudFileEntry] {
        guard share.cloud == .mobile, !directory.isEmpty else { throw CloudError.invalidResponse }
        var entries: [CloudFileEntry] = []
        var seen = Set<String>()
        for page in 0..<100 {
            let start = page * 200 + 1
            let body: [String: Any] = ["account": "", "linkID": share.id, "passwd": token,
                                       "caSrt": 1, "coSrt": 1, "srtDr": 0,
                                       "pCaID": directory == "0" ? "root" : directory,
                                       "bNum": start, "eNum": start + 199]
            let result = try await shareRequest("IOutLink/getOutLinkInfoV6", ["getOutLinkInfoReq": body],
                                                authenticated: false)
            let response = try dictionary(result["getOutLinkInfoResp"] ?? result)
            guard response["caLst"] != nil || response["coLst"] != nil,
                  response["caLst"] == nil || response["caLst"] is [[String: Any]],
                  response["coLst"] == nil || response["coLst"] is [[String: Any]] else {
                throw CloudError.invalidResponse
            }
            let folders = response["caLst"] as? [[String: Any]] ?? []
            let files = response["coLst"] as? [[String: Any]] ?? []
            for (item, folder) in folders.map({ ($0, true) }) + files.map({ ($0, false) }) {
                guard let id = string(item[folder ? "caID" : "coID"]), !id.isEmpty,
                      let name = string(item[folder ? "caName" : "coName"]), !name.isEmpty,
                      seen.insert(id).inserted else { throw CloudError.invalidResponse }
                let isDirectory = folder || item["isdir"] as? Bool == true || string(item["coType"]) == "2"
                let size = string(item["coSize"]).flatMap(Int64.init)
                guard size == nil || size! >= 0 else { throw CloudError.invalidResponse }
                entries.append(CloudFileEntry(id: id, name: name, size: size, isDirectory: isDirectory, token: id))
            }
            if folders.count + files.count < 200 { return entries }
        }
        throw CloudError.requestFailed("移动云盘分享目录超过可读取的页数。")
    }

    func listDrive(directory: String) async throws -> [CloudFileEntry] {
        guard !directory.isEmpty else { throw CloudError.invalidResponse }
        let parent = ["0", "root"].contains(directory) ? "/" : directory
        var cursor: String?
        var seen = Set<String>()
        var entries: [CloudFileEntry] = []
        for _ in 0..<100 {
            let response = try await personalRequest("file/list", [
                "parentFileId": parent, "pageInfo": ["pageSize": 100, "pageCursor": cursor as Any? ?? NSNull()],
                "orderBy": "updated_at", "orderDirection": "DESC", "imageThumbnailStyleList": ["Small", "Large"]
            ])
            let data = try resultData(response)
            guard let items = data["items"] as? [[String: Any]] else { throw CloudError.invalidResponse }
            for item in items {
                guard let id = string(item["fileId"]), !id.isEmpty, seen.insert(id).inserted,
                      let name = string(item["name"]), !name.isEmpty else { throw CloudError.invalidResponse }
                let type = string(item["type"])?.lowercased()
                let isDirectory = type == "folder" || item["isFolder"] as? Bool == true
                let size = string(item["size"]).flatMap(Int64.init)
                guard size == nil || size! >= 0 else { throw CloudError.invalidResponse }
                entries.append(CloudFileEntry(id: id, name: name, size: size, isDirectory: isDirectory, token: nil))
            }
            let next = string(data["nextPageCursor"])
            if next == nil || next == "" || next?.lowercased() == "null" { return entries }
            guard next != cursor else { throw CloudError.invalidResponse }
            cursor = next
        }
        throw CloudError.requestFailed("移动云盘目录超过可读取的页数。")
    }

    func capacity() async throws -> CloudCapacity {
        let identity = try signedIn()
        let result = try await endpoint(userBase, "user/disk/quota/detail",
                                        body: ["userDomainId": identity.cookies["ud_id"] ?? ""],
                                        encrypted: false, authenticated: true)
        let data = try resultData(result)
        guard let used = string(data["usedSize"]).flatMap(Int64.init),
              let total = string(data["diskSize"]).flatMap(Int64.init), used >= 0, total > 0,
              used <= Int64.max / 1_048_576, total <= Int64.max / 1_048_576 else {
            throw CloudError.invalidResponse
        }
        return CloudCapacity(used: used * 1_048_576, total: total * 1_048_576)
    }

    func source(share: CloudShareReference, directory: String, fileID: String) async throws -> CloudShareSource {
        let password = try await token(for: share)
        let entries = try await list(share: share, token: password, directory: directory)
        guard entries.contains(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("移动云盘分享文件不存在或无法访问。")
        }
        return CloudShareSource(shareID: share.id, fileID: fileID, shareToken: password,
                                fileToken: fileID, directoryID: directory)
    }

    private func link(_ raw: String?) throws -> URL {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https",
              url.host != nil, url.user == nil, url.password == nil, url.port == nil || url.port == 443 else {
            throw CloudError.requestFailed("移动云盘未返回有效的下载地址。")
        }
        return url
    }

    func directLink(source: CloudShareSource) async throws -> URL {
        let identity = try signedIn()
        let body: [String: Any] = [
            "account": identity.account, "linkID": source.shareID,
            "coIDLst": ["item": [source.fileID]],
            "commonAccountInfo": ["account": identity.account, "accountType": 1]
        ]
        let result = try await shareRequest("IOutLink/dlFromOutLinkV3", ["dlFromOutLinkReqV3": body],
                                            authenticated: true)
        return try link(string(result["redrUrl"]))
    }

    func createTemporaryDirectory(name: String) async throws -> String {
        guard name.hasPrefix("Kiki-"), UUID(uuidString: String(name.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        let response = try await personalRequest("file/create", ["parentFileId": "/", "name": name,
                                                                   "description": "", "type": "folder",
                                                                   "fileRenameMode": "force_rename"])
        let data = try resultData(response)
        guard let id = string(data["fileId"]), !id.isEmpty, id != "/", id != "root" else {
            throw CloudError.invalidResponse
        }
        do {
            let root = try await listDrive(directory: "0")
            guard root.contains(where: { $0.id == id && $0.name == name && $0.isDirectory }) else {
                throw CloudError.invalidResponse
            }
        } catch {
            throw CloudError.requestFailed("无法确认移动云盘临时目录，请检查原账号根目录后重试。")
        }
        return id
    }

    func beginTransfer(source: CloudShareSource, directoryID: String) async throws -> String {
        throw CloudError.requestFailed("缺少移动云盘临时目录信息，未发起转存。")
    }

    func beginTransfer(source: CloudShareSource, directoryID: String, directoryName: String) async throws -> String {
        let identity = try signedIn()
        guard !directoryID.isEmpty, !["0", "/", "root"].contains(directoryID),
              directoryName.hasPrefix("Kiki-"), UUID(uuidString: String(directoryName.dropFirst(5))) != nil else {
            throw CloudError.invalidResponse
        }
        let common: [String: Any] = ["account": identity.account, "accountType": 1]
        let info: [String: Any] = [
            "contentInfoList": ["/" + source.fileID], "catalogInfoList": [String](),
            "newCatalogID": directoryID, "linkID": source.shareID, "newCatalogName": directoryName,
            "needPassword": true
        ]
        let request: [String: Any] = [
            "createOuterLinkBatchOprTaskReq": [
                "msisdn": identity.account, "ownerAccount": "", "taskType": 1,
                "taskInfo": info, "linkID": source.shareID, "needPassword": true
            ],
            "commonAccountInfo": common
        ]
        let result = try await shareRequest("IBatchOprTask/createOuterLinkBatchOprTask", request,
                                            authenticated: true)
        let nested = result["data"] as? [String: Any]
        guard let taskID = string(result["taskID"]) ?? string(nested?["taskID"]), !taskID.isEmpty else {
            throw CloudError.invalidResponse
        }
        let persisted = try JSONSerialization.data(withJSONObject: ["task": taskID, "source": source.fileID])
        return persisted.base64EncodedString()
    }

    func transferResult(taskID: String) async throws -> String {
        let identity = try signedIn()
        guard let bytes = Data(base64Encoded: taskID),
              let value = try JSONSerialization.jsonObject(with: bytes) as? [String: String],
              let task = value["task"], !task.isEmpty,
              let source = value["source"], !source.isEmpty else { throw CloudError.invalidResponse }
        let common: [String: Any] = ["account": identity.account, "accountType": 1]
        for _ in 0..<30 {
            try Task.checkCancellation()
            let request: [String: Any] = [
                "queryBatchOprTaskDetailReq": ["taskID": task, "msisdn": identity.account,
                                               "commonAccountInfo": common],
                "commonAccountInfo": common
            ]
            let result = try await shareRequest("IBatchOprTask/queryBatchOprTaskDetail", request,
                                                authenticated: true)
            let nested = result["data"] as? [String: Any]
            let status = try dictionary(result["batchOprTask"] ?? nested?["batchOprTask"])
            let code = string(status["taskStatus"]) ?? ""
            if ["3", "4", "5", "failed", "error"].contains(code.lowercased()) {
                throw CloudError.requestFailed("移动云盘转存失败，请检查原账号中的临时目录。")
            }
            if (code == "2" && (string(status["progress"]).flatMap(Int.init) ?? 0) >= 100)
                || ["succeed", "success"].contains(code.lowercased()) {
                let content = try dictionary(result["contentList"] ?? nested?["contentList"])
                guard let entries = content["idRspInfo"] as? [[String: Any]], entries.count == 1,
                      let entry = entries.first, ["0", "0000"].contains(string(entry["reason"]) ?? ""),
                      string(entry["srcId"]) == source,
                      let copied = string(entry["rstId"]), !copied.isEmpty, copied != source else {
                    throw CloudError.requestFailed("移动云盘未确认转存副本，请检查原账号中的临时目录。")
                }
                return copied
            }
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        throw CloudError.requestFailed("移动云盘转存任务尚未完成，请稍后重试。")
    }

    func storedLink(fileID: String) async throws -> URL {
        guard !fileID.isEmpty else { throw CloudError.invalidResponse }
        let response = try await personalRequest("file/getDownloadUrl", ["fileId": fileID])
        let data = try resultData(response)
        return try link(string(data["url"]) ?? string(data["downloadUrl"]))
    }

    func alternateStoredLink(fileID: String) async throws -> URL { try await storedLink(fileID: fileID) }

    func refreshedAccount(for downloadURL: URL) async throws -> CloudAccount {
        throw CloudError.requestFailed("移动云盘凭证不可用，请重新登录原账号。")
    }

    func deleteCopy(fileID: String) async throws {
        throw CloudError.requestFailed("缺少转存来源信息，未执行清理。")
    }

    func deleteCopy(fileID: String, sourceID: String, directoryID: String?) async throws {
        guard let directoryID, !directoryID.isEmpty, !["0", "/", "root"].contains(directoryID),
              !fileID.isEmpty, fileID != sourceID, fileID != directoryID, directoryID != sourceID else {
            throw CloudError.requestFailed("移动云盘副本标识异常，未执行清理。")
        }
        let files = try await listDrive(directory: directoryID)
        guard files.contains(where: { $0.id == fileID && !$0.isDirectory }) else {
            throw CloudError.requestFailed("无法确认移动云盘副本所属目录，未执行清理。")
        }
        let result = try await personalRequest("recyclebin/batchTrash", ["fileIds": [fileID]])
        let data = try resultData(result)
        if let task = string(data["taskId"]), !task.isEmpty {
            try await waitForDeletion(task)
        } else if try await listDrive(directory: directoryID).contains(where: { $0.id == fileID }) {
            throw CloudError.requestFailed("移动云盘副本清理状态未确认，请检查原账号。")
        }
    }

    private func waitForDeletion(_ task: String) async throws {
        for _ in 0..<30 {
            try Task.checkCancellation()
            let response = try await personalRequest("task/get", ["taskId": task])
            let data = try resultData(response)
            let info = try dictionary(data["taskInfo"])
            let status = string(info["status"])?.lowercased() ?? ""
            if ["failed", "error", "cancelled", "3", "4"].contains(status) {
                throw CloudError.requestFailed("移动云盘副本清理失败，请检查原账号。")
            }
            if ["success", "succeed", "completed", "done", "2"].contains(status) { return }
            try await Task.sleep(nanoseconds: 800_000_000)
        }
        throw CloudError.requestFailed("移动云盘副本清理状态未确认，请检查原账号。")
    }
}
