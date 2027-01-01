import Foundation
import Testing
import WebKit
@testable import KikiDownloader

private final class XunleiMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var paths: [String] = []
    static let cleanupTask = UUID()

    static func reset() {
        lock.lock()
        paths = []
        lock.unlock()
    }

    static func count(_ path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return paths.filter { $0 == path }.count
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.lock()
        Self.paths.append(url.path)
        let deleted = Self.paths.contains("/drive/v1/files:batchDelete")
        let checkedFolder = Self.paths.contains("/drive/v1/files/folder")
        let rootCount = Self.paths.filter { $0 == "/drive/v1/share" }.count
        Self.lock.unlock()
        let mode = request.value(forHTTPHeaderField: "X-Test-Mode") ?? ""
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryString = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        components?.percentEncodedQuery = queryString
        let query = components?.queryItems ?? []
        let parameters = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        let isGuest = mode == "guest"
        let authorization = request.value(forHTTPHeaderField: "Authorization")
        let authorized = url.host == "api-pan.xunlei.com"
            && parameters["client_id"] == XunleiDriveService.clientID
            && (isGuest ? parameters["device_id"]?.count == 32 : parameters["device_id"] == "device")
            && (isGuest ? authorization == nil
                : authorization == "Bearer token" || (mode == "access-renew" && authorization == "Bearer fresh-access"))
            && request.value(forHTTPHeaderField: "Cookie") == nil
        var status = authorized ? 200 : 400
        var result: [String: Any]
        if (mode == "access-renew" && authorization == "Bearer token") || mode == "access-still-unauthenticated" {
            status = 401
            result = ["error": "unauthenticated", "error_code": 16]
        } else if mode == "forbidden" {
            status = 403
            result = ["error": "permission_denied"]
        } else if mode == "access-write", url.path == "/drive/v1/files", request.httpMethod == "POST" {
            status = 401
            result = ["error": "unauthenticated", "error_code": 16]
        } else if mode == "source-renew", url.path == "/drive/v1/share",
           request.value(forHTTPHeaderField: "X-Captcha-Token") != "fresh" {
            status = 400
            result = ["error": "captcha_invalid"]
        } else if mode == "mutation-captcha", url.path == "/drive/v1/files", request.httpMethod == "POST" {
            status = 400
            result = ["error": "captcha_invalid"]
        } else if mode == "capacity-renew", url.path == "/drive/v1/about",
           request.value(forHTTPHeaderField: "X-Captcha-Token") != "fresh" {
            status = 400
            result = ["error": "captcha_invalid"]
        } else if mode == "captcha" || mode == "captcha-invalid" {
            status = 403
            result = ["error": mode == "captcha-invalid" ? "captcha_invalid" : "captcha_required",
                      "error_description": "private-data"]
        } else {
            switch url.path {
            case "/drive/v1/about":
                result = ["kind": "drive#about", "quota": ["usage": "3", "limit": "10"]]
            case "/drive/v1/share":
                if mode == "special-token", parameters["pass_code"] != "1+2" { status = 400 }
                if mode == "password" {
                    result = ["share_status": "PASS_CODE_ERROR", "files": []]
                } else if mode == "missing-share-token" {
                    result = ["files": [["id": "source", "name": "sample", "kind": "drive#file"]]]
                } else {
                    let token = mode == "rotating" ? "share-token-\(rootCount)" :
                        mode == "special-token" ? "share+token/=" : "share-token"
                    result = ["pass_code_token": token, "files": [
                        ["id": "source", "name": "sample", "kind": "drive#file", "size": "8"]
                    ]]
                }
            case "/drive/v1/share/detail":
                let expected = mode == "rotating" ? "share-token-\(rootCount)" :
                    mode == "special-token" ? "share+token/=" : "share-token"
                if parameters["pass_code_token"] != expected || mode == "argument-error" ||
                    mode == "argument-error-field" { status = 400 }
                if mode == "argument-error" || mode == "argument-error-field" {
                    result = ["error": "invalid_argument", "message":
                        mode == "argument-error-field" ? "invalid parent_id: private-data" : "private-data"]
                } else {
                    result = ["files": [["id": "child", "name": "child", "kind": "drive#file"]]]
                }
            case "/drive/v1/files":
                if request.httpMethod == "POST" {
                    if mode == "source-renew", request.value(forHTTPHeaderField: "X-Captcha-Token") != "fresh" {
                        status = 400
                    }
                    result = ["file": ["id": "folder"]]
                } else if parameters["parent_id"] == "folder", mode != "nonempty" {
                    result = ["files": []]
                } else {
                    result = ["files": [["id": "own", "name": "own", "kind": "drive#file", "size": "8",
                                        "hash": mode == "md5" ? "9a0364b9e99bb480dd25e1f0284c8555"
                                            : "040f06fd774092478d450774f5ba30c5da78acc8"]]]
                }
            case "/drive/v1/share/restore", "/drive/v1/files:batchDelete":
                var body = request.httpBody ?? Data()
                if body.isEmpty, let stream = request.httpBodyStream {
                    stream.open()
                    defer { stream.close() }
                    var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        guard count > 0 else { break }
                        body.append(contentsOf: buffer.prefix(count))
                    }
                }
                let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                if url.path == "/drive/v1/files:batchDelete" {
                    if payload?["ids"] as? [String] != [checkedFolder ? "folder" : "copy"] { status = 400 }
                    result = [:]
                    break
                }
                if payload?["share_id"] as? String != "abc_123-X"
                    || payload?["pass_code"] as? String != "1234"
                    || payload?["pass_code_token"] as? String !=
                        (mode == "rotating" ? "share-token-\(rootCount)" : "share-token")
                    || payload?["parent_id"] as? String != "folder"
                    || payload?["file_ids"] as? [String] != ["source"] { status = 400 }
                if mode == "restore-http-error" {
                    status = 400
                    result = ["error": "failed_precondition", "error_code": 1234,
                              "error_description": "invalid parent_id private-data"]
                } else if mode == "restore-space-error" {
                    status = 400
                    result = ["error": "share_upgrade_to_vip_super_size", "error_code": 9,
                              "details": [["type": "DRIVE_SPACE_NOT_ENOUGH"]]]
                } else if mode == "restore-device-error" {
                    status = 400
                    result = ["error_code": 9, "detail": "device not match private-data"]
                } else {
                    result = mode == "ambiguous" ? [:] :
                        ["params": ["trace_file_ids": "{\"source\":\"copy\"}"]]
                }
            case "/drive/v1/files/copy":
                result = ["id": "copy", "parent_id": mode == "wrong-parent" ? "other" : "folder",
                          "kind": "drive#file", "trashed": deleted, "web_content_link": "https://cdn.example.test/file"]
                if ["both-missing", "missing-copy", "nonempty", "renamed", "unknown-404", "folder-404", "denied"].contains(mode)
                    || (mode == "post-404" && deleted) {
                    status = 404
                    result = ["error": "file_not_found", "error_code": mode == "unknown-404" ? 6 : 5]
                }
            case "/drive/v1/files/folder":
                result = ["id": "folder", "kind": "drive#folder", "parent_id": "", "trashed": false,
                          "name": mode == "renamed" ? "other" : "Kiki-\(Self.cleanupTask.uuidString)"]
                if mode == "both-missing" || mode == "folder-404" || mode == "denied"
                    || Self.count("/drive/v1/files/folder") > 1 {
                    status = mode == "denied" ? 403 : 404
                    result = mode == "folder-404" ? [:] : ["error": "file_not_found", "error_code": 5]
                }
            default:
                status = 404
                result = [:]
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: result))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class XunleiAccountMemoryStorage: CloudAccountStorage {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data) throws { self.data = data }
}

private final class XunleiRefreshMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var validRequest = false

    static func wasValid() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return validRequest
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var bytes = request.httpBody ?? Data()
        if bytes.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                bytes.append(contentsOf: buffer.prefix(count))
            }
        }
        let body = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: String]
        let valid = request.url?.absoluteString == "https://xluser-ssl.xunlei.com/v1/auth/token"
            && request.httpMethod == "POST"
            && body?["grant_type"] == "refresh_token"
            && body?["refresh_token"] == "old-refresh"
            && body?["client_id"] == XunleiDriveService.clientID
            && request.value(forHTTPHeaderField: "X-Device-Id") == "device"
            && request.value(forHTTPHeaderField: "Cookie") == nil
        Self.lock.lock()
        Self.validRequest = valid
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: valid ? 200 : 400,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"access_token":"fresh-access","refresh_token":"new-refresh"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.serialized)
struct XunleiProviderTests {
    private func account(userID: String = "user") -> CloudAccount {
        CloudAccount(id: "xunlei:" + userID, name: "test", cookies: [], provider: .xunlei,
                     xunleiCredential: XunleiCredential(userID: userID, accessToken: "token",
                                                        deviceID: "device", captchaToken: nil))
    }

    private func client(_ mode: String = "") throws -> XunleiDriveService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        return try XunleiDriveService(account: account(), configuration: configuration)
    }

    private func reference() throws -> CloudShareReference {
        try CloudShareReference(input: "https://pan.xunlei.com/s/abc_123-X", passcode: "1234")
    }

    @Test
    func validatesShareURLAndAccountBinding() throws {
        #expect(try reference().cloud == .xunlei)
        let withPassword = try CloudShareReference(input: "https://pan.xunlei.com/s/abc?pwd=1234", passcode: "")
        #expect(withPassword.passcode == "1234")
        let override = try CloudShareReference(input: "https://pan.xunlei.com/s/abc?pwd=1234", passcode: "5678")
        #expect(override.passcode == "5678")
        #expect(XunleiProvider().shareID(from: URL(string: "https://pan.xunlei.com.example/s/abc")!) == nil)
        #expect(XunleiProvider().shareID(from: URL(string: "http://pan.xunlei.com/s/abc")!) == nil)
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device", captchaToken: nil)
        let wrong = CloudAccount(id: "xunlei:other", name: "test", cookies: [], provider: .xunlei,
                                 xunleiCredential: credential)
        #expect(throws: (any Error).self) { try XunleiDriveService(account: wrong) }
    }

    @Test
    func refreshClientSendsWebRefreshRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiRefreshMockProtocol.self]
        let credential = XunleiCredential(userID: "user", accessToken: "old-access", deviceID: "device",
                                          captchaToken: nil, refreshToken: "old-refresh")
        let result = try await XunleiRefreshClient(configuration: configuration).refresh(credential)
        #expect(XunleiRefreshMockProtocol.wasValid())
        #expect(result.accessToken == "fresh-access")
        #expect(result.refreshToken == "new-refresh")
    }

    @Test
    func browsesAndTransfersUsingExplicitMapping() async throws {
        XunleiMockProtocol.reset()
        let client = try client()
        try await client.verify()
        #expect(try await client.capacity().used == 3)
        let own = try await client.listDrive(directory: "0")
        #expect(own.first?.id == "own")
        #expect(own.first?.contentHashes.isEmpty == true)
        let share = try reference()
        let token = try await client.token(for: share)
        #expect(try await client.list(share: share, token: token, directory: "0").first?.id == "source")
        #expect(try await client.list(share: share, token: token, directory: "folder").first?.id == "child")
        let source = try await client.source(share: share, directory: "0", fileID: "source")
        let folder = try await client.createTemporaryDirectory(name: "Kiki-" + UUID().uuidString)
        let task = try await client.beginTransfer(source: source, directoryID: folder)
        #expect(try await client.transferResult(taskID: task) == "copy")
        #expect(try await client.storedLink(fileID: "copy").host == "cdn.example.test")
        try await client.deleteCopy(fileID: "copy", sourceID: "source", directoryID: folder)
        #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == 1)
    }

    @Test
    func recognizesOnlyMD5InXunleiHashField() async throws {
        let client = try client("md5")
        let files = try await client.listDrive(directory: "0")
        #expect(files.first?.contentHashes == [ContentHash.parse(
            "9a0364b9e99bb480dd25e1f0284c8555", algorithm: .md5)].compactMap { $0 })
    }

    @Test
    func guestBrowsingDoesNotSendAccountCredentials() async throws {
        XunleiMockProtocol.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "guest"]
        let service = try CloudProviders.shareService(provider: .xunlei, account: nil, configuration: configuration)
        let share = try reference()
        let token = try await service.token(for: share)
        #expect(try await service.list(share: share, token: token, directory: "0").count == 1)
    }

    @Test
    func usesNewestRootTokenForSubdirectoriesAndTransfer() async throws {
        XunleiMockProtocol.reset()
        let client = try client("rotating")
        let share = try reference()
        let original = try await client.token(for: share)
        _ = try await client.list(share: share, token: original, directory: "0")
        #expect(try await client.list(share: share, token: original, directory: "folder").first?.id == "child")
        let source = try await client.source(share: share, directory: "0", fileID: "source")
        let task = try await client.beginTransfer(source: source, directoryID: "folder")
        #expect(try await client.transferResult(taskID: task) == "copy")
    }

    @Test
    func preservesPlusInSharePasscodeAndDirectoryToken() async throws {
        XunleiMockProtocol.reset()
        let client = try client("special-token")
        let share = try CloudShareReference(input: "https://pan.xunlei.com/s/abc_123-X", passcode: "1+2")
        let token = try await client.token(for: share)
        _ = try await client.list(share: share, token: token, directory: "0")
        #expect(try await client.list(share: share, token: token, directory: "folder").first?.id == "child")
    }

    @Test
    func reportsMissingShareTokenBeforeRequestingSubdirectory() async throws {
        XunleiMockProtocol.reset()
        let client = try client("missing-share-token")
        let share = try reference()
        let token = try await client.token(for: share)
        do {
            _ = try await client.list(share: share, token: token, directory: "folder")
            Issue.record("缺少子目录访问凭据时应失败")
        } catch {
            #expect(error.localizedDescription.contains("子目录访问凭据"))
        }
        #expect(XunleiMockProtocol.count("/drive/v1/share/detail") == 0)
    }

    @Test
    func reportsSafeErrorCodeWithoutServerMessage() async throws {
        XunleiMockProtocol.reset()
        let client = try client("argument-error")
        let share = try reference()
        let token = try await client.token(for: share)
        do {
            _ = try await client.list(share: share, token: token, directory: "folder")
            Issue.record("HTTP 400 应报错")
        } catch {
            #expect(error.localizedDescription.contains("invalid_argument"))
            #expect(!error.localizedDescription.contains("private-data"))
        }
    }

    @Test
    func reportsOnlyRecognizedArgumentName() async throws {
        XunleiMockProtocol.reset()
        let client = try client("argument-error-field")
        let share = try reference()
        let token = try await client.token(for: share)
        do {
            _ = try await client.list(share: share, token: token, directory: "folder")
            Issue.record("HTTP 400 应报错")
        } catch {
            #expect(error.localizedDescription.contains("parent_id"))
            #expect(!error.localizedDescription.contains("private-data"))
        }
    }

    @Test
    func leavesAmbiguousTransfersForManualInspection() async throws {
        XunleiMockProtocol.reset()
        let client = try client("ambiguous")
        let source = try await client.source(share: reference(), directory: "0", fileID: "source")
        await #expect(throws: (any Error).self) {
            try await client.beginTransfer(source: source, directoryID: "folder")
        }
        #expect(XunleiMockProtocol.count("/drive/v1/share/restore") == 1)
        #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == 0)
    }

    @Test
    func reportsSafeTransferErrorWithoutRetryingOrExposingDetails() async throws {
        XunleiMockProtocol.reset()
        let client = try client("restore-http-error")
        let source = try await client.source(share: reference(), directory: "0", fileID: "source")
        do {
            _ = try await client.beginTransfer(source: source, directoryID: "folder")
            Issue.record("转存 HTTP 400 应报错")
        } catch {
            #expect(error.localizedDescription.contains("failed_precondition"))
            #expect(error.localizedDescription.contains("1234"))
            #expect(error.localizedDescription.contains("parent_id"))
            #expect(!error.localizedDescription.contains("private-data"))
        }
        #expect(XunleiMockProtocol.count("/drive/v1/share/restore") == 1)
        #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == 0)
    }

    @Test
    func insufficientDriveSpaceIsAnExplicitTransferRejection() async throws {
        XunleiMockProtocol.reset()
        let client = try client("restore-space-error")
        let source = try await client.source(share: reference(), directory: "0", fileID: "source")
        do {
            _ = try await client.beginTransfer(source: source, directoryID: "folder")
            Issue.record("空间不足时不应转存成功")
        } catch let error as CloudServiceError {
            guard case .rejected(9, _) = error else {
                Issue.record("空间不足应视为明确拒绝")
                return
            }
            #expect(error.localizedDescription.contains("空间不足"))
        }
        #expect(XunleiMockProtocol.count("/drive/v1/share/restore") == 1)
    }

    @Test
    func reportsRecognizedTransferValidationReasonWithoutRetrying() async throws {
        XunleiMockProtocol.reset()
        let client = try client("restore-device-error")
        let source = try await client.source(share: reference(), directory: "0", fileID: "source")
        do {
            _ = try await client.beginTransfer(source: source, directoryID: "folder")
            Issue.record("转存验证错误应报错")
        } catch {
            #expect(error.localizedDescription.contains("代码 9"))
            #expect(error.localizedDescription.contains("设备信息不匹配"))
            #expect(!error.localizedDescription.contains("private-data"))
        }
        #expect(XunleiMockProtocol.count("/drive/v1/share/restore") == 1)
    }

    @Test
    func cleanupChecksFolderEvenWhenCopyIsMissing() async throws {
        for (mode, deletes) in [("both-missing", 0), ("missing-copy", 1), ("post-404", 2), ("nonempty", 0)] {
            XunleiMockProtocol.reset()
            let service: any CloudDownloadService = try client(mode)
            let result = try await service.cleanupTransfer(fileID: "copy", sourceID: "source",
                                                           directoryID: "folder", taskID: XunleiMockProtocol.cleanupTask)
            #expect(result == (mode == "nonempty" ? .nonEmpty : .absent))
            #expect(XunleiMockProtocol.count("/drive/v1/files/folder") == (deletes > 0 ? 2 : 1))
            #expect(XunleiMockProtocol.count("/drive/v1/files") == (mode == "both-missing" ? 0 : 1))
            #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == deletes)
        }
    }

    @Test
    func cleanupRejectsAmbiguousMissingItemsAndUnverifiedFolders() async throws {
        for mode in ["unknown-404", "folder-404", "renamed", "denied"] {
            XunleiMockProtocol.reset()
            let service = try client(mode)
            await #expect(throws: (any Error).self) {
                try await service.cleanupTransfer(fileID: "copy", sourceID: "source",
                                                  directoryID: "folder", taskID: XunleiMockProtocol.cleanupTask)
            }
            #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == 0)
        }
    }

    @Test
    func neverDeletesAnUnverifiedCopy() async throws {
        XunleiMockProtocol.reset()
        let client = try client("wrong-parent")
        await #expect(throws: (any Error).self) {
            try await client.deleteCopy(fileID: "copy", sourceID: "source", directoryID: "folder")
        }
        #expect(XunleiMockProtocol.count("/drive/v1/files:batchDelete") == 0)
    }

    @Test
    func reportsValidationAndPasswordErrors() async throws {
        XunleiMockProtocol.reset()
        let captcha = try client("captcha")
        await #expect(throws: (any Error).self) { try await captcha.verify() }
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 1)
        let password = try client("password")
        await #expect(throws: (any Error).self) { try await password.token(for: reference()) }
    }

    @Test(arguments: ["captcha", "captcha-invalid"])
    func capacityValidationErrorDoesNotClaimAccountIsLoggedOut(_ mode: String) async throws {
        XunleiMockProtocol.reset()
        do {
            _ = try await client(mode).capacity()
            Issue.record("容量接口返回安全验证错误时应失败")
        } catch {
            #expect(error.localizedDescription.contains("不代表账号未登录"))
            #expect(error.localizedDescription.contains("HTTP 403"))
            #expect(error.localizedDescription.contains(mode == "captcha" ? "captcha_required" : "captcha_invalid"))
            #expect(!error.localizedDescription.contains("private-data"))
        }
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 1)
    }

    @Test @MainActor
    func capacityRenewsInvalidVerificationOnce() async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID(), refreshToken: "refresh")
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            obtained += 1
            return XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                    captchaToken: "fresh", refreshToken: "refresh")
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "capacity-renew"]
        let capacity = try await XunleiProvider().capacity(for: account, configuration: configuration)
        #expect(capacity.used == 3 && capacity.total == 10)
        #expect(obtained == 1)
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 2)
    }

    @Test @MainActor
    func capacityRenewsAccessAfter401AndRetriesOnlyOnce() async throws {
        XunleiMockProtocol.reset()
        let storage = XunleiAccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtainAccess: { _, _ in
            obtained += 1
            return XunleiCredential(userID: "user", accessToken: "fresh-access", deviceID: "device",
                                    captchaToken: "fresh")
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "access-renew"]
        let capacity = try await XunleiProvider().capacity(for: account, configuration: configuration)
        #expect(capacity.used == 3 && capacity.total == 10)
        #expect(obtained == 1)
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 2)
        #expect(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential?.accessToken == "fresh-access")
    }

    @Test @MainActor
    func capacityUsesDirectRefreshThenRetriesWithRotatedCredentials() async throws {
        XunleiMockProtocol.reset()
        let storage = XunleiAccountMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", refreshToken: "old-refresh")
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        let refreshConfiguration = URLSessionConfiguration.ephemeral
        refreshConfiguration.protocolClasses = [XunleiRefreshMockProtocol.self]
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, refresh: {
            try await XunleiRefreshClient(configuration: refreshConfiguration).refresh($0)
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "access-renew"]
        let capacity = try await XunleiProvider().capacity(for: account, configuration: configuration)
        #expect(capacity.used == 3 && capacity.total == 10)
        #expect(XunleiRefreshMockProtocol.wasValid())
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 2)
        let saved = try #require(CloudAccounts(storage: storage).account(for: .xunlei)?.xunleiCredential)
        #expect(saved.accessToken == "fresh-access")
        #expect(saved.refreshToken == "new-refresh")
    }

    @Test @MainActor
    func writeAuthenticationFailureIsNotAutomaticallyRetried() async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtainAccess: { _, _ in
            obtained += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "access-write"]
        let service = try XunleiDriveService(account: account, configuration: configuration)
        await #expect(throws: (any Error).self) {
            try await service.createTemporaryDirectory(name: "Kiki-" + UUID().uuidString)
        }
        #expect(obtained == 0)
        #expect(XunleiMockProtocol.count("/drive/v1/files") == 1)
    }

    @Test(arguments: ["access-still-unauthenticated", "forbidden"]) @MainActor
    func accessRenewalDoesNotRepeatOrHandleForbidden(_ mode: String) async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtainAccess: { _, _ in
            obtained += 1
            return XunleiCredential(userID: "user", accessToken: "fresh-access", deviceID: "device",
                                    captchaToken: "old")
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode]
        await #expect(throws: (any Error).self) {
            try await XunleiProvider().capacity(for: account, configuration: configuration)
        }
        #expect(obtained == (mode == "forbidden" ? 0 : 1))
        #expect(XunleiMockProtocol.count("/drive/v1/about") == (mode == "forbidden" ? 1 : 2))
    }

    @Test @MainActor
    func capacityDoesNotAutomaticallyHandleRequiredChallenge() async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            obtained += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "captcha"]
        await #expect(throws: (any Error).self) {
            try await XunleiProvider().capacity(for: account, configuration: configuration)
        }
        #expect(obtained == 0)
        #expect(XunleiMockProtocol.count("/drive/v1/about") == 1)
    }

    @Test @MainActor
    func sharePreparationRenewsSafeReadAndUsesUpdatedCredential() async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            obtained += 1
            return XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                    captchaToken: "fresh")
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "source-renew"]
        let service = try XunleiDriveService(account: account, configuration: configuration)
        _ = try await service.source(share: reference(), directory: "0", fileID: "source")
        #expect(try await service.createTemporaryDirectory(name: "Kiki-" + UUID().uuidString) == "folder")
        #expect(obtained == 1)
        #expect(XunleiMockProtocol.count("/drive/v1/share") == 3)
        #expect(XunleiMockProtocol.count("/drive/v1/files") == 1)
    }

    @Test @MainActor
    func writeVerificationFailureIsNotAutomaticallyRetried() async throws {
        XunleiMockProtocol.reset()
        let accounts = CloudAccounts(storage: XunleiAccountMemoryStorage())
        let credential = XunleiCredential(userID: "user", accessToken: "token", deviceID: "device",
                                          captchaToken: "old", webSessionID: UUID())
        let account = CloudAccount(id: "xunlei:user", name: "test", cookies: [], provider: .xunlei,
                                   xunleiCredential: credential)
        try accounts.add(account)
        var obtained = 0
        let previous = XunleiRenewal.shared
        defer { XunleiRenewal.shared = previous }
        XunleiRenewal.shared = XunleiRenewal(accounts: accounts, obtain: { _, _ in
            obtained += 1
            throw CloudError.invalidResponse
        }, verify: { _ in })
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [XunleiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": "mutation-captcha"]
        let service = try XunleiDriveService(account: account, configuration: configuration)
        do {
            _ = try await service.createTemporaryDirectory(name: "Kiki-" + UUID().uuidString)
            Issue.record("写入请求被拒绝时应报错")
        } catch {
            #expect(error.localizedDescription.contains("创建临时目录"))
            #expect(error.localizedDescription.contains("未自动重试"))
        }
        #expect(obtained == 0)
        #expect(XunleiMockProtocol.count("/drive/v1/files") == 1)
    }

    @Test @MainActor
    func savedWebSessionCanBeReopenedWithoutSharingOtherAccounts() async throws {
        guard #available(macOS 14.0, *) else { return }
        let session = UUID()
        let otherSession = UUID()
        do {
            let first = CloudWebLoginModel(provider: .xunlei, webSessionID: session)
            let reopened = CloudWebLoginModel(provider: .xunlei, webSessionID: session)
            let other = CloudWebLoginModel(provider: .xunlei, webSessionID: otherSession)
            defer {
                first.close()
                reopened.close()
                other.close()
            }
            first.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
            for _ in 0..<100 {
                if first.pageLoaded { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            #expect(first.pageLoaded)
            _ = try await first.webView.evaluateJavaScript("""
                localStorage.setItem('current_sub', 'user');
                localStorage.setItem('deviceid', 'device');
                localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6@user',
                  JSON.stringify({sub:'user', access_token:'token', refresh_token:'refresh'}));
                localStorage.setItem('captcha_Xqp0kJBXWhwaTpB6',
                  JSON.stringify({token:'fresh'}));
                """)
            for model in [reopened, other] {
                model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
                for _ in 0..<100 {
                    if model.pageLoaded { break }
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
                #expect(model.pageLoaded)
            }
            let credential = try await reopened.readXunleiCredential()
            #expect(credential.userID == "user")
            #expect(credential.captchaToken == "fresh")
            #expect(credential.refreshToken == "refresh")
            await #expect(throws: (any Error).self) { try await other.readXunleiCredential() }
        }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        try await WKWebsiteDataStore.remove(forIdentifier: session)
        try await WKWebsiteDataStore.remove(forIdentifier: otherSession)
    }

    @Test @MainActor
    func webVerificationClearsOnlyRejectedOrExpiredTokens() async throws {
        let model = CloudWebLoginModel(provider: .xunlei)
        defer { model.close() }
        model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
        for _ in 0..<100 {
            if model.pageLoaded { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(model.pageLoaded)
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('captcha_Xqp0kJBXWhwaTpB6', JSON.stringify({token:'old'}));
            sessionStorage.setItem('captcha_Xqp0kJBXWhwaTpB6', JSON.stringify({token:'new'}));
            localStorage.setItem('unrelated', 'keep');
            """)
        #expect(try await !model.clearRejectedXunleiVerification("old"))
        let original = try await model.webView.evaluateJavaScript(
            "JSON.parse(localStorage.getItem('captcha_Xqp0kJBXWhwaTpB6')).token"
        ) as? String
        #expect(original == "old")
        _ = try await model.webView.evaluateJavaScript("""
            sessionStorage.setItem('captcha_Xqp0kJBXWhwaTpB6',
              JSON.stringify({token:'expired', expires_at:'2020-01-01T00:00:00Z'}));
            """)
        #expect(try await model.clearRejectedXunleiVerification("old"))
        let cleared = try await model.webView.evaluateJavaScript("""
            localStorage.getItem('captcha_Xqp0kJBXWhwaTpB6') === null &&
            sessionStorage.getItem('captcha_Xqp0kJBXWhwaTpB6') === null &&
            localStorage.getItem('unrelated') === 'keep'
            """) as? Bool
        #expect(cleared == true)
    }

    @Test @MainActor
    func webLoginRejectsMismatchedAccountIdentity() async throws {
        let model = CloudWebLoginModel(provider: .xunlei)
        defer { model.close() }
        model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
        for _ in 0..<100 {
            if model.pageLoaded { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(model.pageLoaded)
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('current_sub', 'user');
            localStorage.setItem('deviceid', 'device');
            localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6@user',
              JSON.stringify({sub:'other', access_token:'token'}));
            """)
        await #expect(throws: (any Error).self) { try await model.readXunleiCredential() }
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6@user',
              JSON.stringify({sub:'user', client_id:'different-client', access_token:'token',
                              refresh_token:'other-refresh'}));
            """)
        await #expect(throws: (any Error).self) { try await model.readXunleiCredential() }
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6@user',
              JSON.stringify({sub:'user', access_token:'token'}));
            """)
        let credential = try await model.readXunleiCredential()
        #expect(credential.userID == "user")
        #expect(credential.accessToken == "token")
    }

    @Test @MainActor
    func webLoginReadsNestedCredentialsFromSessionStorage() async throws {
        let model = CloudWebLoginModel(provider: .xunlei)
        defer { model.close() }
        model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
        for _ in 0..<100 {
            if model.pageLoaded { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(model.pageLoaded)
        _ = try await model.webView.evaluateJavaScript("""
            sessionStorage.setItem('current_sub', 'user');
            sessionStorage.setItem('deviceid', 'device');
            sessionStorage.setItem('credentials_Xqp0kJBXWhwaTpB6@user',
              JSON.stringify({data: JSON.stringify({accessToken: 'token'})}));
            """)
        let credential = try await model.readXunleiCredential()
        #expect(credential.userID == "user")
        #expect(credential.accessToken == "token")

        _ = try await model.webView.evaluateJavaScript("""
            sessionStorage.removeItem('current_sub');
            sessionStorage.removeItem('credentials_Xqp0kJBXWhwaTpB6@user');
            sessionStorage.setItem('credentials_Xqp0kJBXWhwaTpB6',
              JSON.stringify({sub: 'user', credentials: {token: 'new-token'}}));
            """)
        let generic = try await model.readXunleiCredential()
        #expect(generic.userID == "user")
        #expect(generic.accessToken == "new-token")
    }

    @Test @MainActor
    func webLoginRejectsAmbiguousIdentityAndReportsMissingDevice() async throws {
        let model = CloudWebLoginModel(provider: .xunlei)
        defer { model.close() }
        model.webView.loadHTMLString("<html></html>", baseURL: URL(string: "https://pan.xunlei.com/")!)
        for _ in 0..<100 {
            if model.pageLoaded { break }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        #expect(model.pageLoaded)
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('current_sub', 'user');
            localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6',
              JSON.stringify({sub: 'other', access_token: 'token'}));
            """)
        await #expect(throws: (any Error).self) { try await model.readXunleiCredential() }
        _ = try await model.webView.evaluateJavaScript("""
            localStorage.setItem('credentials_Xqp0kJBXWhwaTpB6',
              JSON.stringify({sub: 'user', access_token: 'token'}));
            """)
        do {
            _ = try await model.readXunleiCredential()
            Issue.record("缺少设备信息时不应接受凭证")
        } catch {
            #expect(error.localizedDescription.contains("设备信息"))
        }
    }
}
