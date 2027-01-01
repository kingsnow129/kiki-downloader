import Foundation
import Testing
@testable import KikiDownloader

private struct UCAccountMemoryStorage: CloudAccountStorage {
    func read() throws -> Data? { nil }
    func write(_ data: Data) throws {}
}

private final class UCMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func bodyObject() -> [String: Any]? {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode")
        let isTransferDetail = url.path.hasSuffix("/transfer_share/detail")
        var status = 200
        let body: [String: Any]
        let validCookie = mode == "guest" ? cookie.isEmpty : cookie.contains("__pus=uc-test")
        if url.host != "pc-api.uc.cn" || value("pr") != "UCBrowser"
            || !validCookie || cookie.contains("quark-secret")
            || request.value(forHTTPHeaderField: "Referer") != (isTransferDetail ? "https://fast.uc.cn/" : "https://drive.uc.cn/")
            || request.value(forHTTPHeaderField: "Origin") != (isTransferDetail ? "https://fast.uc.cn" : "https://drive.uc.cn")
            || request.value(forHTTPHeaderField: "User-Agent") != CloudProvider.uc.userAgent {
            body = ["code": 1, "message": "invalid provider request"]
        } else if url.path.hasSuffix("/share/sharepage/token"), request.httpMethod == "POST" {
            if mode == "http-token" {
                status = 400
                body = ["code": 14001]
            } else {
                body = ["code": 0, "data": ["stoken": mode == "invalid-token" ? 7 : "token+a/b==" as Any]]
            }
        } else if isTransferDetail, request.httpMethod == "GET", value("entry") == "ft",
                  value("pwd_id") == "abc123", value("stoken") == "token+a/b==",
                  URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQuery?.contains("stoken=token%2Ba/b%3D%3D") == true,
                  ["0", "child"].contains(value("pdir_fid") ?? ""),
                  value("fetch_file_list") == "1", value("passcode") == "",
                  value("_size") == "50", value("_fetch_total") == "1",
                  value("_fetch_task") == "1", value("_fetch_share") == "1" {
            let page = value("_page")
            if mode == "http-transfer" {
                status = 400
                body = ["code": 14001]
            } else if mode == "transfer-missing" {
                body = ["code": 0, "data": [:]]
            } else if mode == "transfer-paged", page == "1" {
                body = ["code": 0, "data": ["list": [
                    ["fid": "other", "file_name": "other", "dir": false, "share_fid_token": "other-token"]
                ]], "metadata": ["_total": 2]]
            } else if page == "1" || (mode == "transfer-paged" && page == "2") {
                var file: [String: Any] = ["fid": "file", "file_name": "file", "dir": false]
                if mode != "transfer-no-token" { file["share_fid_token"] = "bound-token" }
                let listing: [String: Any] = mode == "transfer-nested"
                    ? ["detail_info": ["list": [file]]] : ["list": [file]]
                body = ["code": 0, "data": listing,
                        "metadata": ["_total": mode == "transfer-paged" ? 2 : 1]]
            } else {
                body = ["code": 1, "message": "unexpected transfer page"]
            }
        } else if url.path.hasSuffix("/share/sharepage/v2/detail"), request.httpMethod == "POST",
                  value("ve") == "2.5.20", let payload = bodyObject(),
                  payload["pwd_id"] as? String == "abc123", payload["passcode"] as? String == "",
                  let page = payload["page"] as? Int, payload["size"] as? Int == 50,
                  payload["force"] as? Int == 0, payload["fetch_total"] as? Int == 1,
                  payload["fetch_banner"] as? Int == 1, payload["fetch_share"] as? Int == 1,
                  payload["stoken"] == nil,
                  payload["pdir_fid"] == nil || payload["pdir_fid"] as? String == "child" {
            if mode == "missing-list" {
                body = ["code": 0, "data": ["detail_info": ["private-name": "private-value"]]]
            } else if mode == "missing-detail" {
                body = ["code": 0, "data": [:]]
            } else if mode == "null-list" {
                body = ["code": 0, "data": ["detail_info": ["list": NSNull()]]]
            } else if mode == "object-list" {
                body = ["code": 0, "data": ["detail_info": ["list": [:]]]]
            } else if mode == "incomplete" && page == 2 {
                body = ["code": 0, "data": ["detail_info": ["list": []]], "metadata": ["_total": 2]]
            } else if mode == "paged", page == 2 {
                body = ["code": 0, "data": ["detail_info": ["list": [
                    ["fid": "second", "file_name": "second", "dir": false]
                ]]], "metadata": ["_total": 2]]
            } else if mode == "no-total" {
                let count = page == 1 ? 50 : 1
                let entries = (0..<count).map { index in
                    ["fid": "\(page)-\(index)", "file_name": "file", "dir": false] as [String: Any]
                }
                body = ["code": 0, "data": ["detail_info": ["list": entries]]]
            } else if payload["pdir_fid"] as? String == "child" {
                body = ["code": 0, "data": ["detail_info": ["list": []]], "metadata": ["_total": 0]]
            } else if page == 1 {
                body = ["code": 0, "data": ["detail_info": ["list": [
                    ["fid": mode == "invalid-entry" ? "private-id" : "file",
                     "file_name": "private-name", "size": 7,
                     "dir": mode == "invalid-entry" ? "private-value" : false as Any,
                     "share_fid_token": "browse-token"]
                ]]], "metadata": ["_total": ["incomplete", "paged"].contains(mode) ? 2 : 1]]
            } else {
                body = ["code": 1, "message": "unexpected page"]
            }
        } else if url.path.hasSuffix("/file/sort"), request.httpMethod == "GET" {
            body = ["code": 0, "data": ["list": [
                ["fid": "own", "file_name": "own.txt", "size": 7, "dir": false,
                 "md5": "9A0364B9E99BB480DD25E1F0284C8555"]
            ]], "metadata": ["_total": 1]]
        } else if url.path.hasSuffix("/file/download"), request.httpMethod == "POST",
                  value("sys") == "win32", value("ve") == "1.8.8",
                  let payload = bodyObject(),
                  value("entry") != "ft" || (payload["fids_token"] as? [String] == ["bound-token"]
                                             && payload["stoken"] as? String == "token+a/b==") {
            body = ["code": 0, "data": ["list": [
                ["fid": value("entry") == "ft" ? "file" : "own",
                 "download_url": "https://download.example.test/file",
                 "file_md5": "9A0364B9E99BB480DD25E1F0284C8555"]
            ]]]
        } else if url.path.hasSuffix("/share/sharepage/save"), request.httpMethod == "POST",
                  let payload = bodyObject(), payload["fid_list"] as? [String] == ["file"],
                  payload["fid_token_list"] as? [String] == ["bound-token"],
                  payload["stoken"] as? String == "token+a/b==", payload["pdir_fid"] as? String == "child" {
            body = ["code": 0, "data": ["task_id": "save-task"]]
        } else {
            body = ["code": 1, "message": "unexpected request"]
        }
        let data = try! JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite
struct UCProviderTests {
    @Test
    func guestBrowsesShareWithoutAccount() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "guest"]
        let client = try CloudProviders.shareService(provider: .uc, account: nil, configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let token = try await client.token(for: share)
        #expect(try await client.list(share: share, token: token, directory: "0").count == 1)
        #expect(try await client.list(share: share, token: token, directory: "child").isEmpty)
    }

    private func account() -> CloudAccount {
        let cookie = HTTPCookie(properties: [
            .name: "__pus", .value: "uc-test", .domain: ".uc.cn", .path: "/", .secure: "TRUE"
        ])!
        return CloudAccount(id: "uc:test", name: "UC", cookies: [CloudCookie(cookie)], provider: .uc)
    }

    @Test
    func browsesSharesAndOwnDriveAndGetsLinks() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let source = try await client.source(share: share, directory: "0", fileID: "file")
        let direct = try await client.directLink(source: source)
        #expect(direct.host == "download.example.test")
        #expect(await client.downloadHashes(for: direct) ==
                [ContentHash.parse("9a0364b9e99bb480dd25e1f0284c8555", algorithm: .md5)].compactMap { $0 })
        let own = try await client.listDrive(directory: "0")
        #expect(own.map(\.id) == ["own"])
        let directHashes = await client.downloadHashes(for: direct)
        #expect(own.first?.contentHashes == directHashes)
        let stored = try await client.storedLink(fileID: "own")
        #expect(stored.host == "download.example.test")
        #expect(await client.downloadHashes(for: stored).count == 1)
        #expect(share.cloud == .uc)
    }

    @Test(arguments: ["transfer-paged", "transfer-nested"])
    func sourceUsesBoundUCTransferToken(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let source = try await client.source(share: share, directory: "child", fileID: "file")
        #expect(source.fileToken == "bound-token")
        #expect(try await client.directLink(source: source).host == "download.example.test")
        #expect(try await client.beginTransfer(source: source, directoryID: "folder") == "save-task")
    }

    @Test(arguments: ["transfer-missing", "transfer-no-token"])
    func rejectsUnavailableUCTransferToken(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        await #expect(throws: CloudError.self) {
            try await client.source(share: share, directory: "0", fileID: "file")
        }
    }

    @Test(arguments: ["http-token", "http-transfer"])
    func identifiesUCPreparationHTTPFailure(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        do {
            _ = try await client.source(share: share, directory: "0", fileID: "file")
            Issue.record("Expected an error")
        } catch {
            let message = error.localizedDescription
            #expect(message.contains(mode == "http-token" ? "获取分享凭证" : "读取下载文件列表"))
            #expect(message.contains("HTTP 400"))
            #expect(message.contains("14001"))
            #expect(!message.contains("token+a/b=="))
        }
    }

    @Test @MainActor
    func ucShareUsesUCAccountWithoutChangingSelectedQuarkAccount() async throws {
        let accounts = CloudAccounts(storage: UCAccountMemoryStorage())
        try accounts.add(account())
        try accounts.add(CloudAccount(id: "quark:1", name: "Quark", cookies: []))
        let reference = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let selected = try #require(accounts.account(for: reference.cloud))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        let client = try CloudProviders.service(account: selected, configuration: configuration)
        let token = try await client.token(for: reference)
        let entries = try await client.list(share: reference, token: token, directory: "0")
        #expect(entries.map(\.id) == ["file"])
        #expect(try await client.list(share: reference, token: token, directory: "child").isEmpty)
        #expect(accounts.selectedID == "quark:1")
    }

    @Test
    func isolatesCookiesAndRejectsMismatchedShare() async throws {
        let uc = account()
        let jar = try CloudCookieJar(account: uc, storage: URLSessionConfiguration.ephemeral.httpCookieStorage)
        #expect(jar.header(for: URL(string: "https://pc-api.uc.cn/")!) != nil)
        #expect(jar.header(for: URL(string: "https://drive-pc.quark.cn/")!) == nil)
        #expect(jar.header(for: URL(string: "https://uc.cn.example.test/")!) == nil)
        let reference = try CloudShareReference(input: "https://pan.quark.cn/s/abc123", passcode: "")
        let client = try CloudProviders.service(account: uc)
        await #expect(throws: CloudError.self) { try await client.token(for: reference) }
    }

    @Test(arguments: ["paged", "no-total"])
    func readsUCSharePages(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let entries = try await client.list(share: share, token: "token", directory: "0")
        #expect(entries.count == (mode == "paged" ? 2 : 51))
        #expect(entries.last?.id == (mode == "paged" ? "second" : "2-0"))
    }

    @Test(arguments: ["invalid-token", "invalid-entry", "incomplete", "missing-detail", "missing-list", "null-list", "object-list"])
    func shareErrorsIdentifyStageWithoutExposingResponseValues(mode: String) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UCMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        let client = try CloudProviders.service(account: account(), configuration: configuration)
        let share = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        do {
            let token = try await client.token(for: share)
            _ = try await client.list(share: share, token: token, directory: "0")
            Issue.record("Expected an error")
        } catch {
            let message = error.localizedDescription
            switch mode {
            case "invalid-token":
                #expect(message.contains("获取分享凭证"))
                #expect(message.contains("stoken"))
            case "invalid-entry":
                #expect(message.contains("读取分享列表"))
                #expect(message.contains("dir"))
            case "missing-list":
                #expect(message.contains("缺少字段（字段：list）"))
            case "missing-detail":
                #expect(message.contains("缺少字段（字段：detail_info）"))
            case "null-list":
                #expect(message.contains("字段值为空（字段：list）"))
            case "object-list":
                #expect(message.contains("字段类型不符（字段：list）"))
            default:
                #expect(message.contains("目录数量不一致"))
                #expect(message.contains("已读取 1 项"))
                #expect(message.contains("服务端报告 2 项"))
            }
            #expect(!message.contains("private-id"))
            #expect(!message.contains("private-name"))
            #expect(!message.contains("private-value"))
        }
    }

    @Test
    func legacyRecordsDefaultToQuarkAndUCRoundTrips() throws {
        let decoder = JSONDecoder()
        let legacy = try decoder.decode(CloudShareReference.self,
                                        from: Data(#"{"id":"abc123","passcode":""}"#.utf8))
        #expect(legacy.cloud == .quark)
        let uc = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        let restored = try decoder.decode(CloudShareReference.self, from: JSONEncoder().encode(uc))
        #expect(restored.cloud == .uc)
        #expect(restored.url == "https://drive.uc.cn/s/abc123")
    }

    @Test
    func cloudTaskStatePreservesTransferAndProvider() throws {
        let decoder = JSONDecoder()
        let uc = try CloudShareReference(input: "https://drive.uc.cn/s/abc123", passcode: "")
        var ucTask = DownloadItem(id: UUID(), url: URL(string: uc.url)!,
                                  directory: URL(fileURLWithPath: "/tmp/"), name: "file")
        ucTask.cloudShare = CloudShareDownloadState(accountID: "uc:1", reference: uc, directoryID: "0",
                                               fileID: "file", fileSize: 7, phase: .copied,
                                               temporaryFolderID: "folder", copiedFileID: "copy")
        let encoded = try JSONEncoder().encode(ucTask)
        let roundTrip = try decoder.decode(DownloadItem.self, from: encoded)
        #expect(roundTrip.cloud == .uc)
        #expect(roundTrip.cloudShare?.copiedFileID == "copy")
        let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["cloudShare"] != nil)
        #expect(object["quark"] == nil)

        ucTask.cloudShare = nil
        ucTask.cloudDrive = CloudDriveDownloadState(accountID: "uc:1", fileID: "file",
                                                    fileSize: 7, provider: .uc)
        let driveData = try JSONEncoder().encode(ucTask)
        let drive = try decoder.decode(DownloadItem.self, from: driveData)
        #expect(drive.cloud == .uc)
        #expect(drive.cloudDrive?.fileID == "file")
        let driveObject = try #require(JSONSerialization.jsonObject(with: driveData) as? [String: Any])
        #expect(driveObject["cloudDrive"] != nil)
        #expect(driveObject["quarkDrive"] == nil)
    }
}
