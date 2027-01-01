import Foundation
import Testing
@testable import KikiDownloader

private final class TianyiMemoryStorage: CloudAccountStorage {
    var data: Data?
    var failWrite = false
    func read() throws -> Data? { data }
    func write(_ data: Data) throws {
        if failWrite { throw CloudError.invalidKeychainData }
        self.data = data
    }
}

private final class TianyiMockProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var deleted = Set<String>()

    private static func markDeleted(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        deleted.insert(key)
    }

    private static func isDeleted(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return deleted.contains(key)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            guard let url = request.url, url.host == "cloud.189.cn" else { throw CloudError.invalidResponse }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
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
            var bodyParts = URLComponents()
            bodyParts.percentEncodedQuery = String(data: data, encoding: .utf8)
            let fields = bodyParts.queryItems ?? []
            func field(_ name: String) -> String? { fields.first { $0.name == name }?.value }
            let mode = request.value(forHTTPHeaderField: "X-Test-Mode") ?? ""
            let folder = request.value(forHTTPHeaderField: "X-Test-Folder") ?? ""
            let key = request.value(forHTTPHeaderField: "X-Test-ID") ?? ""
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            var headers: [String: String] = [:]
            let result: Any
            switch url.path {
            case "/api/open/user/getUserInfoForPortal.action":
                guard cookie.contains("COOKIE_LOGIN_USER=old") else { throw CloudError.invalidResponse }
                headers["Set-Cookie"] = "COOKIE_LOGIN_USER=rotated; Path=/; Secure"
                result = ["userId": "user"]
            case "/api/portal/getUserSizeInfo.action":
                guard cookie.contains("COOKIE_LOGIN_USER=old")
                    || (mode == "concurrent" && cookie.contains("COOKIE_LOGIN_USER=rotated")) else {
                    throw CloudError.invalidResponse
                }
                if cookie.contains("COOKIE_LOGIN_USER=old") {
                    headers["Set-Cookie"] = "COOKIE_LOGIN_USER=rotated; Path=/; Secure"
                }
                result = ["cloudCapacityInfo": ["totalSize": "100", "usedSize": "7"]]
            case "/api/open/share/getShareInfoByCodeV2.action":
                guard value("shareCode") == "share" else { throw CloudError.invalidResponse }
                result = ["shareId": "shareid", "fileId": "root", "isFolder": true, "shareMode": 1,
                          "needAccessCode": true]
            case "/api/open/share/checkAccessCode.action":
                guard value("shareCode") == "share", value("accessCode") == "1234" else {
                    throw CloudError.invalidResponse
                }
                result = ["shareId": "shareid"]
            case "/api/open/share/listShareDir.action":
                guard cookie.contains("share_shareid=1234"), value("shareId") == "shareid",
                      value("fileId") == "root" else { throw CloudError.invalidResponse }
                result = ["fileListAO": ["count": 1, "folderList": [],
                                          "fileList": [["id": "source", "name": "a+b.txt", "size": "7",
                                                        "md5": "9A0364B9E99BB480DD25E1F0284C8555"]]]]
            case "/api/open/file/listFiles.action":
                guard cookie.contains("COOKIE_LOGIN_USER=") else { throw CloudError.invalidResponse }
                if mode == "verify-rotation", !cookie.contains("COOKIE_LOGIN_USER=rotated") {
                    throw CloudError.invalidResponse
                }
                if mode == "verify-other", !cookie.contains("COOKIE_LOGIN_USER=other") {
                    throw CloudError.invalidResponse
                }
                if value("folderId") == "-11" {
                    if mode == "sync-root" {
                        result = ["fileListAO": ["count": 1, "folderList": [["id": "0", "name": "我的同步"]],
                                                 "fileList": []]]
                    } else if mode == "pagination" {
                        let page = value("pageNum") == "1"
                            ? (0..<60).map { ["id": "file\($0)", "name": "file\($0)"] }
                            : [["id": "last", "name": "last"]]
                        result = ["fileListAO": ["count": 61, "folderList": [], "fileList": page]]
                    } else {
                        let folders: [[String: Any]] = folder.isEmpty ? []
                            : [["id": "temp", "name": mode == "wrong-folder" ? "other" : folder]]
                        result = ["fileListAO": ["count": folders.count, "folderList": folders, "fileList": []]]
                    }
                } else if mode == "sync-root", value("folderId") == "0" {
                    result = ["fileListAO": ["count": 1, "folderList": [],
                                             "fileList": [["id": "copy", "name": "sync.txt", "size": 7]]]]
                } else if value("folderId") == "temp" {
                    var files: [[String: Any]] = []
                    if mode == "preexisting" || mode.hasPrefix("copy") || mode == "cleanup" {
                        if !Self.isDeleted(key) {
                            files = [["id": "copy", "name": mode == "copy-wrong-name" ? "other" : "a+b.txt",
                                      "size": mode == "copy-wrong-size" ? 8 : 7]]
                            if mode == "copy-multiple" {
                                files.append(["id": "other", "name": "a+b.txt", "size": 7])
                            }
                        }
                    }
                    result = ["fileListAO": ["count": files.count, "folderList": [], "fileList": files]]
                } else { throw CloudError.invalidResponse }
            case "/api/open/file/createFolder.action":
                guard field("parentFolderId") == "-11", field("folderName") == folder else {
                    throw CloudError.invalidResponse
                }
                result = ["id": "temp"]
            case "/api/open/batch/createBatchTask.action":
                guard let type = field("type"), let raw = field("taskInfos"),
                      let json = raw.data(using: .utf8),
                      let infos = try JSONSerialization.jsonObject(with: json) as? [[String: Any]],
                      infos.count == 1 else { throw CloudError.invalidResponse }
                if type == "SHARE_SAVE" {
                    guard field("targetFolderId") == "temp", field("shareId") == "shareid",
                          cookie.contains("share_shareid=1234"),
                          infos[0]["fileId"] as? String == "source", infos[0]["fileName"] as? String == "a+b.txt"
                    else { throw CloudError.invalidResponse }
                    result = ["taskId": "save"]
                } else if type == "DELETE", infos[0]["fileId"] as? String == "copy" {
                    Self.markDeleted(key)
                    result = ["taskId": "delete"]
                } else { throw CloudError.invalidResponse }
            case "/api/open/batch/checkBatchTask.action":
                guard ["save", "delete"].contains(field("taskId") ?? "") else { throw CloudError.invalidResponse }
                result = ["taskStatus": mode == "copy-failed" ? 5 : 4, "failedCount": 0, "successedCount": 1]
            case "/api/open/file/getFileDownloadUrl.action":
                guard value("fileId") == "copy" else { throw CloudError.invalidResponse }
                result = ["fileDownloadUrl": "https://download.example.test/file?a=1&amp;b=2"]
            default:
                throw CloudError.invalidResponse
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: result))
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@Suite(.serialized)
@MainActor
struct TianyiProviderTests {
    private func configuration(_ mode: String = "", folder: String = "") -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TianyiMockProtocol.self]
        configuration.httpAdditionalHeaders = ["X-Test-Mode": mode, "X-Test-Folder": folder,
                                               "X-Test-ID": UUID().uuidString]
        return configuration
    }

    private func cookie() -> HTTPCookie {
        HTTPCookie(properties: [.name: "COOKIE_LOGIN_USER", .value: "old", .domain: ".189.cn",
                                .path: "/", .secure: "TRUE"])!
    }

    private func account() -> CloudAccount {
        CloudAccount(id: "tianyi:test", name: "test", cookies: [CloudCookie(cookie())], provider: .tianyi,
                     tianyiUserID: "user", tianyiSessionID: UUID())
    }

    private func share() throws -> CloudShareReference {
        try CloudShareReference(input: "https://cloud.189.cn/t/share?accessCode=1234", passcode: "")
    }

    @Test
    func parsesLinksAndPasscodes() throws {
        let value = try share()
        #expect(value.cloud == .tianyi && value.id == "share" && value.passcode == "1234")
        #expect(try CloudShareReference(input: value.url, passcode: "1234").id == "share")
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://cloud.189.cn.evil.test/t/share", passcode: "")
        }
        #expect(throws: (any Error).self) {
            try CloudShareReference(input: "https://cloud.189.cn/t/share?accessCode=1&accessCode=2", passcode: "")
        }
        #expect(try JSONDecoder().decode(CloudAccount.self, from: Data(#"{"id":"old","name":"old","cookies":[]}"#.utf8))
            .tianyiUserID == nil)
    }

    @Test
    func loginAndCookieRotationAreSavedPerAccount() async throws {
        let verified = try await TianyiProvider.verify(cookies: [cookie()], configuration: configuration())
        #expect(verified.tianyiUserID == "user")
        #expect(verified.cookies.contains { $0.name == "COOKIE_LOGIN_USER" && $0.value == "rotated" })
        let storage = TianyiMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = account()
        try accounts.add(original)
        let otherCookie = HTTPCookie(properties: [.name: "COOKIE_LOGIN_USER", .value: "other",
                                                   .domain: "cloud.189.cn", .path: "/", .secure: "TRUE"])!
        let other = CloudAccount(id: "tianyi:other", name: "other", cookies: [CloudCookie(otherCookie)],
                                 provider: .tianyi, tianyiUserID: "other", tianyiSessionID: UUID())
        try accounts.add(other)
        TianyiSessionStore.shared = TianyiSessionStore(accounts: accounts)
        defer { TianyiSessionStore.shared = nil }
        let service = try TianyiDriveService(account: original, configuration: configuration())
        #expect(try await service.capacity().used == 7)
        #expect(accounts.accounts[0].cookies.contains { $0.value == "rotated" })
        #expect(accounts.accounts[0].cookies.filter { $0.name == "COOKIE_LOGIN_USER" }.count == 1)
        let next = try TianyiDriveService(account: original, configuration: configuration("verify-rotation"))
        #expect(try await next.listDrive(directory: "0").isEmpty)
        let otherService = try TianyiDriveService(account: other, configuration: configuration("verify-other"))
        #expect(try await otherService.listDrive(directory: "0").isEmpty)
        let paginated = try TianyiDriveService(account: original, configuration: configuration("pagination"))
        #expect(try await paginated.listDrive(directory: "0").count == 61)
        let restored = CloudAccounts(storage: storage)
        #expect(restored.accounts[0].cookies.contains { $0.value == "rotated" })
        var replacement = original
        replacement.tianyiSessionID = UUID()
        try accounts.add(replacement)
        await #expect(throws: (any Error).self) { try await next.listDrive(directory: "0") }
    }

    @Test
    func syncFolderDoesNotResolveToRoot() async throws {
        let service = try TianyiDriveService(account: account(), configuration: configuration("sync-root"),
                                              localSession: true)
        let root = try await service.listDrive(directory: "0")
        let sync = try #require(root.first)
        #expect(sync.id != "0" && sync.isDirectory)
        let children = try await service.listDrive(directory: sync.id)
        #expect(children.map(\.name) == ["sync.txt"])
        let files = try await collectShareFiles(root, directoryID: "0") {
            try await service.listDrive(directory: $0)
        }
        #expect(files.count == 1 && files[0].entry.id == "copy")
        #expect(files[0].directoryID == sync.id)
        #expect(try await service.storedLink(fileID: files[0].entry.id).host == "download.example.test")
    }

    @Test
    func concurrentRequestsUseRotatedCookies() async throws {
        let accounts = CloudAccounts(storage: TianyiMemoryStorage())
        let original = account()
        try accounts.add(original)
        TianyiSessionStore.shared = TianyiSessionStore(accounts: accounts)
        defer { TianyiSessionStore.shared = nil }
        let first = try TianyiDriveService(account: original, configuration: configuration("concurrent"))
        let second = try TianyiDriveService(account: original, configuration: configuration("concurrent"))
        async let a = first.capacity()
        async let b = second.capacity()
        let values = try await [a.used, b.used]
        #expect(values == [7, 7])
        #expect(accounts.accounts[0].cookies.contains { $0.value == "rotated" })
    }

    @Test
    func failedCookiePersistenceStopsTheRequest() async throws {
        let storage = TianyiMemoryStorage()
        let accounts = CloudAccounts(storage: storage)
        let original = account()
        try accounts.add(original)
        TianyiSessionStore.shared = TianyiSessionStore(accounts: accounts)
        defer { TianyiSessionStore.shared = nil }
        storage.failWrite = true
        let service = try TianyiDriveService(account: original, configuration: configuration())
        await #expect(throws: (any Error).self) { try await service.capacity() }
        #expect(accounts.accounts[0].cookies.contains { $0.value == "old" })
    }

    @Test
    func shareTransferAndCleanupRequireTheBoundDirectory() async throws {
        let accounts = CloudAccounts(storage: TianyiMemoryStorage())
        let original = account()
        try accounts.add(original)
        TianyiSessionStore.shared = TianyiSessionStore(accounts: accounts)
        defer { TianyiSessionStore.shared = nil }
        let name = "Kiki-\(UUID().uuidString)"
        let service = try TianyiDriveService(account: original, configuration: configuration(folder: name))
        let share = try share()
        let token = try await service.token(for: share)
        let entries = try await service.list(share: share, token: token, directory: "0")
        #expect(entries.first?.contentHashes == [ContentHash.parse(
            "9a0364b9e99bb480dd25e1f0284c8555", algorithm: .md5)].compactMap { $0 })
        let source = try await service.source(share: share, directory: "0", fileID: "source")
        #expect(source.fileName == "a+b.txt" && source.fileSize == 7)
        let directory = try await service.createTemporaryDirectory(name: name)
        let task = try await service.beginTransfer(source: source, directoryID: directory, directoryName: name)
        let resumed = try TianyiDriveService(account: original, configuration: configuration("copy", folder: name))
        #expect(try await resumed.transferResult(taskID: task) == "copy")
        #expect(try await resumed.storedLink(fileID: "copy").absoluteString == "https://download.example.test/file?a=1&b=2")
        for mode in ["copy-multiple", "copy-wrong-name", "copy-wrong-size", "copy-failed", "wrong-folder"] {
            let bad = try TianyiDriveService(account: original, configuration: configuration(mode, folder: name))
            await #expect(throws: (any Error).self) { try await bad.transferResult(taskID: task) }
        }
        let nonempty = try TianyiDriveService(account: original, configuration: configuration("preexisting", folder: name))
        await #expect(throws: (any Error).self) {
            try await nonempty.beginTransfer(source: source, directoryID: directory, directoryName: name)
        }
        let missing = CloudShareSource(shareID: source.shareID, fileID: source.fileID, shareToken: source.shareToken,
                                       fileToken: source.fileToken, fileName: source.fileName)
        await #expect(throws: (any Error).self) {
            try await service.beginTransfer(source: missing, directoryID: directory, directoryName: name)
        }
        let cleanup = try TianyiDriveService(account: original, configuration: configuration("cleanup", folder: name))
        try await cleanup.deleteCopy(fileID: "copy", sourceID: "source", directoryID: directory)
        await #expect(throws: (any Error).self) {
            try await cleanup.deleteCopy(fileID: "source", sourceID: "source", directoryID: directory)
        }
    }
}
