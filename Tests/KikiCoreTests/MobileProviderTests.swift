import Foundation
import Testing
@testable import KikiDownloader

private final class MobileMockProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url else { throw CloudError.invalidResponse }
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    if count <= 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let encrypted = url.host == "share-kd-njs.yun.139.com"
            let body = try JSONSerialization.jsonObject(with: encrypted ? MobileWire.decrypt(data) : data) as? [String: Any]
            let mode = request.value(forHTTPHeaderField: "X-Test-Mode") ?? ""
            let auth = request.value(forHTTPHeaderField: "Authorization")
            let signed = request.value(forHTTPHeaderField: "mcloud-sign") != nil
            let result: [String: Any]
            switch url.path {
            case "/hcy/file/list":
                guard auth != nil, signed, let body, let parent = body["parentFileId"] as? String else {
                    throw CloudError.invalidResponse
                }
                let info = body["pageInfo"] as? [String: Any]
                let cursor = info?["pageCursor"] as? String
                if parent == "/" {
                    var first: [[String: Any]] = [["fileId": "own", "name": "own.txt", "type": "file", "size": 7]]
                    if let name = request.value(forHTTPHeaderField: "X-Test-Folder-Name") {
                        first.append(["fileId": "temp", "name": name, "type": "folder"])
                    }
                    result = ["code": "0", "data": cursor == nil
                              ? ["items": first,
                                 "nextPageCursor": "next"]
                              : ["items": [["fileId": "folder", "name": "folder", "type": "folder"]],
                                 "nextPageCursor": "null"]]
                } else if parent == "temp" {
                    result = ["code": "0", "data": ["items": mode == "wrong-directory" ? [] :
                        [["fileId": "copy", "name": "copy.txt", "type": "file"]]]]
                } else { throw CloudError.invalidResponse }
            case "/hcy/file/getDownloadUrl":
                guard auth != nil, signed else { throw CloudError.invalidResponse }
                result = ["code": "0", "data": ["url": "https://download.example.test/file"]]
            case "/hcy/file/create":
                guard auth != nil, signed, body?["parentFileId"] as? String == "/" else {
                    throw CloudError.invalidResponse
                }
                result = ["code": "0", "data": ["fileId": "temp"]]
            case "/hcy/recyclebin/batchTrash":
                guard auth != nil, signed, body?["fileIds"] as? [String] == ["copy"],
                      mode != "wrong-directory" else { throw CloudError.invalidResponse }
                result = ["code": "0", "data": mode == "missing-delete-task" ? [:] : ["taskId": "delete-task"]]
            case "/hcy/task/get":
                result = ["code": "0", "data": ["taskInfo": ["status": "success"]]]
            case "/user/disk/quota/detail":
                guard auth != nil, signed,
                      !(request.value(forHTTPHeaderField: "Cookie") ?? "").contains("private-subdomain") else {
                    throw CloudError.invalidResponse
                }
                result = ["code": "0", "data": ["usedSize": 2, "diskSize": 10]]
            case let path where path.hasSuffix("/IOutLink/getOutLinkGeneral"):
                guard auth == nil, !signed else { throw CloudError.invalidResponse }
                result = ["resultCode": "0", "data": ["getOutLinkGeneralResp": ["outLinkGeneral": []]]]
            case let path where path.hasSuffix("/IOutLink/getOutLinkInfoV6"):
                guard auth == nil, !signed, let inner = body?["getOutLinkInfoReq"] as? [String: Any],
                      inner["pCaID"] as? String == "root", let start = inner["bNum"] as? Int else {
                    throw CloudError.invalidResponse
                }
                if mode == "malformed-list" {
                    result = ["resultCode": "0", "data": ["getOutLinkInfoResp": ["coLst": "bad"]]]
                } else if start == 1 {
                    let files = (0..<200).map { ["coID": "file\($0)", "coName": "file\($0)", "coSize": 7] }
                    result = ["resultCode": "0", "data": ["getOutLinkInfoResp": ["coLst": files]]]
                } else {
                    result = ["resultCode": "0", "data": ["getOutLinkInfoResp": [
                        "caLst": [["caID": "folder", "caName": "folder"]]
                    ]]]
                }
            case let path where path.hasSuffix("/IOutLink/dlFromOutLinkV3"):
                guard auth != nil, signed else { throw CloudError.invalidResponse }
                result = ["resultCode": "0", "data": ["redrUrl": "https://download.example.test/file"]]
            case let path where path.hasSuffix("/IBatchOprTask/createOuterLinkBatchOprTask"):
                guard auth != nil, signed,
                      let inner = body?["createOuterLinkBatchOprTaskReq"] as? [String: Any],
                      let info = inner["taskInfo"] as? [String: Any],
                      info["newCatalogID"] as? String == "temp",
                      info["contentInfoList"] as? [String] == ["/source"] else {
                    throw CloudError.invalidResponse
                }
                result = ["resultCode": "0", "data": ["taskID": "task"]]
            case let path where path.hasSuffix("/IBatchOprTask/queryBatchOprTaskDetail"):
                guard auth != nil, signed else { throw CloudError.invalidResponse }
                let entry = ["srcId": mode == "wrong-source" ? "other" : "source",
                             "rstId": "copy", "reason": "0"]
                result = ["resultCode": "0", "data": [
                    "batchOprTask": ["taskStatus": mode == "failed-task" ? "3" : "2", "progress": 100],
                    "contentList": ["idRspInfo": [entry]]
                ]]
            default:
                throw CloudError.invalidResponse
            }
            let json = try JSONSerialization.data(withJSONObject: result)
            let payload = encrypted ? Data(try MobileWire.encrypt(json).utf8) : json
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite
struct MobileProviderTests {
    private func configuration(_ mode: String = "", folderName: String? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MobileMockProtocol.self]
        var headers = ["X-Test-Mode": mode]
        if let folderName { headers["X-Test-Folder-Name"] = folderName }
        configuration.httpAdditionalHeaders = headers
        return configuration
    }

    private func cookie(_ name: String, _ value: String, domain: String = ".139.com") -> HTTPCookie {
        HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/", .secure: "TRUE"])!
    }

    private func cookies() -> [HTTPCookie] {
        [cookie("auth_token", "test-token"),
         cookie("ORCHES-I-ACCOUNT-ENCRYPT", Data("123456789".utf8).base64EncodedString()),
         cookie("analytics", "first"),
         cookie("analytics", "second", domain: "personal-kd-njs.yun.139.com"),
         cookie("subdomain", "private-subdomain", domain: "personal-kd-njs.yun.139.com")]
    }

    private func account() -> CloudAccount {
        CloudAccount(id: "mobile:test", name: "test", cookies: cookies().map(CloudCookie.init),
                     provider: .mobile, mobileUserID: "123456789")
    }

    @Test
    func parsesLinksAndPasscodes() throws {
        for input in ["https://yun.139.com/w/i/abc123", "https://yun.139.com/m/i?abc123",
                      "https://yun.139.com/shareweb/x/w/i/abc123", "https://caiyun.139.com/w/abc123",
                      "https://yun.139.com/share?linkID=abc123"] {
            #expect(try CloudShareReference(input: input, passcode: "").id == "abc123")
        }
        let share = try CloudShareReference(input: "https://yun.139.com/w/i/abc123 提取码：a123", passcode: "")
        #expect(share.passcode == "a123")
        let mobileLink = try CloudShareReference(input: "https://yun.139.com/m/i?abc123&pwd=b123", passcode: "")
        #expect(mobileLink.id == "abc123" && mobileLink.passcode == "b123")
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://yun.139.com/w/i/abc123?pwd=a&pwd=b", passcode: "")
        }
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://yun.139.com/w/login", passcode: "")
        }
    }

    @Test
    func loginDriveAndCapacity() async throws {
        let verified = try await MobileProvider.verify(cookies: cookies(), configuration: configuration())
        #expect(verified.mobileUserID == "123456789")
        let service = try MobileDriveService(account: verified, configuration: configuration())
        #expect(try await service.listDrive(directory: "0").map(\.id) == ["own", "folder"])
        #expect(try await service.storedLink(fileID: "own").host == "download.example.test")
        #expect(try await service.capacity().used == 2 * 1_048_576)
        let wrong = CloudAccount(id: "mobile:wrong", name: "wrong", cookies: cookies().map(CloudCookie.init),
                                 provider: .mobile, mobileUserID: "987654321")
        #expect(throws: (any Error).self) { try MobileDriveService(account: wrong, configuration: configuration()) }
        let oldAccount = Data(#"{"id":"old","name":"old","cookies":[]}"#.utf8)
        #expect(try JSONDecoder().decode(CloudAccount.self, from: oldAccount).mobileUserID == nil)
    }

    @Test
    func browsesEncryptedSharePages() async throws {
        let service = try MobileDriveService(guest: configuration())
        let share = try CloudShareReference(input: "https://yun.139.com/w/i/abc123", passcode: "")
        let token = try await service.token(for: share)
        #expect(token.isEmpty)
        let entries = try await service.list(share: share, token: token, directory: "0")
        #expect(entries.count == 201)
        #expect(entries.last?.isDirectory == true)
        let invalid = try MobileDriveService(guest: configuration("malformed-list"))
        await #expect(throws: (any Error).self) { try await invalid.list(share: share, token: "", directory: "0") }
    }

    @Test
    func transfersAndOnlyDeletesConfirmedCopy() async throws {
        let name = "Kiki-\(UUID().uuidString)"
        let service = try MobileDriveService(account: account(), configuration: configuration(folderName: name))
        let source = CloudShareSource(shareID: "abc123", fileID: "source", shareToken: "", fileToken: "source")
        #expect(try await service.directLink(source: source).host == "download.example.test")
        let folder = try await service.createTemporaryDirectory(name: name)
        let unconfirmed = try MobileDriveService(account: account(), configuration: configuration())
        await #expect(throws: (any Error).self) { try await unconfirmed.createTemporaryDirectory(name: name) }
        let task = try await service.beginTransfer(source: source, directoryID: folder, directoryName: name)
        #expect(try await service.transferResult(taskID: task) == "copy")
        try await service.deleteCopy(fileID: "copy", sourceID: "source", directoryID: folder)
        await #expect(throws: (any Error).self) {
            try await service.deleteCopy(fileID: "source", sourceID: "source", directoryID: folder)
        }
        for mode in ["wrong-source", "failed-task"] {
            let bad = try MobileDriveService(account: account(), configuration: configuration(mode))
            await #expect(throws: CloudError.self) { try await bad.transferResult(taskID: task) }
        }
        let wrong = try MobileDriveService(account: account(), configuration: configuration("wrong-directory"))
        await #expect(throws: (any Error).self) {
            try await wrong.deleteCopy(fileID: "copy", sourceID: "source", directoryID: folder)
        }
        let uncertain = try MobileDriveService(account: account(), configuration: configuration("missing-delete-task"))
        await #expect(throws: (any Error).self) {
            try await uncertain.deleteCopy(fileID: "copy", sourceID: "source", directoryID: folder)
        }
    }
}
